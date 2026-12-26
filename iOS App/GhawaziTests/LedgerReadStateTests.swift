import XCTest
@testable import Ghawazi

@MainActor
final class LedgerReadStateTests: XCTestCase {
    private enum Fault: Error { case unavailable }

    func testFailureIsNotEmptyAndOneRetryRecovers() async {
        let state = LedgerReadState<[Int]>()
        let scope = LedgerReadScope(generation: 1)
        let failed = await state.reload(scope: scope, isEmpty: \.isEmpty) { throw Fault.unavailable }
        XCTAssertNil(failed)
        XCTAssertEqual(state.phase, .failed)
        let recovered = await state.reload(scope: scope, isEmpty: \.isEmpty) { [96_875] }
        XCTAssertEqual(recovered, [96_875])
        XCTAssertEqual(state.phase, .ready)
        let empty = await state.reload(scope: scope, isEmpty: \.isEmpty) { [] }
        XCTAssertEqual(empty, [])
        XCTAssertEqual(state.phase, .empty)
    }

    func testStaleCannotExportAndDoesNotCrossSessions() async {
        let state = LedgerReadState<Int>()
        let scope = LedgerReadScope(generation: 1)
        await state.reload(scope: scope, isEmpty: { $0 == 0 }) { 5 }
        let last = state.lastSuccess
        let unavailable = await state.reload(scope: scope, isEmpty: { $0 == 0 }) { throw Fault.unavailable }
        XCTAssertNil(unavailable)
        XCTAssertEqual(state.phase, .stale)
        XCTAssertNotNil(last)
        XCTAssertEqual(state.lastSuccess, last)
        XCTAssertNil(state.current)
        await state.reload(scope: LedgerReadScope(generation: 2), isEmpty: { $0 == 0 }) { throw Fault.unavailable }
        XCTAssertNil(state.lastSuccess)
        XCTAssertEqual(state.phase, .failed)
    }

    func testLockDuringReadAndOvertakenResponseAreDiscarded() async {
        let state = LedgerReadState<Int>()
        var locked = false
        let scope = LedgerReadScope(generation: 1) { !locked }
        await state.reload(scope: scope, isEmpty: { _ in false }) { locked = true; return 7 }
        XCTAssertNil(state.current)
        XCTAssertNil(state.lastSuccess)
        await state.reload(scope: scope, isEmpty: { _ in false }) { XCTFail("Locked read"); return 0 }
        locked = false
        let superseded = await state.reload(scope: scope, isEmpty: { _ in false }) {
            await state.reload(scope: scope, isEmpty: { _ in false }) { 9 }
            return 1
        }
        XCTAssertNil(superseded)
        XCTAssertEqual(state.current, 9)
    }

    private actor Identity: BalanceCheckpointIdentitySource {
        private var id = UUID()
        private var epoch: Int64 = 0

        func checkpointIdentity() async -> (storeUUID: UUID, epoch: Int64) { (id, epoch) }
        func mutate() { epoch += 1 }
        func reset() { id = UUID(); epoch = 0 }
    }

    func testConcurrentChangeAndStoreReplacementCannotPublish() async {
        let identity = Identity()
        var scope = LedgerReadScope(generation: 1)
        scope.identity = identity
        let state = LedgerReadState<Int>()
        await state.reload(scope: scope, isEmpty: { $0 == 0 }) { 96_875 }
        let partial = await state.reload(scope: scope, isEmpty: { $0 == 0 }) {
            await identity.mutate()
            return 80_000
        }
        XCTAssertNil(partial)
        XCTAssertEqual(state.phase, .stale)
        await state.reload(scope: scope, isEmpty: { $0 == 0 }) {
            await identity.reset()
            return 16_875
        }
        XCTAssertNil(state.current)
        XCTAssertNil(state.lastSuccess)
        XCTAssertEqual(state.phase, .failed)
        await state.reload(scope: scope, isEmpty: { $0 == 0 }) { 96_875 }
        XCTAssertEqual(state.current, 96_875)
    }

