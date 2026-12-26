// v0.5.4-alpha — Recurring bills/subscriptions basics.
// Done-when: a recurring item is recorded and surfaces upcoming due amounts.
// The view body can't be unit-tested headlessly, so these exercise the pure `RecurringItem` model
// and `RecurringCalculator` the view renders from.
import XCTest
@testable import Ghawazi

final class RecurringTests: XCTestCase {

    // MARK: - Deterministic calendar/date helpers

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        cal.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func item(
        _ name: String = "Netflix",
        minor: Int64 = 4_990,
        currency: Currency = .omr,
        freq: RecurrenceFrequency = .monthly,
        direction: TransactionDirection = .debit,
        due: Date,
        active: Bool = true
    ) -> RecurringItem {
        RecurringItem(
            name: name,
            amount: Money(amountMinor: minor, currency: currency),
            frequency: freq,
            direction: direction,
            nextDueDate: due,
            isActive: active
        )
    }

    // MARK: - Frequency arithmetic

    func testFrequencyAdvancesByCorrectPeriod() {
        let start = date(2026, 1, 31)
        XCTAssertEqual(RecurrenceFrequency.weekly.nextDate(after: start, calendar: cal), date(2026, 2, 7))
        XCTAssertEqual(RecurrenceFrequency.biweekly.nextDate(after: start, calendar: cal), date(2026, 2, 14))
        XCTAssertEqual(RecurrenceFrequency.monthly.nextDate(after: date(2026, 1, 15), calendar: cal), date(2026, 2, 15))
        XCTAssertEqual(RecurrenceFrequency.quarterly.nextDate(after: date(2026, 1, 15), calendar: cal), date(2026, 4, 15))
        XCTAssertEqual(RecurrenceFrequency.yearly.nextDate(after: date(2026, 1, 15), calendar: cal), date(2027, 1, 15))
    }

    // MARK: - Model schedule

    func testDaysUntilDue() {
        let it = item(due: date(2026, 6, 25))
        XCTAssertEqual(it.daysUntilDue(from: date(2026, 6, 19), calendar: cal), 6)
        XCTAssertEqual(it.daysUntilDue(from: date(2026, 6, 25), calendar: cal), 0)
        XCTAssertEqual(it.daysUntilDue(from: date(2026, 6, 30), calendar: cal), -5, "overdue is negative")
    }

    func testIsDueRespectsActiveAndDate() {
        let active = item(due: date(2026, 6, 19))
        XCTAssertTrue(active.isDue(by: date(2026, 6, 19)))
        XCTAssertFalse(active.isDue(by: date(2026, 6, 18)))

        let paused = item(due: date(2026, 6, 19), active: false)
        XCTAssertFalse(paused.isDue(by: date(2026, 6, 20)), "a paused item is never due")
    }

    func testAdvanceToNextOccurrenceRollsScheduleForward() {
        let it = item(freq: .monthly, due: date(2026, 6, 1))
        let next = it.advancedToNextOccurrence(calendar: cal)
        XCTAssertEqual(next.nextDueDate, date(2026, 7, 1))
        XCTAssertEqual(next.id, it.id, "same item, just rescheduled")
        XCTAssertEqual(it.nextDueDate, date(2026, 6, 1), "original is unchanged (value type)")
    }

    // MARK: - The done-when: a recorded item surfaces in upcoming + due total

    func testRecordedItemSurfacesInUpcomingDueAmounts() {
        let now = date(2026, 6, 19)
        let netflix = item("Netflix", minor: 4_990, due: date(2026, 6, 24))   // 5 days out

        let upcoming = RecurringCalculator.upcoming([netflix], within: 30, from: now, calendar: cal)
        XCTAssertEqual(upcoming.map(\.name), ["Netflix"], "the recorded item is surfaced as upcoming")

        let totals = RecurringCalculator.dueTotals(upcoming)
        XCTAssertEqual(totals.first, Money(amountMinor: 4_990, currency: .omr), "its amount is in the due total")
    }

    // MARK: - Upcoming window

    func testUpcomingExcludesBeyondWindowAndInactiveButIncludesOverdue() {
        let now = date(2026, 6, 19)
        let items = [
            item("Soon", due: date(2026, 6, 24)),                       // within 30 days
            item("Overdue", due: date(2026, 6, 10)),                    // overdue → still surfaced
            item("FarOff", freq: .yearly, due: date(2026, 12, 1)),      // beyond 30 days
            item("Paused", due: date(2026, 6, 21), active: false),      // inactive
        ]
        let upcoming = RecurringCalculator.upcoming(items, within: 30, from: now, calendar: cal)
        XCTAssertEqual(Set(upcoming.map(\.name)), ["Soon", "Overdue"])
    }

    func testUpcomingSortedByDueDateThenName() {
        let now = date(2026, 6, 1)
        let items = [
            item("Zebra", due: date(2026, 6, 10)),
            item("Apple", due: date(2026, 6, 10)),
            item("Early", due: date(2026, 6, 3)),
        ]
        let upcoming = RecurringCalculator.upcoming(items, within: 30, from: now, calendar: cal)
        XCTAssertEqual(upcoming.map(\.name), ["Early", "Apple", "Zebra"])
    }

    // MARK: - Due totals

    func testDueTotalsCountDebitsOnlyAndExcludeIncome() {
        let items = [
            item("Bill", minor: 22_000, direction: .debit, due: date(2026, 6, 20)),
            item("Sub", minor: 4_990, direction: .debit, due: date(2026, 6, 22)),
            item("Salary", minor: 450_000, direction: .credit, due: date(2026, 6, 25)),
        ]
        let totals = RecurringCalculator.dueTotals(items)
        XCTAssertEqual(totals.count, 1)
        XCTAssertEqual(totals.first?.amountMinor, 26_990, "income is not something due")
    }

    func testDueTotalsKeepCurrenciesSeparate() {
        let items = [
            item("OMR bill", minor: 22_000, currency: .omr, due: date(2026, 6, 20)),
            item("USD sub", minor: 999, currency: .usd, due: date(2026, 6, 21)),
        ]
        let totals = RecurringCalculator.dueTotals(items)
        XCTAssertEqual(totals.map(\.currency.code), ["OMR", "USD"], "no FX blend")
    }

    func testActiveFiltersOutPaused() {
        let items = [item("On", due: date(2026, 6, 20)), item("Off", due: date(2026, 6, 20), active: false)]
        XCTAssertEqual(RecurringCalculator.active(items).map(\.name), ["On"])
    }

    // MARK: - Sample data

    func testSampleRecurringDueTotalWithinWindow() {
        let upcoming = RecurringCalculator.upcoming(SampleData.recurringItems, within: 30)
        let totals = RecurringCalculator.dueTotals(upcoming)
        XCTAssertEqual(totals.first?.amountMinor, 26_990, "Netflix + Electricity; salary excluded, gym beyond window")
    }
}
