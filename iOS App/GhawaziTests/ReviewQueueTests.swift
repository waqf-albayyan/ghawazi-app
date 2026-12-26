// v0.4.3-alpha — Review queue.
// Done-when: confirming/correcting an item clears it from the queue and updates the transaction.
// The SwiftUI body can't be tested headlessly, so these drive the view model directly: the queue is
// the low-confidence set, confirm/resolveAfterEdit promote the transaction and drop it, and the pure
// `reviewed(_:)` mapping. In-memory repo double lives in ProtocolTests.swift (same target).
import XCTest
@testable import Ghawazi

@MainActor
final class ReviewQueueTests: XCTestCase {

    // MARK: - Fixtures

    private let accountId = UUID(uuidString: "D0000001-0000-0000-0000-000000000001")!

    private var accounts: [Account] {
        [Account(id: accountId, name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr)]
    }

    private func tx(
        merchant: String?,
        confidence: Confidence,
        date: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: 12_500, currency: .omr),
            direction: .debit,
            date: date,
            merchantName: merchant,
            confidence: confidence
        )
    }

    // MARK: - Pure review mapping

    func testReviewedRaisesLowToHighPreservingFields() {
        let original = tx(merchant: "Souq", confidence: .low)
        let reviewed = ReviewQueueViewModel.reviewed(original)

        XCTAssertEqual(reviewed.confidence.level, .high, "a vouched item is no longer low")
        XCTAssertEqual(reviewed.id, original.id, "same transaction, not a new one")
        XCTAssertEqual(reviewed.merchantName, "Souq")
        XCTAssertEqual(reviewed.amount, original.amount)
        XCTAssertEqual(reviewed.direction, original.direction)
    }

    func testReviewedLeavesHighUnchanged() {
        let original = tx(merchant: "Carrefour", confidence: .high)
        XCTAssertEqual(ReviewQueueViewModel.reviewed(original), original)
    }

    // MARK: - Queue contents (only low confidence)

    func testLoadShowsOnlyLowConfidenceItems() async throws {
        let repo = InMemoryTransactionRepository()
        try await repo.insert(tx(merchant: "High", confidence: .high))
        try await repo.insert(tx(merchant: "Medium", confidence: .medium))
        try await repo.insert(tx(merchant: "Low", confidence: .low))

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        XCTAssertFalse(viewModel.hasLoaded)

        await viewModel.load()

        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertEqual(viewModel.rows.count, 1, "only low-confidence items need review")
        XCTAssertEqual(viewModel.rows.first?.merchant, "Low")
        XCTAssertEqual(viewModel.rows.first?.confidenceLevel, .low)
    }

    func testTransactionLookupResolvesPendingItems() async throws {
        let repo = InMemoryTransactionRepository()
        let low = tx(merchant: "Low", confidence: .low)
        try await repo.insert(low)

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        XCTAssertNil(viewModel.transaction(id: low.id), "nothing resolves before load")

        await viewModel.load()

        XCTAssertEqual(viewModel.transaction(id: low.id), low)
        XCTAssertNil(viewModel.transaction(id: UUID()))
    }

    // MARK: - Done-when: confirm clears the item and updates the transaction

    func testConfirmClearsItemAndPersistsHighConfidence() async throws {
        let repo = InMemoryTransactionRepository()
        let low = tx(merchant: "Souq", confidence: .low)
        try await repo.insert(low)

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        await viewModel.load()
        XCTAssertEqual(viewModel.rows.count, 1)

        await viewModel.confirm(id: low.id)

        XCTAssertTrue(viewModel.rows.isEmpty, "confirmed item leaves the queue")
        let stored = try await repo.fetch(id: low.id)
        XCTAssertEqual(stored?.confidence.level, .high, "the transaction is updated to reviewed")
        XCTAssertEqual(stored?.merchantName, "Souq", "confirm accepts as-is, no field changes")
    }

    // MARK: - Done-when: correct clears the item and keeps the edit

    func testResolveAfterEditClearsItemAndKeepsEdit() async throws {
        let repo = InMemoryTransactionRepository()
        let low = tx(merchant: nil, confidence: .low)
        try await repo.insert(low)

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        await viewModel.load()
        XCTAssertEqual(viewModel.rows.count, 1)

        // The detail editor preserves confidence, so the edited transaction is still low here; the
        // queue is what promotes it on resolve.
        var edited = low
        edited.merchantName = "Lulu Hypermarket"
        XCTAssertEqual(edited.confidence.level, .low)

        await viewModel.resolveAfterEdit(edited)

        XCTAssertTrue(viewModel.rows.isEmpty, "corrected item leaves the queue")
        let stored = try await repo.fetch(id: low.id)
        XCTAssertEqual(stored?.merchantName, "Lulu Hypermarket", "the correction is persisted")
        XCTAssertEqual(stored?.confidence.level, .high, "and the item is marked reviewed")
    }

    // MARK: - Batch confirm (v0.12.3 — cut review burden)

    func testConfirmAllClearsTheWholeQueue() async throws {
        let repo = InMemoryTransactionRepository()
        let a = tx(merchant: "A", confidence: .low)
        let b = tx(merchant: "B", confidence: .low)
        try await repo.insert(a)
        try await repo.insert(b)
        try await repo.insert(tx(merchant: "C", confidence: .high))   // already fine, not in queue

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        await viewModel.load()
        XCTAssertEqual(viewModel.rows.count, 2)

        await viewModel.confirmAll()

        XCTAssertTrue(viewModel.rows.isEmpty, "all low-confidence items confirmed at once")
        let confirmedA = try await repo.fetch(id: a.id)
        XCTAssertEqual(confirmedA?.confidence.level, .high)
        let confirmedB = try await repo.fetch(id: b.id)
        XCTAssertEqual(confirmedB?.confidence.level, .high)
    }

    // MARK: - Correction telemetry (v0.12.3 — closes the Stage-11 carry-forward)

    private func makeTelemetry() -> (Telemetry, () -> Void) {
        let suite = "review-tel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let telemetry = Telemetry(defaults: defaults)
        telemetry.setEnabled(true)
        return (telemetry, { defaults.removePersistentDomain(forName: suite) })
    }

    func testRealEditRecordsACorrection() async throws {
        let (telemetry, cleanup) = makeTelemetry()
        defer { cleanup() }

        let repo = InMemoryTransactionRepository()
        let low = tx(merchant: nil, confidence: .low)
        try await repo.insert(low)
        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts, telemetry: telemetry)
        await viewModel.load()

        var edited = low
        edited.merchantName = "Lulu Hypermarket"     // an actual change
        await viewModel.resolveAfterEdit(edited)

        XCTAssertEqual(telemetry.snapshot().correctedLow, 1, "a real edit of a low item is a correction")
    }

    func testUnchangedResolveAndConfirmDoNotRecordCorrections() async throws {
        let (telemetry, cleanup) = makeTelemetry()
        defer { cleanup() }

        let repo = InMemoryTransactionRepository()
        let low = tx(merchant: "Souq", confidence: .low)
        try await repo.insert(low)
        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts, telemetry: telemetry)
        await viewModel.load()

        await viewModel.resolveAfterEdit(low)          // opened editor, saved no change → acceptance
        XCTAssertEqual(telemetry.snapshot().totalCorrected, 0)

        let other = tx(merchant: "Other", confidence: .low)
        try await repo.insert(other)
        await viewModel.load()
        await viewModel.confirm(id: other.id)          // swipe-confirm is never a correction
        XCTAssertEqual(telemetry.snapshot().totalCorrected, 0)
    }

    // MARK: - JI-22/JI-25: propagate success/failure instead of try?-flattening

    /// JI-25 — a genuine read failure sets a distinct `loadFailed` flag instead of resolving to an empty
    /// (indistinguishable from "all caught up") queue.
    func testLoadFailureSetsDistinctLoadFailedState() async throws {
        let viewModel = ReviewQueueViewModel(repository: AlwaysFailingReviewRepository(), accounts: accounts)
        await viewModel.load()
        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertTrue(viewModel.loadFailed, "a thrown read is distinct from a genuinely-empty backlog")
        XCTAssertTrue(viewModel.rows.isEmpty)
    }

    /// JI-22 — a write the store actually rejects is now surfaced (`confirm` returns `false`) instead of
    /// silently pretending to succeed; the transaction is left low-confidence in the store either way.
    func testConfirmReturnsFalseWhenTheStoreWriteFails() async throws {
        let repo = InMemoryTransactionRepository()
        let low = tx(merchant: "Souq", confidence: .low)
        try await repo.insert(low)
        let failing = UpdateFailingReviewRepository(inner: repo)
        let viewModel = ReviewQueueViewModel(repository: failing, accounts: accounts)
        await viewModel.load()

        let ok = await viewModel.confirm(id: low.id)
        XCTAssertFalse(ok, "the write failed, so `confirm` reports it instead of a silent no-op")
        let stored = try await repo.fetch(id: low.id)
        XCTAssertEqual(stored?.confidence.level, .low, "still low-confidence — the failed write never landed")
    }
}

