// Right-to-erasure local wipe (SEC#30 / UX#76): deleteAll() empties the local stores so the device
// half of account deletion leaves nothing behind. The server cascade + endpoint are covered by the
// edge-function tests; the orchestration (server-then-wipe-then-sign-out) is thin glue over these.
import XCTest
import SwiftData
@testable import Ghawazi

final class AccountDeletionTests: XCTestCase {

    private func makeTransactionStore() throws -> TransactionStore {
        let container = try ModelContainer(for: Schema([TransactionDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return TransactionStore(modelContainer: container)
    }

    private func makeAccountStore() throws -> AccountStore {
        let container = try ModelContainer(for: Schema([AccountDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return AccountStore(modelContainer: container)
    }

    private func tx(_ amount: Int64) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: amount, currency: .omr), direction: .debit, date: Date())
    }

    func testDeleteAllEmptiesTransactionStore() async throws {
        let store = try makeTransactionStore()
        try await store.insert([tx(1000), tx(2000), tx(3000)])
        let before = try await store.fetchAll()
        XCTAssertEqual(before.count, 3)

        try await store.deleteAll()

        let after = try await store.fetchAll()
        XCTAssertTrue(after.isEmpty, "deleteAll must remove every transaction")
    }

    func testDeleteAllEmptiesAccountStore() async throws {
        let store = try makeAccountStore()
        try await store.insert(Account(name: "A", bankName: "Bank Muscat", type: .debit, currency: .omr))
        try await store.insert(Account(name: "B", bankName: "Alizz", type: .savings, currency: .omr))
        let before = try await store.fetchAll(includeArchived: true)
        XCTAssertEqual(before.count, 2)

        try await store.deleteAll()

        let remaining = try await store.fetchAll(includeArchived: true)
        XCTAssertTrue(remaining.isEmpty, "deleteAll must remove every account")
    }

    func testDeleteAllIsIdempotentOnEmptyStore() async throws {
        let store = try makeTransactionStore()
        try await store.deleteAll()   // no rows → must not throw
        let remaining = try await store.fetchAll()
        XCTAssertTrue(remaining.isEmpty)
    }

    /// S22 — "Clear history" calls deleteAll() through an `any TransactionRepository` reference (the type
    /// SettingsView holds), so pin that the protocol-typed path empties the store.
    func testClearHistoryViaRepositoryProtocolEmptiesStore() async throws {
        let repository: any TransactionRepository = try makeTransactionStore()
        for t in [tx(1000), tx(2000), tx(3000)] { try await repository.insert(t) }
        let before = try await repository.fetchAll()
        XCTAssertEqual(before.count, 3)

        try await repository.deleteAll()

        let after = try await repository.fetchAll()
        XCTAssertTrue(after.isEmpty, "clear history must empty the store through the protocol-typed call")
    }
}
