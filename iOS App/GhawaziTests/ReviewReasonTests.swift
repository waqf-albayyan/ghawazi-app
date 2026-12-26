// v0.13.8 — ReviewReason: the derived, human-readable "why this needs a look" string.
import XCTest
@testable import Ghawazi

final class ReviewReasonTests: XCTestCase {

    func testHighConfidenceHasNoReason() {
        XCTAssertNil(ReviewReason.text(confidence: .high, amountCurrency: .omr, accountCurrency: .omr))
    }

    func testForeignCurrencyIsTheReason() {
        let r = ReviewReason.text(confidence: Confidence(level: .medium, score: 0.6),
                                  amountCurrency: Currency(code: "USD"), accountCurrency: .omr)
        XCTAssertEqual(r?.contains("USD"), true, "the unusual currency should be named")
    }

    func testLowConfidenceFallsBackToConfidenceReason() {
        let r = ReviewReason.text(confidence: Confidence(level: .low, score: 0.2),
                                  amountCurrency: .omr, accountCurrency: .omr)
        XCTAssertEqual(r?.contains("low confidence"), true)
    }

    func testUnknownAccountTreatsNonOMRAsUnusual() {
        let r = ReviewReason.text(confidence: Confidence(level: .low, score: 0.2),
                                  amountCurrency: Currency(code: "AED"), accountCurrency: nil)
        XCTAssertEqual(r?.contains("AED"), true)
    }

    // MARK: - FIX 7(b): decline-confirmation reason

    /// A decline/failed cue found elsewhere in the message routes the transaction to review REGARDLESS
    /// of confidence (`IngestionService.storeAndClassify`), so the reason must still surface even at
    /// `.high` confidence — where every other reason above quietly returns `nil`.
    func testDeclineConfirmationTakesPriorityOverHighConfidence() {
        let r = ReviewReason.text(confidence: .high, amountCurrency: .omr, accountCurrency: .omr,
                                  needsDeclineConfirmation: true)
        XCTAssertNotNil(r, "a decline-flagged parse needs a look even at high confidence")
        XCTAssertEqual(r?.localizedCaseInsensitiveContains("declined"), true)
    }

    /// A low-confidence transaction that ISN'T decline-flagged still gets the ordinary confidence-based
    /// reason — the new parameter must not change existing behavior when it's false/absent.
    func testAbsentDeclineConfirmationLeavesOtherReasonsUnchanged() {
        let r = ReviewReason.text(confidence: Confidence(level: .low, score: 0.2),
                                  amountCurrency: .omr, accountCurrency: .omr)
        XCTAssertEqual(r?.contains("low confidence"), true)
    }

    func testDeclineConfirmationConvenienceOverStoredTransaction() {
        let tx = Transaction(accountId: UUID(), amount: Money(amountMinor: 1_000, currency: .omr),
                             direction: .debit, date: Date(), confidence: .high)
        let r = ReviewReason.text(for: tx, account: nil, needsDeclineConfirmation: true)
        XCTAssertEqual(r?.localizedCaseInsensitiveContains("declined"), true)
    }
}
