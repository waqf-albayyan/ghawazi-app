// A-1 — refund/reversal cues were unbounded substrings that flipped a plain debit's sign. A trailing
// marketing footer ("Refund policy: 14 days", "Non-refundable booking") or an Arabic fee description
// ("رسوم الاسترداد" — a refund FEE, i.e. a debit) contains the bare word "refund"/"استرداد" and was read
// as the transaction itself being refunded, at HIGH confidence on the shared card-processor path
// (`BankTemplate.extractOmanCardProcessorAlert`, used by Bank Muscat and Meethaq). Fixed by narrowing the
// cues to strictly predicative forms ("refunded", "refund of <amount>", "reversed", "تم استرداد المبلغ").
// See docs/Reviews/2026-07-27-audit-execution-plan.md §2.3 Group A, finding A-1.
import XCTest
@testable import Ghawazi

final class ReversalCueTests: XCTestCase {

    // MARK: - False positives (must stay a plain debit, not flip to a reversal credit)

    /// An invented card debit followed by an unrelated marketing footer containing "Refund".
    func testCardDebitWithRefundPolicyFooterStaysADebit() throws {
        let msg = "Card of a/c XXXX5961 used for OMR 2.000 at SILVER LANTERN SHOP on 18 Nov 2024 17:31. Avl Bal OMR 93.541. Refund policy: 14 days"
        let r = try XCTUnwrap(BankMuscatTemplate().extract(rawMessage: msg, senderId: "Bank Muscat", source: .shortcutsSMS))
        XCTAssertEqual(r.direction.value, .debit, "a refund POLICY footer must not flip a real debit to a credit")
        XCTAssertEqual(r.status, .posted, "not a reversal — just a marketing footer")
        XCTAssertEqual(r.amount.value?.amountMinor, 2_000)
    }

    /// "Non-refundable" contains "refund" as a bare substring — a booking-terms footer, not a reversal.
    func testCardDebitWithNonRefundableFooterStaysADebit() throws {
        let msg = "Card of a/c XXXX5961 used for OMR 5.000 at PAPER WING TRAVEL on 18 Nov 2024 17:31. Avl Bal OMR 10.000. Non-refundable booking."
        let r = try XCTUnwrap(BankMuscatTemplate().extract(rawMessage: msg, senderId: "Bank Muscat", source: .shortcutsSMS))
        XCTAssertEqual(r.direction.value, .debit, "'Non-refundable' must not be read as a completed refund")
        XCTAssertEqual(r.status, .posted)
    }

    /// Arabic: خصم (deduction) is the real signal; رسوم الاسترداد ("refund FEE") is a debit description,
    /// not the refund itself moving money back. The bare noun استرداد must not flip the sign to credit.
    func testArabicRefundFeeDoesNotFlipADebitToCredit() {
        let normalized = TemplateRegex.normalize("تم خصم 5.000 ر.ع رسوم الاسترداد من حسابك")
        XCTAssertEqual(HeuristicParser.direction(in: normalized), .debit,
                       "a refund FEE (رسوم الاسترداد) is a debit, not a reversal")
    }

    /// A bare "refunded"-shaped word inside a longer, unrelated token must not fire either (M-1 overlap).
    func testUnrelatedWordContainingRefundDoesNotTriggerReversal() {
        XCTAssertFalse(HeuristicParser.isReversal(in: "Please review our refundability terms before purchase"))
    }

    // MARK: - True positives (still recognised as a reversal → credit)

    /// The genuine reversal shape: same card-processor alert, ending in a predicative "has been reversed".
    func testCardProcessorReversalStillBooksACredit() throws {
        let msg = "Card of a/c XXXX5961 used for OMR 3.500 at KITE SPOKE STORE on 18 Nov 2024 17:31. Avl Bal OMR 12.000. Your payment has been refunded."
        let r = try XCTUnwrap(BankMuscatTemplate().extract(rawMessage: msg, senderId: "Bank Muscat", source: .shortcutsSMS))
        XCTAssertEqual(r.direction.value, .credit, "a genuine 'has been refunded' must still book a credit")
        XCTAssertEqual(r.status, .reversed)
    }

    func testEnglishRefundOfPhraseResolvesToCredit() {
        XCTAssertEqual(HeuristicParser.direction(in: "We processed a refund of 5.000 for your order"), .credit)
    }

    func testEnglishReversedWordResolvesToCredit() {
        XCTAssertEqual(HeuristicParser.direction(in: "Your transaction has been reversed"), .credit)
    }

    /// Arabic: a genuine "استرداد المبلغ" (refund of the amount) predicative phrase must still credit.
    func testArabicRefundOfAmountResolvesToCredit() {
        let normalized = TemplateRegex.normalize("تم استرداد المبلغ 5.000 ر.ع الى حسابك")
        XCTAssertEqual(HeuristicParser.direction(in: normalized), .credit)
        XCTAssertTrue(HeuristicParser.isReversal(in: "تم استرداد المبلغ 5.000 ر.ع الى حسابك"))
    }

    /// Arabic: a genuine "تم عكس العملية" (the operation was reversed) predicative phrase must still credit.
    func testArabicReversalOfOperationResolvesToCredit() {
        XCTAssertTrue(HeuristicParser.isReversal(in: "تم عكس العملية وسيتم إعادة المبلغ الى حسابك"))
    }
}
