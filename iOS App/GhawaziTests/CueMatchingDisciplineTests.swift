// M-1 — cross-cutting fix: two matching disciplines coexisted in the parser. Word-bounded regex
// (`secondaryDebitPatterns`, `secondaryCreditPatterns`, `transferToPatterns`) already guarded against a
// cue firing inside an unrelated longer word ("deposit" can never trip `\bpos\b`); bare `String.contains`
// (`creditKeywords`, `debitKeywords`, `primaryCredit/DebitKeywords`, `refundKeywords`, `declinedKeywords`,
// `standingOrderKeywords`, and both `MessageClassifier` sets) did not — A-1 and A-2 are direct
// consequences. Every keyword list was converted to word-bounded regex patterns, with the Arabic
// credit/debit roots tolerating the one prefix real bank wording glues onto them with no space
// (`(?:ال)?خصم` — ICU's `\b` does not segment Arabic on an attached proclitic). This file is the
// regression guard the audit calls for: no cue in any converted list may match inside a longer,
// unrelated word, in either script. See
// docs/Reviews/2026-07-27-audit-execution-plan.md §2.5 ("one matching discipline", was M-1).
import XCTest
@testable import Ghawazi

final class CueMatchingDisciplineTests: XCTestCase {

    /// Folds + normalizes `text` exactly as the engine does before handing it to a `folded:` entry point,
    /// then checks every pattern in `patterns` the same way `HeuristicParser.matchesAny` does.
    private func anyMatches(_ patterns: [String], in text: String) -> Bool {
        let folded = TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(text))
        return patterns.contains { TemplateRegex.contains(folded, pattern: $0, alreadyNormalized: true) }
    }

    // MARK: - Latin cues: never fire inside a longer, unrelated word

    func testCreditDebitCuesDoNotFireInsideLongerLatinWords() {
        let all = HeuristicParser.creditPatterns + HeuristicParser.debitPatterns
            + HeuristicParser.primaryCreditPatterns + HeuristicParser.primaryDebitPatterns
        XCTAssertFalse(anyMatches(all, in: "Your account was discredited in the report"),
                       "'credited' must not fire inside 'discredited'")
        XCTAssertFalse(anyMatches(all, in: "The prewithdrawnly noted figure was corrected"),
                       "'withdrawn' must not fire inside a longer compound")
    }

    func testRefundCuesDoNotFireInsideLongerLatinWords() {
        XCTAssertFalse(anyMatches(HeuristicParser.refundPatterns, in: "An unreversed transaction remains pending"),
                       "'reversed' must not fire inside 'unreversed'")
        XCTAssertFalse(anyMatches(HeuristicParser.refundPatterns, in: "Please check our refundability policy"),
                       "the bare 'refund' substring must never fire (A-1) — only predicative forms may")
    }

    func testDeclineCuesDoNotFireInsideLongerLatinWords() {
        XCTAssertFalse(anyMatches(HeuristicParser.declinedPatterns, in: "An undeclined item remains on the list"),
                       "'declined' must not fire inside 'undeclined'")
        XCTAssertFalse(anyMatches(HeuristicParser.declinedPatterns, in: "The uncancelled reservation still stands"),
                       "'cancelled' must not fire inside 'uncancelled'")
    }

    func testStandingOrderCuesDoNotFireInsideLongerLatinWords() {
        XCTAssertFalse(anyMatches(HeuristicParser.standingOrderKeywords, in: "A misinstallmentary note was added"),
                       "'installment' must not fire inside an unrelated compound")
    }

    func testMessageClassifierCuesDoNotFireInsideLongerLatinWords() {
        XCTAssertFalse(anyMatches(MessageClassifier.otpMarkers, in: "The biotpsy results are ready"),
                       "'otp' must not fire inside an unrelated word")
        XCTAssertFalse(anyMatches(MessageClassifier.promoMarkers, in: "The voucherless checkout completed"),
                       "'voucher' must not fire inside 'voucherless'")
    }

    // MARK: - Arabic cues: never fire inside a longer, unrelated word — but the one attached proclitic
    // real bank wording actually uses (`ال`) must still be tolerated.

    func testArabicCreditDebitRootsMatchTheBareWordAndTheAlPrefixedForm() {
        // Baseline: the bare root still matches, spaced normally.
        XCTAssertEqual(HeuristicParser.direction(in: "تم خصم مبلغ من حسابك"), .debit)
        // The attached `ال` (the) proclitic — glued with no space, as real Bank Muscat wording does
        // ("بطاقة الخصم المباشر") — must still be tolerated, not just the bare root.
        XCTAssertTrue(anyMatches(HeuristicParser.debitPatterns, in: "بطاقة الخصم المباشر"),
                      "the attached 'ال' proclitic on خصم must still be tolerated")
        XCTAssertTrue(anyMatches(HeuristicParser.creditPatterns, in: "تمت عملية الإيداع بنجاح"),
                      "the attached 'ال' proclitic on إيداع must still be tolerated")
    }

    func testArabicCreditDebitRootsDoNotFireInsideAnUnrelatedLongerWord() {
        // A synthetic wrapper (unrelated letters glued on both sides, no space) — not the tolerated `ال`
        // prefix — must not match. Proves the fix is a genuine boundary, not a bare substring search.
        XCTAssertFalse(anyMatches(HeuristicParser.debitPatterns, in: "طخصمط لا علاقة له بالمعاملة"),
                       "خصم glued inside an unrelated word must not fire")
        XCTAssertFalse(anyMatches(HeuristicParser.creditPatterns, in: "طإيداعط لا علاقة له بالمعاملة"),
                       "إيداع glued inside an unrelated word must not fire")
    }

    /// A possessive/object suffix glued directly onto the root ("خصمك" — "your deduction") is, by the
    /// same no-space-attachment logic, also excluded — a deliberately conservative scope: only the
    /// prefix real bank wording actually uses is tolerated, so a suffixed form fails safe (no match)
    /// rather than risking a different false positive.
    func testArabicRootWithAttachedSuffixDoesNotFalselyMatch() {
        // "خصمك" ("your deduction") — the leading boundary is fine (preceded by a space), but the
        // trailing `ك` (possessive suffix) attaches with no space, so the required trailing boundary
        // fails and the match is correctly refused.
        XCTAssertFalse(anyMatches(HeuristicParser.debitPatterns, in: "معاملة خصمك غير واضحة"),
                       "a root with an attached suffix must not fire as a bare standalone occurrence")
    }

    func testArabicRefundCuesDoNotFireOnTheRefundFeeFalsePositive() {
        // A-1's Arabic repro: رسوم الاسترداد ("refund FEE") is a debit description, not the refund
        // itself — the bare noun استرداد must not fire.
        XCTAssertFalse(anyMatches(HeuristicParser.refundPatterns, in: "رسوم الاسترداد مستحقة"),
                       "a refund FEE description must not read as a completed reversal")
        // But the genuine predicative form must still fire.
        XCTAssertTrue(anyMatches(HeuristicParser.refundPatterns, in: "تم استرداد المبلغ الى حسابك"))
    }

    func testArabicDeclineCuesDoNotFireOnAnUnrelatedSentenceOpener() {
        // A-2's Arabic repro: لم يتم ("has not been") is a routine sentence opener, unrelated to a decline.
        XCTAssertFalse(anyMatches(HeuristicParser.declinedPatterns, in: "لم يتم استلام كشف حسابك؟"),
                       "a routine 'have you not received…' opener must not read as a decline")
        // But the same phrase paired with a genuine failure verb must still fire.
        XCTAssertTrue(anyMatches(HeuristicParser.declinedPatterns, in: "لم يتم تنفيذ العملية"))
    }
}