    func testMissingBalanceFileIsEmptyButDamageDoesNotQuarantineOrPublish() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: file)
        }
        XCTAssertTrue(try LedgerReadFiles.balanceSnapshots(fileURL: file, defaults: defaults).isEmpty)
        let damaged = Data("{".utf8)
        try damaged.write(to: file)
        XCTAssertThrowsError(try LedgerReadFiles.balanceSnapshots(fileURL: file, defaults: defaults))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testIndependentDependencyFailuresNeverCommitPartialTotals() async {
        for dependency in ["accounts", "transactions", "count"] {
            let state = LedgerReadState<Int>()
            let scope = LedgerReadScope(generation: 4)
            var writes: [Int] = []
            for fault in [nil, dependency, nil] as [String?] {
                if let value = await state.reload(scope: scope, isEmpty: { $0 == 0 }, read: {
                    if fault == "accounts" { throw Fault.unavailable }
                    let opening = 100_000
                    if fault == "transactions" { throw Fault.unavailable }
                    let expenses = [3_125]
                    if fault == "count" { throw Fault.unavailable }
                    guard expenses.count == 1 else { throw Fault.unavailable }
                    return opening - expenses.reduce(0, +)
                }) { writes.append(value) }
                if fault != nil {
                    XCTAssertEqual(state.phase, .stale)
                    XCTAssertNil(state.current)
                    XCTAssertEqual(writes, [96_875])
                }
            }
            XCTAssertEqual(writes, [96_875, 96_875])
        }
    }

    func testCorruptMappingsPreservedUntilRetry() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("map")
        let pending = directory.appendingPathComponent("pending")
        let bad = Data("{".utf8)
        try bad.write(to: file)
        let store = FileProtectedAccountMappingStore(fileURL: file, pendingFileURL: pending,
                                                      legacyStorageKey: UUID().uuidString)
        let mapper = AccountMapper(fallbackAccountId: UUID(), store: store)
        XCTAssertThrowsError(try mapper.pendingMappingsChecked())
        mapper.assign(UUID(), toKey: "test")
        XCTAssertEqual(try Data(contentsOf: file), bad)
        try Data("{}".utf8).write(to: file)
        try bad.write(to: pending)
        XCTAssertThrowsError(try mapper.pendingMappingsChecked())
        let sender = SenderDescriptor(key: "test", bankId: nil, senderId: "test", accountRef: nil)
        try JSONEncoder().encode(["test": sender]).write(to: pending)
        XCTAssertEqual(try mapper.pendingMappingsChecked(), [sender])
    }

    func testDamagedLearnedRulesCannotBeOverwrittenByCorrection() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let bad = Data("{".utf8)
        defaults.set(bad, forKey: LearnedRuleStore.storageKey)
        let store = LearnedRuleStore(defaults: defaults)
        XCTAssertFalse(store.reload())
        store.recordCorrection(merchant: "Test", categoryId: UUID())
        XCTAssertEqual(defaults.data(forKey: LearnedRuleStore.storageKey), bad)
        defaults.set(try JSONEncoder().encode(RuleLearner()), forKey: LearnedRuleStore.storageKey)
        XCTAssertTrue(store.reload())
    }

    func testMissingWidgetInputsDoNotReplaceGoodSnapshotAndStealthMasks() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        WidgetSnapshotWriter.write(scope: .combinedAll, scopeLabel: "test", accounts: SampleData.accounts,
                                   transactions: SampleData.transactions, snapshots: [], isBalanceHidden: false,
                                   now: date, resolvedTier: .free)
        let original = try XCTUnwrap(WidgetSnapshotStore.read())
        XCTAssertFalse(original.balance.isEmpty)
        WidgetSnapshotWriter.write(scope: .combinedAll, scopeLabel: "", accounts: nil,
                                   rows: [], snapshots: [], isBalanceHidden: false, resolvedTier: .free)
        WidgetSnapshotWriter.write(scope: .combinedAll, scopeLabel: "", accounts: SampleData.accounts,
                                   transactions: nil, snapshots: [], isBalanceHidden: false, resolvedTier: .free)
        XCTAssertEqual(WidgetSnapshotStore.read()?.updatedAt, original.updatedAt)
        XCTAssertEqual(WidgetSnapshotStore.read()?.balance, original.balance)
        WidgetSnapshotWriter.write(scope: .combinedAll, scopeLabel: "private", accounts: nil,
                                   transactions: nil, snapshots: nil, isBalanceHidden: true, resolvedTier: .free)
        let masked = try XCTUnwrap(WidgetSnapshotStore.read())
        XCTAssertTrue(masked.balance.isEmpty)
        XCTAssertTrue(masked.scopeLabel.isEmpty)
        XCTAssertTrue(masked.isBalanceHidden)
    }
}
