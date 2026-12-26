// Task 84 — pure, idempotent calendar planning (stable external ids, future-only, sorted).
import XCTest
@testable import Ghawazi

final class CalendarSyncPlannerTests: XCTestCase {

    private let planner = CalendarSyncPlanner()
    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 9
        return cal.date(from: c)!
    }
    private func source(_ id: UUID, _ title: String, _ minor: Int64, _ due: Date) -> CalendarSyncSource {
        CalendarSyncSource(id: id, title: title, amount: Money(amountMinor: minor, currency: .omr), dueDate: due)
    }

    func testPlansFutureSourcesOnly() {
        let now = date(2026, 6, 21)
        let past = source(UUID(), "Old", 5_000, date(2026, 6, 1))
        let future = source(UUID(), "Rent", 250_000, date(2026, 7, 1))
        let plans = planner.plan(sources: [past, future], from: now, locale: Locale(identifier: "en"))
        XCTAssertEqual(plans.count, 1)
        XCTAssertTrue(plans[0].title.contains("Rent"))
    }

    func testExternalIdentifierIsStableForSameSourceAndDate() {
        let id = UUID()
        let s = source(id, "Rent", 250_000, date(2026, 7, 1))
        let a = CalendarSyncPlanner.externalIdentifier(for: s)
        let b = CalendarSyncPlanner.externalIdentifier(for: s)
        XCTAssertEqual(a, b)
        XCTAssertTrue(a.hasPrefix(CalendarSyncPlanner.identifierPrefix))
        XCTAssertTrue(a.contains(id.uuidString))
    }

    func testReplanIsIdempotentByIdentifier() {
        let now = date(2026, 6, 21)
        let s = source(UUID(), "Rent", 250_000, date(2026, 7, 1))
        let first = planner.plan(sources: [s], from: now)
        let second = planner.plan(sources: [s], from: now)
        XCTAssertEqual(first.map(\.externalIdentifier), second.map(\.externalIdentifier))
    }

    func testMovedDueDateProducesDifferentIdentifier() {
        let id = UUID()
        let a = CalendarSyncPlanner.externalIdentifier(for: source(id, "Rent", 1, date(2026, 7, 1)))
        let b = CalendarSyncPlanner.externalIdentifier(for: source(id, "Rent", 1, date(2026, 7, 2)))
        XCTAssertNotEqual(a, b)
    }

    func testPlansSortedByDate() {
        let now = date(2026, 6, 21)
        let later = source(UUID(), "Later", 1, date(2026, 8, 1))
        let sooner = source(UUID(), "Sooner", 1, date(2026, 7, 1))
        let plans = planner.plan(sources: [later, sooner], from: now, locale: Locale(identifier: "en"))
        XCTAssertEqual(plans.map(\.date), plans.map(\.date).sorted())
        XCTAssertTrue(plans.first!.title.contains("Sooner"))
    }

    func testEventIsAllDayAtStartOfDueDay() {
        let now = date(2026, 6, 21)
        let due = date(2026, 7, 1)
        let plans = planner.plan(sources: [source(UUID(), "Rent", 1, due)], from: now)
        XCTAssertEqual(plans[0].date, cal.startOfDay(for: due))
    }
}
