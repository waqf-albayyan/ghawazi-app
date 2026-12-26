import XCTest
@testable import Ghawazi

final class AppEnvironmentTests: XCTestCase {

    // MARK: - SampleData shape

    func testSampleAccountsNonEmpty() {
        XCTAssertGreaterThan(SampleData.accounts.count, 0)
    }

    func testSampleCategoriesNonEmpty() {
        XCTAssertGreaterThan(SampleData.categories.count, 0)
    }

    func testSampleTransactionsNonEmpty() {
        XCTAssertGreaterThan(SampleData.transactions.count, 0)
    }

    func testSampleTransactionsHaveMixedDirection() {
        let directions = Set(SampleData.transactions.map(\.direction))
        XCTAssertTrue(directions.contains(.credit), "No credit transactions in sample data")
        XCTAssertTrue(directions.contains(.debit),  "No debit transactions in sample data")
    }

    func testSampleTransactionsHaveMixedConfidence() {
        let levels = Set(SampleData.transactions.map(\.confidence.level))
        XCTAssertTrue(levels.contains(.high), "No high-confidence transactions in sample data")
        XCTAssertTrue(levels.contains(.low),  "No low-confidence transactions — review badge can't be exercised")
    }

    func testSampleTransactionAmountsPositive() {
        for tx in SampleData.transactions {
            XCTAssertGreaterThan(tx.amount.amountMinor, 0, "Transaction \(tx.id) has non-positive amount")
        }
    }

    func testSampleTransactionIdsUnique() {
        let ids = SampleData.transactions.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "Duplicate transaction IDs in sample data")
    }

    // MARK: - Seeding round-trip

    func testSeedInsertsAllTransactions() async throws {
        let controller = PersistenceController(inMemory: true)
        let store = TransactionStore(modelContainer: controller.container)
        try await SampleData.seed(into: store)
        let all = try await store.fetchAll()
        XCTAssertEqual(all.count, SampleData.transactions.count)
    }

    func testSeedPreservesIDs() async throws {
        let controller = PersistenceController(inMemory: true)
        let store = TransactionStore(modelContainer: controller.container)
        try await SampleData.seed(into: store)
        let storedIds = Set(try await store.fetchAll().map(\.id))
        let expectedIds = Set(SampleData.transactions.map(\.id))
        XCTAssertEqual(storedIds, expectedIds)
    }

    func testSeedPreservesAmounts() async throws {
        let controller = PersistenceController(inMemory: true)
        let store = TransactionStore(modelContainer: controller.container)
        try await SampleData.seed(into: store)
        let stored = Dictionary(uniqueKeysWithValues: try await store.fetchAll().map { ($0.id, $0) })
        for original in SampleData.transactions {
            let fetched = try XCTUnwrap(stored[original.id], "Missing transaction \(original.id)")
            XCTAssertEqual(fetched.amount.amountMinor, original.amount.amountMinor)
            XCTAssertEqual(fetched.direction, original.direction)
            XCTAssertEqual(fetched.confidence.level, original.confidence.level)
        }
    }
}
