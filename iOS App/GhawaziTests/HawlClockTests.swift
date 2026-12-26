// Category 1 — hawl (lunar-year) clock: due dates, countdown, reminders, and cycle roll-forward.
import XCTest
@testable import Ghawazi

final class HawlClockTests: XCTestCase {

    private let clock = HawlClock()
    private let cal = HawlClock.hijriCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        // Build a Gregorian date in Asia/Muscat so inputs read naturally.
        var g = Calendar(identifier: .gregorian)
        g.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .gmt
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return g.date(from: c)!
    }

    func testDueDateIsOneHijriYearLater() {
        let start = date(2026, 1, 1)
        let due = clock.dueDate(start: start)
        // One Hijri year ≈ 354 days — definitely less than a full Gregorian year (365/366).
        let gap = due.timeIntervalSince(start) / 86_400
        XCTAssertGreaterThan(gap, 350)
        XCTAssertLessThan(gap, 357)
        // Same Hijri month/day, year +1.
        let s = cal.dateComponents([.year, .month, .day], from: start)
        let d = cal.dateComponents([.year, .month, .day], from: due)
        XCTAssertEqual(d.year, (s.year ?? 0) + 1)
        XCTAssertEqual(d.month, s.month)
        XCTAssertEqual(d.day, s.day)
    }

    func testIsCompleteOnlyAfterFullYear() {
        let start = date(2026, 1, 1)
        XCTAssertFalse(clock.isComplete(start: start, now: date(2026, 6, 1)))
        XCTAssertTrue(clock.isComplete(start: start, now: date(2027, 6, 1)))
    }

    func testDaysUntilDueNeverNegative() {
        let start = date(2026, 1, 1)
        // Long past due → clamps to 0, not a negative countdown.
        XCTAssertEqual(clock.daysUntilDue(start: start, now: date(2030, 1, 1)), 0)
        XCTAssertGreaterThan(clock.daysUntilDue(start: start, now: date(2026, 2, 1)), 0)
    }

    func testReminderDatesAreFutureAndIncludeDue() {
        let start = date(2026, 1, 1)
        let now = date(2026, 1, 2)
        let reminders = clock.reminderDates(start: start, now: now, leadDays: [30, 7])
        XCTAssertFalse(reminders.isEmpty)
        XCTAssertTrue(reminders.allSatisfy { $0 > now })
        // Sorted ascending, last is the due date.
        XCTAssertEqual(reminders, reminders.sorted())
        XCTAssertEqual(reminders.last, clock.dueDate(start: start))
    }

    func testReminderDatesDropPastOffsets() {
        let start = date(2026, 1, 1)
        // 5 days before due — the 30-day and 7-day lead are already in the past, only due remains.
        let due = clock.dueDate(start: start)
        let now = cal.date(byAdding: .day, value: -5, to: due)!
        let reminders = clock.reminderDates(start: start, now: now, leadDays: [30, 7])
        XCTAssertEqual(reminders, [due])
    }

    func testNextCycleStartRollsForwardPastMissedYears() {
        let start = date(2024, 1, 1)
        // Three+ Hijri years later: the next cycle's start should be in the past but its due in the future.
        let now = date(2027, 1, 1)
        let next = clock.nextCycleStart(start: start, now: now)
        XCTAssertGreaterThan(next, start)
        XCTAssertGreaterThan(clock.dueDate(start: next), now)
        XCTAssertLessThanOrEqual(next, now)
    }
}
