import Combine
import SwiftData
import XCTest
@testable import Ghawazi

private final class PaymentDefaults: UserDefaults {
    var refusedKey: String?
    var refuseCleanup = false
    var refuseFlush = false

    override func synchronize() -> Bool {
        !refuseFlush && super.synchronize()
    }

    override func set(_ value: Any?, forKey key: String) {
        if key != refusedKey { super.set(value, forKey: key) }
    }

    override func removeObject(forKey key: String) {
        if !refuseCleanup { super.removeObject(forKey: key) }
    }
}

/// Models an insert whose result never reaches the caller after the ledger commits.
private actor InterruptedDebitLedger: TransactionRepository {
    let rows = InMemoryTransactionRepository()
    func insert(_ transaction: Transaction) async throws {
        try await rows.insert(transaction)
        throw CancellationError()
    }
    func fetch(id: UUID) async throws -> Transaction? { try await rows.fetch(id: id) }
    func fetchAll() async throws -> [Transaction] { try await rows.fetchAll() }
    func fetch(query: TransactionQuery) async throws -> [Transaction] { try await rows.fetch(query: query) }
    func update(_ transaction: Transaction) async throws { try await rows.update(transaction) }
    func delete(id: UUID) async throws { try await rows.delete(id: id) }
    func deleteRawMessage(id: UUID) async throws { try await rows.deleteRawMessage(id: id) }
}

@MainActor
final class PaymentRecoveryTests: XCTestCase {
    private let account = Account(name: "Fixture", bankName: "Synthetic", type: .debit, currency: .omr)
    private let amount = Money(amountMinor: 10_000, currency: .omr)
    private let key = LiabilityStore.storageKey

    private func fixture() throws -> (PaymentDefaults, Liability) {
        let suite = "test.payment.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(PaymentDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let total = Money(amountMinor: 90_000, currency: .omr)
        let debt = Liability(name: "Fixture", type: .installment, totalAmount: total, remainingAmount: total,
                             dueDate: Date(timeIntervalSinceReferenceDate: 800_000_000), termMonths: 9)
        defaults.set(try JSONEncoder().encode([debt]), forKey: key)
        return (defaults, debt)
    }

    private func record(_ debt: Liability, _ store: LiabilityStore, _ ledger: any TransactionRepository) async throws {
        try await LogPaymentSheet.record(amount, on: debt, store: store, repository: ledger,
                                         account: account, categories: [])
    }

