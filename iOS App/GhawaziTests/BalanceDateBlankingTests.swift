// A-3 — every other field extractor (`amount`, `decimalsExcludingBalance`, `account`) runs against
// `dateBlanked` text; `balance(in:decimals:currency:)` was the one extractor still searching the raw
// message. Its label gap (`[^\d]{0,8}?`) is short enough to reach past a label like "as on "/"as of "
// (7 chars) into an adjacent date, so "Bal as on 12/06/2026 is OMR 250.000" captured the date's
// day-of-month ("12") as the balance instead of the real figure — and a corrupted balance also poisons
// `balanceLedger.reconcile(parsedBalance:)`, which calls `result.boostedToHigh()` on a match, not just a
// display value. Fixed by threading the already-computed `dateBlanked` text into `balance(...)` (mirrors
// `amount(...)`) and forbidding `/`/`-` inside the label gap as a second, independent guard.
// See docs/Reviews/2026-07-27-audit-execution-plan.md §2.3 Group A, finding A-3.
import XCTest
@testable import Ghawazi

final class BalanceDateBlankingTests: XCTestCase {

    private func balance(_ text: String) -> Money? {
        let normalized = TemplateRegex.normalize(text)
        let decimals = HeuristicParser.decimalNumbers(in: normalized, alreadyNormalized: true)
        return HeuristicParser.balance(in: normalized, decimals: decimals, currency: .omr, alreadyNormalized: true)
    }

    /// The exact repro: a label whose short gap reaches into the adjacent date and captures its
    /// day-of-month (12) instead of refusing the match. After the fix the date is blanked first, so the
    /// gap can no longer reach a real figure at all here — the safe outcome is "no balance", never the
    /// wrong one.
    func testLabelGapNoLongerCapturesDayOfMonthAsBalance() {
        let result = balance("Bal as on 12/06/2026 is OMR 250.000")
        XCTAssertNotEqual(result?.amountMinor, 12_000, "must never book the date's day-of-month as the balance")
        XCTAssertNil(result, "the date-blanked gap can no longer reach OMR 250.000 either — safe refusal, not a guess")
    }

    /// Same defect, a different label wording ("as of") and a different date field (day-of-month again,
    /// here the day happens to be "03").
    func testLabelGapNoLongerCapturesDateFragmentWithAsOfWording() {
        let result = balance("Balance as of 03/07/2026: OMR 1,480.250")
        XCTAssertNotEqual(result?.amountMinor, 3_000, "must never book a date fragment as the balance")
        XCTAssertNil(result)
    }

    /// A shorter label ("Available balance on") leaves the gap enough room to reach past the (now
    /// blanked) date and recover the REAL figure — the fix doesn't just fail closed, it fixes the value
    /// when the gap can still reach it once the date is out of the way.
    func testShorterLabelRecoversTheRealBalanceOnceDateIsBlanked() {
        let result = balance("Available balance on 12/06/2026 is OMR 1,480.250")
        XCTAssertEqual(result?.amountMinor, 1_480_250, "the real balance must be recovered now that the date can't be captured instead")
    }

    /// Control: the layout that was already correct (balance figure immediately after the label, no date
    /// in between) must be completely unaffected.
    func testBalanceImmediatelyAfterLabelStillWorks() {
        let result = balance("Avl Bal OMR 250.000 on 12/06/2026")
        XCTAssertEqual(result?.amountMinor, 250_000)
    }

    /// End-to-end: the fixed balance must flow through a full heuristic parse, distinct from the
    /// transaction amount (proving `amount` and `balance` don't collide once the date is blanked for both).
    func testFixedBalanceFlowsThroughFullParse() throws {
        let r = try XCTUnwrap(HeuristicParser().parse(
            rawMessage: "Card debited OMR 5.000 from a/c 1234. Available balance on 12/06/2026 is OMR 1,480.250",
            senderId: nil, source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 5_000)
        XCTAssertEqual(r.balance.value?.amountMinor, 1_480_250)
    }

    /// The label gap also forbids `/` and `-` directly (independent of date-blanking, belt-and-suspenders)
    /// so a lazy run can never bridge across a slash/dash to reach an unrelated number right next to it.
    func testLabelPatternGapExcludesSlashAndDash() {
        XCTAssertFalse(TemplateRegex.contains("Bal-9999.000", pattern: HeuristicParser.balanceLabelPattern),
                       "the gap must not cross a literal '-' to reach an unrelated figure")
        XCTAssertFalse(TemplateRegex.contains("Bal/9999.000", pattern: HeuristicParser.balanceLabelPattern),
                       "the gap must not cross a literal '/' to reach an unrelated figure")
    }
}
