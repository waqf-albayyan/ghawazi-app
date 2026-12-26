// SEC-079/080 — a restore must reject a snapshot with an orphan transaction (one referencing an account
// present in neither the snapshot nor the store) as a WHOLE, before writing anything (no half-apply).
import XCTest
import SwiftData
@testable import Ghawazi

final class BackupReferentialIntegrityTests: XCTestCase {

    private func makeStores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    func testOrphanTransactionRejectsWholeRestoreWithoutWriting() async throws {
        let (tx, acc) = try makeStores()
        let service = BackupService(transactions: tx, accounts: acc, destination: InMemoryDest())

        let realAccount = Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr)
        let orphan = Transaction(
            accountId: UUID(),   // references NO account in the snapshot or store
            amount: Money(amountMinor: 5_000, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 1_000_000),
            merchantName: "Ghost"
        )
        let snapshot = BackupSnapshot(accounts: [realAccount], transactions: [orphan])

        do {
            try await service.apply(snapshot)
            XCTFail("Expected BackupError.referentialIntegrity")
        } catch BackupError.referentialIntegrity {
            // Correct — and nothing must have been written (no half-apply): the valid account is absent too.
            let accounts = try await acc.fetchAll(includeArchived: true)
            let txns = try await tx.fetchAll()
            XCTAssertTrue(accounts.isEmpty, "No account should be written when the restore is rejected")
            XCTAssertTrue(txns.isEmpty)
        }
    }

    func testValidSnapshotStillApplies() async throws {
        let (tx, acc) = try makeStores()
        let service = BackupService(transactions: tx, accounts: acc, destination: InMemoryDest())
        let account = Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr)
        let good = Transaction(
            accountId: account.id,
            amount: Money(amountMinor: 5_000, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 1_000_000),
            merchantName: "Carrefour"
        )
        try await service.apply(BackupSnapshot(accounts: [account], transactions: [good]))
        let accountIds = try await acc.fetchAll(includeArchived: true).map(\.id)
        let txIds = try await tx.fetchAll().map(\.id)
        XCTAssertEqual(accountIds, [account.id])
        XCTAssertEqual(txIds, [good.id])
    }
}

private actor InMemoryDest: BackupDestination {
    private var stored: Data?
    func write(_ data: Data) async throws { stored = data }
    func read() async throws -> Data? { stored }
}
