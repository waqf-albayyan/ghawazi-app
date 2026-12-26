// A-2 — decline cues (declinedKeywords) were unbounded substrings scanned across the WHOLE message, not
// just the words describing this transaction's own status. A routine Arabic footer fragment ("لم يتم
// استلام كشف حسابك؟" — "have you not received your statement?") or a merchant literally named "CANCELLED
// FLIGHTS LTD" silently flipped a genuine debit to "declined" (money did not move) → the message was
// dropped with NO transaction recorded and no review entry — the mirror image of A-1, and worse: a wrong
// sign is at least visible, a missing row is not. Fixed by requiring the English cues to be used
// predicatively (not immediately after "at"/"by"/"in" — a merchant marker — or "a"/"an" — a generic-noun
// article) and by narrowing "لم يتم" to the specific transaction-failure verbs it needs to be paired with.
// See docs/Reviews/2026-07-27-audit-execution-plan.md §2.3 Group A, finding A-2.
import XCTest
@testable import Ghawazi

final class DeclineCueTests: XCTestCase {

    // MARK: - False positives (must NOT be treated as a decline — the debit must still be booked)

    /// The exact repro: a real debit followed by an unrelated Arabic footer question that happens to
    /// contain the decline phrase "لم يتم" ("has not been") with no bearing on this transaction.
    func testArabicFooterQuestionDoesNotSuppressARealDebit() {
        let msg = "تم خصم 5.000 ر.ع من حسابك بتاريخ 12/06/2026. لم يتم استلام كشف حسابك؟ اتصل بنا"
        XCTAssertFalse(HeuristicParser.isDeclined(in: msg), "an unrelated footer question must not read as a decline")

        let r = HeuristicParser().parse(rawMessage: msg, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(r?.direction.value, .debit, "the real debit must still be booked, not silently dropped")
        XCTAssertEqual(r?.amount.value?.amountMinor, 5_000)
    }

    /// "To report **a failed** transaction call …" is a generic call-to-action noun phrase, not this
    /// message's own status ("your transaction failed").
    func testGenericFailedTransactionFooterDoesNotSuppress() {
        let msg = "Card of a/c XXXX9236 used for OMR 12.456 at CEDAR LOOM MARKET on 24 Sep 2024 17:25. Avl Bal OMR 56.789. To report a failed transaction open the help page."
        XCTAssertFalse(HeuristicParser.isDeclined(in: msg),
                       "'a failed transaction' in a call-to-action footer must not flip a posted debit to declined")
    }

    /// A merchant literally named "CANCELLED FLIGHTS LTD" must not be read as this transaction's status —
    /// the word directly follows the merchant marker "at", not a predicate like "was cancelled".
    func testMerchantNamedCancelledDoesNotSuppressTheDebit() {
        let msg = "OMR 5.000 debited from card 1234 at CANCELLED FLIGHTS LTD on 19/06/2026"
        XCTAssertFalse(HeuristicParser.isDeclined(in: msg), "the merchant's own name must not read as a decline")

        let r = HeuristicParser().parse(rawMessage: msg, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(r?.direction.value, .debit, "the real debit must still be booked")
        XCTAssertEqual(r?.amount.value?.amountMinor, 5_000)
    }

    // MARK: - True positives (a genuine decline must still be recognised and suppressed)

    func testGenuineEnglishDeclineIsStillSuppressed() {
        XCTAssertTrue(HeuristicParser.isDeclined(in: "Your payment was declined due to insufficient balance"))

        let generic = GenericBankTemplate()
        XCTAssertNil(generic.parse(rawMessage: "Transaction declined: OMR 5.000 at SHOP. Insufficient funds.",
                                   senderId: nil, source: .shortcutsSMS, bankId: nil),
                     "a genuine decline must still suppress the phantom debit")
    }

    /// The decline word need not be adjacent to "at"/"a"/"an" to be excluded — only immediately *after*
    /// one of those markers is excluded. "was declined at ATM" must still be recognised.
    func testDeclineFollowedByAtStillMatchesWhenNotPrecededByIt() {
        XCTAssertTrue(HeuristicParser.isDeclined(in: "Your withdrawal was declined at ATM due to insufficient funds"))
    }

    func testGenuineArabicRefusalIsStillSuppressed() {
        XCTAssertTrue(HeuristicParser.isDeclined(in: "تم رفض معاملة بطاقتك بسبب عدم كفاية الرصيد"),
                      "رفض (refused) is an unambiguous decline verb")
    }

    /// The narrowed "لم يتم <verb>" form must still fire when paired with a genuine failure verb.
    func testArabicLamYatimWithFailureVerbIsStillSuppressed() {
        XCTAssertTrue(HeuristicParser.isDeclined(in: "لم يتم تنفيذ العملية بسبب رصيد غير كافٍ"))
    }

    /// A Thawani decline with an amount and balance must still be suppressed.
    func testThawaniDeclinedFixtureIsSuppressed() throws {
        let sample = try XCTUnwrap(try loadBankFixtures("Thawani", fileName: "format-samples.json").samples
            .first { $0.type == "declined" })
        let result = try XCTUnwrap(ThawaniTemplate().extract(rawMessage: sample.raw, senderId: sample.senderId, source: .shortcutsSMS))
        XCTAssertEqual(result.status, .declined)
    }
}