    private func expectFailure(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Payment unexpectedly succeeded")
        } catch {}
    }

    func testDEBT_RejectedBalanceWriteThenRetryAfterDiskReopenPostsExactlyOnce() async throws {
        let (defaults, debt) = try fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let previous = TransactionStore.mutationStateFileURLOverride
        TransactionStore.mutationStateFileURLOverride = root.appendingPathComponent("mutation.json")
        defer {
            TransactionStore.mutationStateFileURLOverride = previous
            try? FileManager.default.removeItem(at: root)
        }
        func open() throws -> ModelContainer {
            let schema = Schema([TransactionDTO.self, AccountDTO.self])
            return try ModelContainer(for: schema, configurations: ModelConfiguration(url: root.appendingPathComponent("ledger.store")))
        }
        do {
            let container = try open()
            try await AccountStore(modelContainer: container).insert(account)
            let store = LiabilityStore(defaults: defaults)
            defaults.refusedKey = key
            await expectFailure { try await self.record(debt, store, TransactionStore(modelContainer: container)) }
            XCTAssertEqual(store.liabilities, [debt])
            XCTAssertThrowsError(try store.exportPayload())
        }
        defaults.refusedKey = nil
        let wrongLedger = InMemoryTransactionRepository()
        let reopened = LiabilityStore(defaults: defaults)
        await expectFailure { _ = try await reopened.recoverPendingPayment(using: wrongLedger) }
        XCTAssertTrue(reopened.hasPendingPayment)
        let repository = TransactionStore(modelContainer: try open())
        let first = try await repository.fetchAll()
        XCTAssertEqual(first.map(\.signedAmountMinor), [-10_000])
        try await record(debt, LiabilityStore(defaults: defaults), repository)
        let rows = try await TransactionStore(modelContainer: open()).fetchAll()
        XCTAssertEqual(rows.map(\.id), first.map(\.id))
        let saved = try XCTUnwrap(LiabilityStore(defaults: defaults).liabilities.first)
        XCTAssertEqual(saved.remainingAmount.amountMinor, 80_000)
        XCTAssertEqual(saved.remainingInstallments, 8)
        XCTAssertEqual(saved.dueDate, ReportingService.reportCalendar.date(byAdding: .month, value: 1, to: try XCTUnwrap(debt.dueDate)))
    }

    func testDEBT_StaleConfirmationFromAnotherStoreCannotPost() async throws {
        let (defaults, debt) = try fixture()
        let stale = LiabilityStore(defaults: defaults)
        let ledger = InMemoryTransactionRepository()
        try await record(debt, LiabilityStore(defaults: defaults), ledger)
        let current = defaults.data(forKey: key)
        await expectFailure { try await self.record(debt, stale, ledger) }
        stale.removeAll()
        XCTAssertEqual(defaults.data(forKey: key), current)
        XCTAssertThrowsError(try stale.exportPayload())
        let rows = try await ledger.fetchAll()
        XCTAssertEqual(rows.count, 1)
    }

    func testDEBT_UnreadableOrFutureOrDuplicateRecordsCannotBeOverwritten() throws {
        let (defaults, debt) = try fixture()
        let payload = try LiabilityStore(defaults: defaults).exportPayload()
        var future = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(debt)) as? [String: Any])
        future["future"] = true
        for bad in [Data("[".utf8), try JSONSerialization.data(withJSONObject: [future]), try JSONEncoder().encode([debt, debt])] {
            defaults.set(bad, forKey: key)
            let store = LiabilityStore(defaults: defaults)
            store.upsert(debt)
            store.removeAll()
            XCTAssertThrowsError(try store.replaceAll(with: payload))
            XCTAssertThrowsError(try store.exportPayload())
            XCTAssertEqual(defaults.data(forKey: key), bad)
        }
    }

    func testDEBT_DeniedMutationsNeverPublishAndArchiveStillRoundTrips() throws {
        let (defaults, debt) = try fixture()
        let store = LiabilityStore(defaults: defaults)
        let original = try store.exportPayload()
        let empty = try DurabilityPayloadCoder.encode([Liability](), recordCount: 0)
        var updates = 0
        let token = store.$liabilities.dropFirst().sink { _ in updates += 1 }
        defer { token.cancel() }
        defaults.refusedKey = key
        store.settle(debt.id)
        store.reopen(debt.id, remaining: amount)
        store.remove(debt)
        store.removeAll()
        XCTAssertThrowsError(try store.logPayment(of: amount, on: debt.id))
        XCTAssertThrowsError(try store.replaceAll(with: empty))
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(store.liabilities, [debt])
        defaults.refusedKey = nil
        try store.replaceAll(with: empty)
        try store.replaceAll(with: original)
        XCTAssertEqual(try LiabilityStore(defaults: defaults).exportPayload(), original)
    }

    func testDEBT_ReservationFailureOrDamagePreventsPosting() async throws {
        let (defaults, debt) = try fixture()
        let ledger = InMemoryTransactionRepository()
        defaults.refusedKey = LiabilityStore.paymentKey
        await expectFailure { try await self.record(debt, LiabilityStore(defaults: defaults), ledger) }
        defaults.refusedKey = nil
        let broken = Data("{".utf8)
        defaults.set(broken, forKey: LiabilityStore.paymentKey)
        let store = LiabilityStore(defaults: defaults)
        await expectFailure { try await self.record(debt, store, ledger) }
        XCTAssertFalse(store.removeAll())
        XCTAssertEqual(defaults.data(forKey: LiabilityStore.paymentKey), broken)
        XCTAssertEqual(LiabilityStore.load(defaults: defaults), [debt])
        let rows = try await ledger.fetchAll()
        XCTAssertTrue(rows.isEmpty)
    }

    func testDEBT_InterruptedBeforeDebitClearsReservationWithoutCharging() async throws {
        let (defaults, debt) = try fixture()
        let ledger = InMemoryTransactionRepository()
        defaults.refuseFlush = true
        await expectFailure { try await self.record(debt, LiabilityStore(defaults: defaults), ledger) }
        defaults.refuseFlush = false
        let reopened = LiabilityStore(defaults: defaults)
        XCTAssertTrue(reopened.hasPendingPayment)
        let recovered = try await reopened.recoverPendingPayment(using: ledger)
        XCTAssertFalse(recovered)
        XCTAssertFalse(reopened.hasPendingPayment)
        XCTAssertEqual(reopened.liabilities, [debt])
        let rows = try await ledger.fetchAll()
        XCTAssertTrue(rows.isEmpty)
        try await record(debt, reopened, ledger)
        let posted = try await ledger.fetchAll()
        XCTAssertEqual(posted.count, 1)
    }

    func testDEBT_CleanupFailureRecoversWithoutApplyingTwiceAndNextInstallmentIsIndependent() async throws {
        let (defaults, debt) = try fixture()
        let ledger = InMemoryTransactionRepository()
        defaults.refuseCleanup = true
        await expectFailure { try await self.record(debt, LiabilityStore(defaults: defaults), ledger) }
        let saved = try XCTUnwrap(LiabilityStore.load(defaults: defaults).first)
        XCTAssertEqual(saved.remainingAmount.amountMinor, 80_000)
        defaults.refuseCleanup = false
        let restored = LiabilityStore(defaults: defaults)
        try await restored.recoverPendingPayment(using: ledger)
        try await restored.recoverPendingPayment(using: ledger)
        XCTAssertEqual(restored.liabilities, [saved])
        XCTAssertNil(defaults.object(forKey: LiabilityStore.paymentKey))
        try await record(saved, restored, ledger)
        XCTAssertEqual(restored.liabilities.first?.remainingAmount.amountMinor, 70_000)
        let rows = try await ledger.fetchAll()
        XCTAssertEqual(rows.count, 2)
    }

    func testDEBT_InterruptedAcknowledgementRecoversClampedFinalDebit() async throws {
        let (defaults, debt) = try fixture()
        let ledger = InterruptedDebitLedger()
        let store = LiabilityStore(defaults: defaults)
        let overpayment = Money(amountMinor: 100_000, currency: .omr)
        do {
            try await LogPaymentSheet.record(overpayment, on: debt, store: store, repository: ledger,
                                             account: account, categories: [])
            XCTFail("Lost acknowledgement unexpectedly reported success")
        } catch is CancellationError {}
        XCTAssertEqual(store.liabilities, [debt])
        XCTAssertTrue(store.hasPendingPayment)
        let reopened = LiabilityStore(defaults: defaults)
        XCTAssertFalse(reopened.settle(debt.id))
        let recovered = try await reopened.recoverPendingPayment(using: ledger)
        XCTAssertTrue(recovered)
        let paid = try XCTUnwrap(LiabilityStore.load(defaults: defaults).first)
        XCTAssertTrue(paid.isSettled)
        XCTAssertEqual(paid.remainingAmount.amountMinor, 0)
        XCTAssertNil(paid.dueDate)
        let rows = try await ledger.fetchAll()
        XCTAssertEqual(rows.map(\.signedAmountMinor), [-90_000])
    }

    func testDEBT_RecoveryDoesNotOverwriteChangedDebtOrAcceptEditedDebit() async throws {
        let (defaults, debt) = try fixture()
        let ledger = InMemoryTransactionRepository()
        defaults.refusedKey = key
        await expectFailure { try await self.record(debt, LiabilityStore(defaults: defaults), ledger) }
        defaults.refusedKey = nil
        var edited = debt
        edited.name = "Other"
        defaults.set(try JSONEncoder().encode([edited]), forKey: key)
        let store = LiabilityStore(defaults: defaults)
        await expectFailure { _ = try await store.recoverPendingPayment(using: ledger) }
        XCTAssertEqual(LiabilityStore.load(defaults: defaults), [edited])
        defaults.set(try JSONEncoder().encode([debt]), forKey: key)
        let rows = try await ledger.fetchAll()
        var debit = try XCTUnwrap(rows.first)
        debit.excludedFromReports = true
        try await ledger.update(debit)
        let reopened = LiabilityStore(defaults: defaults)
        await expectFailure { _ = try await reopened.recoverPendingPayment(using: ledger) }
        await expectFailure { try await self.record(debt, reopened, ledger) }
        XCTAssertEqual(reopened.liabilities, [debt])
        XCTAssertNotNil(defaults.data(forKey: LiabilityStore.paymentKey))
        let final = try await ledger.fetchAll()
        XCTAssertEqual(final.count, 1)
    }
}