// MARK: - JI-22/JI-25 test doubles

private actor AlwaysFailingReviewRepository: TransactionRepository {
    struct Failure: Error {}
    func insert(_ transaction: Transaction) async throws { throw Failure() }
    func update(_ transaction: Transaction) async throws { throw Failure() }
    func delete(id: UUID) async throws { throw Failure() }
    func deleteRawMessage(id: UUID) async throws { throw Failure() }
    func fetch(id: UUID) async throws -> Transaction? { throw Failure() }
    func fetch(query: TransactionQuery) async throws -> [Transaction] { throw Failure() }
    func fetchAll() async throws -> [Transaction] { throw Failure() }
}

private actor UpdateFailingReviewRepository: TransactionRepository {
    struct Failure: Error {}
    let inner: InMemoryTransactionRepository
    init(inner: InMemoryTransactionRepository) { self.inner = inner }
    func insert(_ transaction: Transaction) async throws { try await inner.insert(transaction) }
    func update(_ transaction: Transaction) async throws { throw Failure() }
    func delete(id: UUID) async throws { try await inner.delete(id: id) }
    func deleteRawMessage(id: UUID) async throws { try await inner.deleteRawMessage(id: id) }
    func fetch(id: UUID) async throws -> Transaction? { try await inner.fetch(id: id) }
    func fetch(query: TransactionQuery) async throws -> [Transaction] { try await inner.fetch(query: query) }
    func fetchAll() async throws -> [Transaction] { try await inner.fetchAll() }
}
