// A-2 / PR-1 (audit 2026-08-05) — the spoken value on money surfaces.
//
// A-2 found that the repo-wide accessibility gate passes a file with one modifier and five unlabeled
// controls, and measured the result on the screens where it matters: ManualEntryView 11 controls / 1
// modifier, TransactionDetailView 21 / 1, BillSplitViews 15 / 2 — and ZERO `accessibilityValue` across
// all of them. `accessibilityValue` is the modifier that announces a value, so its absence on every
// money screen was the sharpest available signal.
//
// PR-1 found the year sparkline in `WrappedCard` carried no adjacent value at all, unlike the category
// rows which print their latest amount beside the line.
//
// These test the pure string-producing logic behind those fixes. What they specifically guard is that
// spoken money goes through `Money.displayString` — hand-formatting would drop the currency and OMR's
// three baisa digits, which is how a VoiceOver user ends up hearing "12.75" for OMR 12.750.
import XCTest
@testable import Ghawazi

final class MoneyScreenAccessibilityTests: XCTestCase {

    // MARK: - A-2: the manual-entry amount field

    /// The spoken value must be the PARSED amount with its currency, not the raw keystrokes — so what is
    /// announced is what will actually be saved.
    func testAmountValueSpeaksTheParsedMoneyWithCurrency() {
        let draft = ManualEntryDraft(accountId: UUID(), currency: .omr, amountText: "12.750",
                                     direction: .debit, date: Date(), merchantName: "", note: "")
        let normalized = ManualEntryDraft.normalizedAmountText(draft.amountText, currency: draft.currency,
                                                              locale: Locale(identifier: "en_US"))
        let money = try? Money(decimalString: normalized, currency: .omr)
        XCTAssertEqual(money?.displayString(), Money(amountMinor: 12_750, currency: .omr).displayString())
        // The OMR three-decimal scale must survive into speech — this is the whole point.
        XCTAssertTrue(money?.displayString().contains("750") == true,
                      "OMR baisa digits must survive into the spoken value: \(money?.displayString() ?? "nil")")
    }

    /// A comma-decimal locale types "12,750" on a decimal pad. The spoken value must agree with what the
    /// save path produces (MA-08), or VoiceOver would announce a 1000x-different figure from the one stored.
    func testAmountValueAgreesWithTheSavePathInACommaDecimalLocale() {
        let locale = Locale(identifier: "de_DE")
        let normalized = ManualEntryDraft.normalizedAmountText("12,750", currency: .omr, locale: locale)
        let spoken = try? Money(decimalString: normalized, currency: .omr)

        let draft = ManualEntryDraft(accountId: UUID(), currency: .omr, amountText: "12,750",
                                     direction: .debit, date: Date(), merchantName: "", note: "")
        guard case .success(let saved) = draft.makeTransaction(locale: locale) else {
            return XCTFail("the draft should build in a comma-decimal locale")
        }
        XCTAssertEqual(spoken, saved.amount,
                       "the spoken amount must equal the amount actually saved, in every locale")
    }

    // MARK: - PR-1: sparkline direction and range

    /// The sparkline is decorative (`.accessibilityHidden`) because its latest value is printed beside
    /// it — but direction was then conveyed by nothing at all. These pin the three verdicts.
    func testTrendDirectionReportsRiseFallAndFlat() {
        func trend(_ points: [Int64]) -> CategoryTrend {
            CategoryTrend(categoryId: UUID(), currency: .omr, points: points)
        }
        XCTAssertEqual(TrendSparklineAccessibility.direction(for: trend([100, 200, 300])),
                       LocalizedTestString.string("Trending up"))
        XCTAssertEqual(TrendSparklineAccessibility.direction(for: trend([300, 200, 100])),
                       LocalizedTestString.string("Trending down"))
        // Equal endpoints are "steady" even when the middle moved — the endpoints are what the phrase claims.
        XCTAssertEqual(TrendSparklineAccessibility.direction(for: trend([100, 900, 100])),
                       LocalizedTestString.string("Steady"))
    }

    /// An all-zero year has nothing to scale against, so the caption is suppressed rather than reading
    /// "Low 0 · High 0" — a caption that says nothing is worse than no caption.
    func testYearRangeCaptionIsNilWhenNothingWasSpent() {
        XCTAssertNil(TrendSparklineAccessibility.rangeCaption(monthlySpend: Array(repeating: 0, count: 12),
                                                              currency: .omr))
    }

    /// A quiet month is a real zero and must be included in the low — hiding it would misstate the range
    /// the line is actually drawn against.
    func testYearRangeCaptionIncludesAQuietMonthAsTheLow() {
        var months = Array(repeating: Int64(120_000), count: 12)
        months[3] = 0
        months[7] = 480_000
        let caption = TrendSparklineAccessibility.rangeCaption(monthlySpend: months, currency: .omr)
        let text = try? XCTUnwrap(caption)
        XCTAssertTrue(text?.contains(Money(amountMinor: 0, currency: .omr).displayString()) == true,
                      "a zero-spend month is the real low: \(text ?? "nil")")
        XCTAssertTrue(text?.contains(Money(amountMinor: 480_000, currency: .omr).displayString()) == true,
                      "the peak month must be the high: \(text ?? "nil")")
    }
}
