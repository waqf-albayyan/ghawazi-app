// [comp pilot] merge target: iOS App/GhawaziTests/SubscriptionSummaryServiceTests.swift — implemented
//
// Feature #9 — pure summary math for the Subscriptions surface. Exercises monthly normalization across
// every cadence, exclusion of inactive/credit items, the due-this-month window, and mixed-currency
// handling, all against a deterministic Gulf-pinned calendar.
import XCTest
@testable import Ghawazi

final class SubscriptionSummaryServiceTests: XCTestCase {

    private let svc = SubscriptionSummaryService()
    private let cal = ReportingService.reportCalendar

    // MARK: - Builders

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }

    private func item(
        _ name: String,
        minor: Int64,
        currency: Currency = .omr,
        freq: RecurrenceFrequency = .monthly,
        direction: TransactionDirection = .debit,
        due: Date,
        active: Bool = true
    ) -> RecurringItem {
        RecurringItem(
            id: UUID(), name: name,
            amount: Money(amountMinor: minor, currency: currency),
            frequency: freq, direction: direction,
            nextDueDate: due, isActive: active, createdAt: due
        )
    }

    // MARK: - Monthly normalization across cadences

    func testMonthlyEquivalentPerCadence() {
        // weekly 1.000 → 52000/12 ≈ 4333.33 → 4333
        XCTAssertEqual(SubscriptionSummaryService.monthlyEquivalentMinor(
            of: item("w", minor: 1_000, freq: .weekly, due: date(2026, 7, 1))), 4_333)
        // biweekly 1.000 → 26000/12 ≈ 2166.67 → 2167
        XCTAssertEqual(SubscriptionSummaryService.monthlyEquivalentMinor(
            of: item("b", minor: 1_000, freq: .biweekly, due: date(2026, 7, 1))), 2_167)
        // monthly 1.000 → 1000
        XCTAssertEqual(SubscriptionSummaryService.monthlyEquivalentMinor(
            of: item("m", minor: 1_000, freq: .monthly, due: date(2026, 7, 1))), 1_000)
        // quarterly 3.000 → 3000/3 → 1000
        XCTAssertEqual(SubscriptionSummaryService.monthlyEquivalentMinor(
            of: item("q", minor: 3_000, freq: .quarterly, due: date(2026, 7, 1))), 1_000)
        // yearly 12.000 → 12000/12 → 1000
        XCTAssertEqual(SubscriptionSummaryService.monthlyEquivalentMinor(
            of: item("y", minor: 12_000, freq: .yearly, due: date(2026, 7, 1))), 1_000)
    }

    func testMonthlyAverageSumsCountedItems() {
        let now = date(2026, 7, 15)
        let items = [
            item("A", minor: 5_000, freq: .monthly, due: date(2026, 7, 20)),   // 5000/mo
            item("B", minor: 12_000, freq: .yearly, due: date(2027, 1, 1)),    // 1000/mo
        ]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.monthlyAverageMinor, 6_000)
        XCTAssertEqual(s.activeCount, 2)
        XCTAssertEqual(s.currency, .omr)
    }

    func testTotalThisYearIsTwelveTimesMonthly() {
        let now = date(2026, 7, 15)
        let items = [item("A", minor: 5_000, freq: .monthly, due: date(2026, 7, 20))]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.totalThisYearMinor, s.monthlyAverageMinor * 12)
        XCTAssertEqual(s.totalThisYearMinor, 60_000)
    }

    // MARK: - Inactive excluded

    func testInactiveExcludedFromEveryFigure() {
        let now = date(2026, 7, 15)
        let items = [
            item("Active", minor: 5_000, freq: .monthly, due: date(2026, 7, 20)),
            item("Paused", minor: 9_000, freq: .monthly, due: date(2026, 7, 22), active: false),
        ]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.activeCount, 1)
        XCTAssertEqual(s.monthlyAverageMinor, 5_000)     // paused 9000 not counted
        XCTAssertEqual(s.dueThisMonthMinor, 5_000)       // paused not "due"
    }

    // MARK: - Credit (income) excluded

    func testCreditItemsExcluded() {
        let now = date(2026, 7, 15)
        let items = [
            item("Netflix", minor: 4_990, freq: .monthly, due: date(2026, 7, 20)),
            item("Salary", minor: 500_000, freq: .monthly, direction: .credit, due: date(2026, 7, 25)),
        ]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.activeCount, 1)
        XCTAssertEqual(s.monthlyAverageMinor, 4_990)     // salary (credit) never counted
        XCTAssertEqual(s.dueThisMonthMinor, 4_990)
    }

    // MARK: - Due-this-month window

    func testDueThisMonthWindow() {
        let now = date(2026, 7, 15)
        let items = [
            item("InJuly",   minor: 4_990, freq: .monthly, due: date(2026, 7, 20)),  // in month
            item("EarlyJul", minor: 1_000, freq: .monthly, due: date(2026, 7, 1)),   // in month (boundary start)
            // NextMon was created ON its Aug 2 due date (createdAt defaults to `due`), so it did not exist
            // in July — walking back from Aug 2 hits `createdAt` immediately and finds no July occurrence.
            item("NextMon",  minor: 9_000, freq: .monthly, due: date(2026, 8, 2)),   // next month, no prior occurrence
            // LastMon's stored `nextDueDate` (Jun 30) has fallen behind "now" (Jul 15) — a real monthly
            // subscription created back in June recurs every month, so it DOES have a July occurrence
            // (Jun 30 + 1 month = Jul 30), and C-01 requires that occurrence to count even though the
            // single stored field is no longer "in" July.
            item("LastMon",  minor: 7_000, freq: .monthly, due: date(2026, 6, 30), active: true),
        ]
        let s = svc.summarize(items, now: now, calendar: cal)
        // InJuly + EarlyJul + LastMon's recovered July 30 occurrence; NextMon has no occurrence yet.
        XCTAssertEqual(s.dueThisMonthMinor, 4_990 + 1_000 + 7_000)
        XCTAssertEqual(s.activeCount, 4)                 // all four still counted toward the monthly avg
    }

    // MARK: - C-01: occurrence iteration (weekly/biweekly recur multiple times per month)

    func testDueThisMonthCountsEveryWeeklyOccurrenceInTheMonth() {
        let now = date(2026, 7, 15)
        // July 2026 has 31 days: a weekly item next due Jul 3 also recurs Jul 10, 17, 24, 31 — five
        // occurrences this month, not the single stored `nextDueDate`.
        let items = [item("Weekly10", minor: 10_000, freq: .weekly, due: date(2026, 7, 3))]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.dueThisMonthMinor, 10_000 * 5)
    }

    func testDueThisMonthCountsEveryBiweeklyOccurrenceInTheMonth() {
        let now = date(2026, 7, 15)
        // Biweekly from Jul 3: Jul 3, Jul 17, Jul 31 — three occurrences in July.
        let items = [item("Biweekly", minor: 2_000, freq: .biweekly, due: date(2026, 7, 3))]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.dueThisMonthMinor, 2_000 * 3)
    }

    func testDueThisMonthDoesNotInventOccurrencesBeforeCreation() {
        let now = date(2026, 7, 15)
        // Created and first due in August — must not backdate a phantom July occurrence.
        let items = [item("NewNextMonth", minor: 5_000, freq: .monthly, due: date(2026, 8, 2))]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.dueThisMonthMinor, 0)
    }

    // MARK: - Mixed-currency handling

    func testMixedCurrencyKeepsDominantAndSkipsOthers() {
        let now = date(2026, 7, 15)
        let items = [
            item("OMR-1", minor: 5_000, currency: .omr, freq: .monthly, due: date(2026, 7, 10)),
            item("OMR-2", minor: 3_000, currency: .omr, freq: .monthly, due: date(2026, 7, 12)),
            item("USD-1", minor: 999,   currency: .usd, freq: .monthly, due: date(2026, 7, 14)),
        ]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.currency, .omr)                 // 2 OMR items > 1 USD item
        XCTAssertEqual(s.activeCount, 2)                 // only OMR items counted
        XCTAssertEqual(s.monthlyAverageMinor, 8_000)     // 5000 + 3000, USD not blended
        XCTAssertEqual(s.skippedCurrencies, [.usd])
        XCTAssertTrue(s.hasSkippedCurrencies)
    }

    func testMixedCurrencyTiePrefersOMR() {
        let now = date(2026, 7, 15)
        let items = [
            item("USD-1", minor: 999,   currency: .usd, freq: .monthly, due: date(2026, 7, 14)),
            item("OMR-1", minor: 5_000, currency: .omr, freq: .monthly, due: date(2026, 7, 10)),
        ]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertEqual(s.currency, .omr)                 // tie → OMR preferred
        XCTAssertEqual(s.skippedCurrencies, [.usd])
    }

    // MARK: - Empty

    func testEmptyWhenNoActiveDebits() {
        let now = date(2026, 7, 15)
        let items = [
            item("Paused", minor: 5_000, freq: .monthly, due: date(2026, 7, 20), active: false),
            item("Income", minor: 500_000, freq: .monthly, direction: .credit, due: date(2026, 7, 25)),
        ]
        let s = svc.summarize(items, now: now, calendar: cal)
        XCTAssertTrue(s.isEmpty)
        XCTAssertEqual(s.activeCount, 0)
        XCTAssertEqual(s.monthlyAverageMinor, 0)
        XCTAssertEqual(s.dueThisMonthMinor, 0)
        XCTAssertEqual(s.totalThisYearMinor, 0)
        XCTAssertFalse(s.hasSkippedCurrencies)
    }
}
