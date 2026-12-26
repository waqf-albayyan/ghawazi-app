// v0.11.1-alpha — Redacted-sample test cohort.
// Done-when: testers run on redacted data. Verifies the seeding mechanism is idempotent and never
// stomps a tester's own data (the build gate itself is a compile-time #if and isn't asserted here).
import XCTest
import SwiftData
@testable import Ghawazi

final class DemoCohortTests: XCTestCase {

    private func makeStores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    func testSeedsIntoEmptyStores() async throws {
        let (tx, acc) = try makeStores()
        let didSeed = try await SampleData.seedDemoCohort(accountRepository: acc, transactionRepository: tx)
        XCTAssertTrue(didSeed)
        let seededAccounts = try await acc.fetchAll(includeArchived: true)
        XCTAssertEqual(seededAccounts.count, SampleData.accounts.count)
        let seededTransactions = try await tx.fetchAll()
        XCTAssertEqual(seededTransactions.count, SampleData.transactions.count)
    }

    func testSecondSeedIsNoOp() async throws {
        let (tx, acc) = try makeStores()
        _ = try await SampleData.seedDemoCohort(accountRepository: acc, transactionRepository: tx)
        let didSeedAgain = try await SampleData.seedDemoCohort(accountRepository: acc, transactionRepository: tx)
        XCTAssertFalse(didSeedAgain, "must not re-seed when data already exists")
        let accountsAfterReseed = try await acc.fetchAll(includeArchived: true)
        XCTAssertEqual(accountsAfterReseed.count, SampleData.accounts.count)
        let transactionsAfterReseed = try await tx.fetchAll()
        XCTAssertEqual(transactionsAfterReseed.count, SampleData.transactions.count)
    }

    func testDoesNotSeedOverATestersOwnData() async throws {
        let (tx, acc) = try makeStores()
        // Tester added their own account first → cohort must not inject sample data over it.
        try await acc.insert(Account(name: "My Bank", bankName: "X", type: .debit, currency: .omr))
        let didSeed = try await SampleData.seedDemoCohort(accountRepository: acc, transactionRepository: tx)
        XCTAssertFalse(didSeed)
        let testerAccounts = try await acc.fetchAll(includeArchived: true)
        XCTAssertEqual(testerAccounts.count, 1)
        let testerTransactions = try await tx.fetchAll()
        XCTAssertTrue(testerTransactions.isEmpty)
    }

    func testCohortIsRedactedSyntheticOMR() {
        // The cohort is the in-repo SampleData set: OMR, deterministic ids, no real PII.
        XCTAssertFalse(SampleData.transactions.isEmpty)
        XCTAssertTrue(SampleData.transactions.allSatisfy { $0.amount.currency == .omr })
    }
}
