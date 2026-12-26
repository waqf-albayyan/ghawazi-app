// ISS-08 — synthetic persisted restart, retention and conservative portable-merge coverage.
import XCTest
import Foundation
@testable import Ghawazi

final class DurabilityRestoreSafetyTests: XCTestCase {
    private let date = Date(timeIntervalSinceReferenceDate: 700_000)
    private let accountID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    private let transactionID = UUID(uuidString: "20000000-0000-0000-0000-000000000001")!

    func testPortableMergeKeepsLocalEditsAdditionsAndPurgedRawEvenWhenIncomingSelected() async throws {
        let local = try fixture()
        let incoming = try fixture()
        defer { local.cleanup(); incoming.cleanup() }
        let account = sampleAccount()
        let edited = sampleTransaction(minor: 900, raw: nil)
        let localOnly = sampleTransaction(id: UUID(), minor: 300, raw: "synthetic local")
        let remoteOnly = sampleTransaction(id: UUID(), minor: 700, raw: "synthetic remote")
        try await local.set(.accounts, [account])
        try await incoming.set(.accounts, [account])
        try await local.set(.transactions, [edited, localOnly])
        try await incoming.set(.transactions, [sampleTransaction(minor: 100, raw: "synthetic old source"), remoteOnly])
        let archive = try await incoming.registry.makeArchive(purpose: .completePortableArchive)
        let data = try DurabilityArchiveCoder.encode(archive)

        let merged = try await local.registry.mergePortableArchive(data)
        try await local.registry.restore(merged)
        var rows = try await local.transactions()
        XCTAssertEqual(Set(rows.map(\.id)), Set([edited.id, localOnly.id, remoteOnly.id]))
        XCTAssertEqual(rows.first { $0.id == edited.id }?.amount.amountMinor, 900)
        XCTAssertNil(rows.first { $0.id == edited.id }?.rawMessage)

        let selected = try await local.registry.mergePortableArchive(data, preferIncomingIDs: [edited.id])
        try await local.registry.restore(selected)
        rows = try await local.transactions()
        XCTAssertEqual(rows.first { $0.id == edited.id }?.amount.amountMinor, 100)
        XCTAssertNil(rows.first { $0.id == edited.id }?.rawMessage)
        let beforeRepeat = try await local.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        try await local.registry.restore(try await local.registry.mergePortableArchive(data))
        let afterRepeat = try await local.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        XCTAssertEqual(afterRepeat, beforeRepeat)
    }

    func testMergeKeepsPopulatedSingletonAndCompoundSectionRatherThanGuessingWinner() async throws {
        let local = try fixture()
        let incoming = try fixture()
        defer { local.cleanup(); incoming.cleanup() }
        let localValue = Data("{\"recordCount\":1,\"value\":{\"setting\":100}}".utf8)
        let remoteValue = Data("{\"recordCount\":1,\"value\":{\"setting\":900}}".utf8)
        try await local.adapters[.nisabSettings]!.replaceAll(with: localValue)
        try await incoming.adapters[.nisabSettings]!.replaceAll(with: remoteValue)
        let remote = try await incoming.registry.makeArchive(purpose: .completePortableArchive)
        let mergedData = try await local.registry.mergePortableArchive(DurabilityArchiveCoder.encode(remote))
        let merged = try await local.registry.validateArchive(mergedData)
        XCTAssertEqual(merged.sections.first { $0.id == .nisabSettings }?.payload, localValue)
    }

