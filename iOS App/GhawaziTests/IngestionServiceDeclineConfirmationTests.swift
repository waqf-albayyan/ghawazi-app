// FIX 7(b) follow-up (reachability): a decline/failed marker elsewhere in the message must make the
// stored transaction actually reachable in the review queue. `ReviewQueueViewModel`/`RootTabView` query
// the PERSISTED transaction by `confidence.level` (`TransactionQuery(maxConfidenceLevel:)`), not the
// in-memory `ReviewItem` `IngestionService.storeAndClassify` builds and returns — no caller persists that
// row. Before this fix, a high-confidence-but-decline-flagged parse stored with `confidence.level == .high`
// and was therefore invisible to any confidence-filtered query, even though the returned `Outcome` said
// `.storedForReview`. `makeTransaction` now floors the stored confidence to the review-queue level
// whenever `needsDeclineConfirmation` is set.
import XCTest
import SwiftData
@testable import Ghawazi

final class IngestionServiceDeclineConfirmationTests: XCTestCase {

    private func makeStore() throws -> TransactionStore {
        let container = try ModelContainer(for: Schema([TransactionDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return TransactionStore(modelContainer: container)
    }

    private final class FixedParser: MessageParser, @unchecked Sendable {
        let result: ParseResult?
        init(_ result: ParseResult?) { self.result = result }
        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? { result }
    }

    func testHighConfidenceDeclineFlaggedParseFloorsConfidenceAndReachesReviewQueue() async throws {
        let store = try makeStore()
        let acct = UUID()
        // Every required field is HIGH confidence — without the fix, `overallConfidence` (and therefore
        // the stored transaction's confidence) would be `.high`, and `needsDeclineConfirmation` alone
        // never touched it.
        let result = ParseResult(
            rawMessage: "decline test message", importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: .high),
            needsDeclineConfirmation: true
        )
        let service = IngestionService(parser: FixedParser(result), repository: store, resolveAccountId: { _ in acct })
        let outcome = try await service.ingest(rawMessage: "decline test message")

        guard case .storedForReview(let tx, let review) = outcome else {
            return XCTFail("expected .storedForReview, got \(outcome)")
        }
        XCTAssertEqual(review.transactionId, tx.id)
        XCTAssertEqual(tx.confidence.level, Confidence.reviewQueueLevel,
                       "the stored confidence must be floored so a confidence-filtered query surfaces it")

        // Re-fetch straight from the repository — simulating a fresh `ReviewQueueViewModel.load()` —
        // to confirm the PERSISTED row (not just this call's in-memory Outcome) is reachable.
        let stored = try await store.fetchAll()
        XCTAssertEqual(stored.first?.id, tx.id)
        XCTAssertEqual(stored.first?.confidence.level, Confidence.reviewQueueLevel)
    }

    func testNonDeclineHighConfidenceParseIsUnaffected() async throws {
        let store = try makeStore()
        let acct = UUID()
        let result = ParseResult(
            rawMessage: "ordinary message", importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: .high)
        )
        let service = IngestionService(parser: FixedParser(result), repository: store, resolveAccountId: { _ in acct })
        let outcome = try await service.ingest(rawMessage: "ordinary message")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.confidence.level, .high, "the floor must only apply when needsDeclineConfirmation is set")
    }
}