    func testPreparedDiskJournalRepairsPartiallyAppliedOrphanedStateAfterRestart() async throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        try await graph.set(.accounts, [sampleAccount()])
        try await graph.set(.transactions, [sampleTransaction(minor: 100, raw: "synthetic original")])
        let rollback = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let remote = try fixture()
        defer { remote.cleanup() }
        let differentID = UUID()
        try await remote.set(.accounts, [sampleAccount(id: differentID)])
        try await remote.set(.transactions, [sampleTransaction(account: differentID, minor: 700, raw: "synthetic target")])
        let target = try await remote.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let journalDirectory = graph.root.appendingPathComponent("journal", isDirectory: true)
        let first = DurabilityRestoreCoordinator(directory: journalDirectory)
        try await first.stagePrepared(rollback: rollback, target: target)
        // Simulate process death AFTER accounts changed but BEFORE transaction replacement. Existing
        // transactions now reference an absent account; recovery must not preflight the broken store.
        try await graph.adapters[.accounts]!.replaceAll(with: target.sections.first { $0.id == .accounts }!.payload)
        let fresh = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: journalDirectory))
        let replay = try await fresh.registry.recoverInterruptedRestore()
        XCTAssertEqual(replay, .requiresFreshVerification)
        let secondFresh = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: journalDirectory))
        let verified = try await secondFresh.registry.recoverInterruptedRestore()
        XCTAssertEqual(verified, .verified)
        let recovered = try await secondFresh.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        XCTAssertEqual(recovered, rollback)
    }

    func testCommittedReplayNeedsFreshVerificationThenLeavesLaterLocalAdditionsAlone() async throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        try await graph.set(.accounts, [sampleAccount()])
        let rollback = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let row = sampleTransaction(minor: 700, raw: "synthetic committed source")
        try await graph.set(.transactions, [row])
        let target = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let directory = graph.root.appendingPathComponent("journal", isDirectory: true)
        let initial = DurabilityRestoreCoordinator(directory: directory)
        try await initial.stagePrepared(rollback: rollback, target: target)
        try await initial.markCommitted()
        // Simulate a side/domain write missing from disk even though the commit marker persisted.
        try await graph.set(.transactions, [Transaction]())
        let firstFresh = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: directory))
        let replay = try await firstFresh.registry.recoverInterruptedRestore()
        XCTAssertEqual(replay, .requiresFreshVerification)
        let secondFresh = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: directory))
        let verified = try await secondFresh.registry.recoverInterruptedRestore()
        XCTAssertEqual(verified, .verified)
        let addition = sampleTransaction(id: UUID(), minor: 250, raw: "synthetic later addition")
        try await graph.set(.transactions, [row, addition])
        let later = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: directory))
        let noRecovery = try await later.registry.recoverInterruptedRestore()
        XCTAssertEqual(noRecovery, .none)
        let laterRows = try await later.transactions()
        XCTAssertEqual(Set(laterRows.map(\.id)), Set([row.id, addition.id]))
    }

    func testJournalCiphertextAndMissingKeyFailClosedWithoutStoreWrites() async throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        try await graph.set(.accounts, [sampleAccount()])
        try await graph.set(.transactions, [sampleTransaction(minor: 100, raw: "SYNTHETIC_SECRET_SOURCE")])
        let before = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let directory = graph.root.appendingPathComponent("journal", isDirectory: true)
        let coordinator = DurabilityRestoreCoordinator(directory: directory)
        try await coordinator.stagePrepared(rollback: before, target: before)
        let journal = directory.appendingPathComponent("restore-journal.enc")
        let ciphertext = try Data(contentsOf: journal)
        XCTAssertNil(ciphertext.range(of: Data("SYNTHETIC_SECRET_SOURCE".utf8)))
        let permissions = try FileManager.default.attributesOfItem(atPath: journal.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("restore-journal.key"))
        let fresh = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: directory))
        do {
            _ = try await fresh.registry.recoverInterruptedRestore()
            XCTFail("Missing encryption key must block recovery")
        } catch {
            XCTAssertEqual(error as? DurabilityArchiveError, .restoreJournalUnavailable)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        let unchanged = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        XCTAssertEqual(unchanged, before)
    }

    func testPersistedVerifierMismatchAndErrorRetainFullCommittedJournalUntilVerified() async throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        try await graph.set(.accounts, [sampleAccount()])
        let rollback = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        try await graph.set(.transactions, [sampleTransaction(minor: 700, raw: "synthetic committed")])
        let target = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let directory = graph.root.appendingPathComponent("journal", isDirectory: true)
        let coordinator = DurabilityRestoreCoordinator(directory: directory)
        try await coordinator.stagePrepared(rollback: rollback, target: target)
        try await coordinator.markCommitted()
        let journal = directory.appendingPathComponent("restore-journal.enc")
        let fullCommittedBytes = try Data(contentsOf: journal)
        let adapters = DurabilityDomainID.allCases.map { graph.adapters[$0]! }

        let mismatchRegistry = try DurabilityDomainRegistry(
            adapters: adapters, restoreCoordinator: coordinator, persistedStateVerifier: { _ in false }
        )
        let mismatch = try await mismatchRegistry.recoverInterruptedRestore()
        XCTAssertEqual(mismatch, .requiresFreshVerification)
        let mismatchPhase = try await coordinator.phase()
        XCTAssertEqual(mismatchPhase, .committed)
        // Unchanged ciphertext proves neither complete recovery snapshot was replaced by a marker.
        XCTAssertEqual(try Data(contentsOf: journal), fullCommittedBytes)

        let throwingRegistry = try DurabilityDomainRegistry(
            adapters: adapters, restoreCoordinator: coordinator,
            persistedStateVerifier: { _ in throw SyntheticPersistedVerificationError.unavailable }
        )
        do {
            _ = try await throwingRegistry.recoverInterruptedRestore()
            XCTFail("An unreadable persistence domain must block verification")
        } catch {
            XCTAssertEqual(error as? SyntheticPersistedVerificationError, .unavailable)
        }
        let throwingPhase = try await coordinator.phase()
        XCTAssertEqual(throwingPhase, .committed)
        XCTAssertEqual(try Data(contentsOf: journal), fullCommittedBytes)
        let unchangedTarget = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        XCTAssertEqual(unchangedTarget, target)

        let verifiedRegistry = try DurabilityDomainRegistry(
            adapters: adapters, restoreCoordinator: coordinator, persistedStateVerifier: { _ in true }
        )
        let verified = try await verifiedRegistry.recoverInterruptedRestore()
        XCTAssertEqual(verified, .verified)
        let verifiedPhase = try await coordinator.phase()
        XCTAssertEqual(verifiedPhase, .verified)
        XCTAssertNotEqual(try Data(contentsOf: journal), fullCommittedBytes)
        let later = try await verifiedRegistry.recoverInterruptedRestore()
        XCTAssertEqual(later, .none)
    }

    func testDefaultsDiskVerifierReadsSyntheticPlistAndRejectsMismatchOrMalformedBytes() async throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        // Use actual empty/default payload shapes for every v2 side domain. No UserDefaults suite or
        // application preferences are read: this test owns the explicitly supplied temporary file.
        let nisab = NisabSettingsDurabilityValue(
            goldMilligrams: NisabThreshold.goldMilligrams,
            silverMilligrams: NisabThreshold.silverMilligrams
        )
        try await graph.adapters[.nisabSettings]!.replaceAll(
            with: DurabilityPayloadCoder.encode(nisab, recordCount: 1)
        )
        try await graph.adapters[.salary]!.replaceAll(
            with: DurabilityPayloadCoder.encode(Optional<SalaryProfile>.none, recordCount: 0)
        )
        let archive = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let preferences = graph.root.appendingPathComponent("synthetic-preferences.plist")
        var domain: [String: Any] = [
            NisabSettingsStore.goldKey: NSNumber(value: NisabThreshold.goldMilligrams),
            NisabSettingsStore.silverKey: NSNumber(value: NisabThreshold.silverMilligrams)
        ]
        var bytes = try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0)
        try bytes.write(to: preferences, options: .atomic)
        XCTAssertTrue(try DurabilityDefaultsDiskVerifier.verify(archive: archive, preferencesURL: preferences))

        let correct = bytes
        domain[NisabSettingsStore.goldKey] = NSNumber(value: NisabThreshold.goldMilligrams + 1)
        bytes = try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0)
        try bytes.write(to: preferences, options: .atomic)
        XCTAssertFalse(try DurabilityDefaultsDiskVerifier.verify(archive: archive, preferencesURL: preferences))

        let write = Task {
            try await Task.sleep(for: .milliseconds(40))
            try correct.write(to: preferences, options: .atomic)
        }
        let observed = try await DurabilityDefaultsDiskVerifier.verifyAfterFlush(archive: archive, preferencesURL: preferences)
        try await write.value
        XCTAssertTrue(observed)
        try Data("synthetic malformed plist".utf8).write(to: preferences, options: .atomic)
        XCTAssertThrowsError(try DurabilityDefaultsDiskVerifier.verify(archive: archive, preferencesURL: preferences)) {
            XCTAssertEqual($0 as? DurabilityArchiveError, .restoreVerificationFailed)
        }
    }

    func testPartialWriteAndRollbackFailureKeepPreparedJournalForRetry() async throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        try await graph.set(.accounts, [sampleAccount()])
        try await graph.set(.transactions, [sampleTransaction(minor: 100, raw: nil)])
        let before = try await graph.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let remote = try fixture()
        defer { remote.cleanup() }
        try await remote.set(.accounts, [sampleAccount()])
        try await remote.set(.transactions, [sampleTransaction(minor: 700, raw: nil)])
        let target = try await remote.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        let directory = graph.root.appendingPathComponent("journal", isDirectory: true)
        let coordinator = DurabilityRestoreCoordinator(directory: directory)
        let failing = try graph.reloaded(coordinator: coordinator, transactionFailures: 2)
        do {
            try await failing.registry.restore(DurabilityArchiveCoder.encode(target))
            XCTFail("Injected apply and rollback failure should throw")
        } catch { }
        let phase = try await coordinator.phase()
        XCTAssertEqual(phase, .prepared)
        let fresh = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: directory))
        _ = try await fresh.registry.recoverInterruptedRestore()
        let anotherFresh = try graph.reloaded(coordinator: DurabilityRestoreCoordinator(directory: directory))
        _ = try await anotherFresh.registry.recoverInterruptedRestore()
        let after = try await anotherFresh.registry.makeArchive(purpose: .recoverySnapshot, createdAt: date)
        XCTAssertEqual(after, before)
    }

    private func sampleAccount(id: UUID? = nil) -> Account {
        Account(id: id ?? accountID, name: "Synthetic account", type: .cash, currency: .omr)
    }

    private func sampleTransaction(
        id: UUID? = nil, account: UUID? = nil, minor: Int64, raw: String?
    ) -> Transaction {
        Transaction(
            id: id ?? transactionID, accountId: account ?? accountID,
            amount: Money(amountMinor: minor, currency: .omr), direction: .debit,
            date: date, merchantName: "Synthetic merchant", rawMessage: raw, createdAt: date
        )
    }

    private func fixture() throws -> RestoreDiskFixture {
        try RestoreDiskFixture(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
}

private enum SyntheticPersistedVerificationError: Error, Equatable { case unavailable }

private struct RestoreDiskFixture {
    let root: URL
    let adapters: [DurabilityDomainID: RestoreDiskAdapter]
    let registry: DurabilityDomainRegistry

    init(root: URL, coordinator: DurabilityRestoreCoordinator? = nil, transactionFailures: Int = 0) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var adapters: [DurabilityDomainID: RestoreDiskAdapter] = [:]
        for id in DurabilityDomainID.allCases {
            adapters[id] = try RestoreDiskAdapter(
                id: id, file: root.appendingPathComponent(id.rawValue + ".json"),
                failures: id == .transactions ? transactionFailures : 0
            )
        }
        self.adapters = adapters
        registry = try DurabilityDomainRegistry(
            adapters: DurabilityDomainID.allCases.map { adapters[$0]! }, restoreCoordinator: coordinator
        )
    }

    func reloaded(coordinator: DurabilityRestoreCoordinator, transactionFailures: Int = 0) throws -> RestoreDiskFixture {
        try RestoreDiskFixture(root: root, coordinator: coordinator, transactionFailures: transactionFailures)
    }

    func set<Value: Codable & Sendable>(_ id: DurabilityDomainID, _ values: [Value]) async throws {
        try await adapters[id]!.replaceAll(with: DurabilityPayloadCoder.encode(values, recordCount: values.count))
    }

    func transactions() async throws -> [Transaction] {
        let payload = try await adapters[.transactions]!.exportPayload()
        return try DurabilityPayloadCoder.decode([Transaction].self, from: payload).value
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private actor RestoreDiskAdapter: DurabilityDomainAdapter {
    nonisolated let descriptor: DurabilityDomainDescriptor
    private let file: URL
    private var failures: Int

    init(id: DurabilityDomainID, file: URL, failures: Int) throws {
        descriptor = DurabilityDomainDescriptor(id: id, schemaVersion: 1)
        self.file = file
        self.failures = failures
        if !FileManager.default.fileExists(atPath: file.path) {
            let payload: Data
            switch id {
            case .accounts: payload = try DurabilityPayloadCoder.encode([Account](), recordCount: 0)
            case .transactions: payload = try DurabilityPayloadCoder.encode([Transaction](), recordCount: 0)
            case .islamicFinance:
                payload = try DurabilityPayloadCoder.encode(
                    IslamicFinanceDurabilityValue(metalHoldings: [], metalPrices: [], sadaqah: [], envelopes: [], goldGoals: [], hawlStart: nil),
                    recordCount: 0
                )
            case .sharing:
                payload = try DurabilityPayloadCoder.encode(
                    SharingDurabilityValue(splits: [], subAccounts: [], jointGoals: [], households: [], householdEntries: []), recordCount: 0
                )
            default: payload = Data("{\"recordCount\":0,\"value\":[]}".utf8)
            }
            try payload.write(to: file, options: .atomic)
        }
    }

    func exportPayload() async throws -> Data { try Data(contentsOf: file) }
    func validateImport(_ payload: Data) async throws { _ = try DurabilityPayloadCoder.embeddedRecordCount(in: payload) }
    func replaceAll(with payload: Data) async throws {
        if failures > 0 {
            failures -= 1
            // Deliberately persist a partial/empty replacement BEFORE failing, unlike the previous
            // boundary-only fault test. A second failure also exercises failed rollback retention.
            try Data("{\"recordCount\":0,\"value\":[]}".utf8).write(to: file, options: .atomic)
            throw DurabilityArchiveError.applyFailed(descriptor.id)
        }
        try payload.write(to: file, options: .atomic)
    }
}

extension DurabilityRestoreSafetyTests {
    func testPendingJournalBlocksSnapshotUntilVerified() async throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        let directory = graph.root.appendingPathComponent("journal")
        let coordinator = DurabilityRestoreCoordinator(directory: directory)
        let before = try await graph.registry.makeArchive(purpose: .recoverySnapshot)
        try await coordinator.stagePrepared(rollback: before, target: before)
        let reopened = try graph.reloaded(coordinator: coordinator)
        do {
            _ = try await reopened.registry.verifiedSource()
            XCTFail("Published a snapshot from an unfinished recovery")
        } catch DurabilityArchiveError.restoreRecoveryRequired {}
        let result = try await reopened.registry.recoverInterruptedRestore()
        XCTAssertEqual(result, .verified)
        let pending = try await coordinator.hasPendingRecovery()
        XCTAssertFalse(pending)
    }

    @MainActor
    func testInterruptedHouseholdWritesRepairOnlyAuthenticatedPair() throws {
        let suite = "recovery-fixture-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let member = SplitParticipant(name: "Synthetic")
        let home = Household(name: "Fixture", members: [member])
        let entry = HouseholdLedgerEntry(householdId: home.id, payerId: member.id, title: "Fixture", amountMinor: 1)
        func archive(_ populated: Bool) throws -> DurabilityArchive {
            let value = SharingDurabilityValue(splits: [], subAccounts: [], jointGoals: [],
                                               households: populated ? [home] : [], householdEntries: populated ? [entry] : [])
            let payload = try DurabilityPayloadCoder.encode(value, recordCount: value.recordCount)
            let section = DurabilitySection(id: .sharing, schemaVersion: 1, payload: payload, recordCount: value.recordCount)
            return DurabilityArchive(createdAt: date, purpose: .recoverySnapshot, sections: [section])
        }
        let rollback = try archive(true)
        let target = try archive(false)
        let bytes = try JSONEncoder().encode([entry])
        defaults.set(bytes, forKey: SharingStore.householdEntriesKey)
        XCTAssertNotNil(SharingStore(defaults: defaults).failure)
        XCTAssertTrue(try DurabilityRestoreCoordinator.repairInterruptedSharing(
            rollback: rollback, target: target, committed: false, defaults: defaults))
        XCTAssertEqual(SharingStore(defaults: defaults).households, [home])
        defaults.set(Data("invalid".utf8), forKey: SharingStore.householdsKey)
        XCTAssertThrowsError(try DurabilityRestoreCoordinator.repairInterruptedSharing(
            rollback: rollback, target: target, committed: true, defaults: defaults))
        XCTAssertEqual(defaults.data(forKey: SharingStore.householdEntriesKey), bytes)
    }

    func testQuarantinePreservesEverySyntheticFileAndIndependentRetryDates() throws {
        let graph = try fixture()
        defer { graph.cleanup() }
        let url = graph.root.appendingPathComponent("fixture.store")
        let files = PersistenceController.storeFileURLs(for: url) + [url.appendingPathExtension("capture-claims")]
        for file in files { try Data(file.lastPathComponent.utf8).write(to: file) }
        try PersistenceController.quarantineStore(at: url)
        let saved = try FileManager.default.contentsOfDirectory(at: graph.root, includingPropertiesForKeys: nil)
        for file in files {
            let copy = try XCTUnwrap(saved.first { $0.lastPathComponent.hasPrefix(file.lastPathComponent + ".corrupt-") })
            XCTAssertEqual(try Data(contentsOf: copy), Data(file.lastPathComponent.utf8))
        }
        XCTAssertFalse(BackupCopies.due(last: date, now: date.addingTimeInterval(3_600), minInterval: 86_400))
        XCTAssertTrue(BackupCopies.due(last: nil, now: date.addingTimeInterval(3_600), minInterval: 86_400))
        XCTAssertNotEqual(BackupCopies.localDateKey, BackupCopies.cloudDateKey)
    }
}
