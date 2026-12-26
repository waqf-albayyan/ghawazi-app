// FB2-41 pay-cycle bucketing + FB2-43 weekend-vs-weekday split (pure ReportingService logic).
import XCTest
@testable import Ghawazi

final class ReportingPhase8BTests: XCTestCase {

    private let svc = ReportingService()
    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }
    private func tx(_ minor: Int64, _ date: Date) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr), direction: .debit, date: date)
    }

    // MARK: - FB2-43 weekend split

    func testWeekendDaysAreFridaySaturdayInReportCalendar() {
        XCTAssertEqual(cal.component(.weekday, from: date(2026, 6, 19)), 6)   // Friday
        XCTAssertEqual(cal.component(.weekday, from: date(2026, 6, 20)), 7)   // Saturday
        XCTAssertEqual(cal.component(.weekday, from: date(2026, 6, 21)), 1)   // Sunday
    }

    func testWeekendWeekdaySplitClassifiesAndAverages() {
        let txns = [
            tx(10_000, date(2026, 6, 19)),   // Friday  (weekend)
            tx(20_000, date(2026, 6, 20)),   // Saturday (weekend)
            tx(4_000,  date(2026, 6, 21)),   // Sunday  (weekday)
            tx(6_000,  date(2026, 6, 22)),   // Monday  (weekday)
        ]
        let split = svc.weekendWeekdaySplit(currency: .omr, transactions: txns, weekendDays: [6, 7])
        XCTAssertEqual(split.weekendTotal.amountMinor, 30_000)
        XCTAssertEqual(split.weekendCount, 2)
        XCTAssertEqual(split.weekendActiveDays, 2)
        XCTAssertEqual(split.weekendDailyAverage.amountMinor, 15_000)
        XCTAssertEqual(split.weekdayTotal.amountMinor, 10_000)
        XCTAssertEqual(split.weekdayCount, 2)
        XCTAssertEqual(split.weekdayDailyAverage.amountMinor, 5_000)
    }

    func testWeekendDaysAreConfigurable() {
        let txns = [tx(10_000, date(2026, 6, 21))]   // Sunday
        // With a Sun+Sat weekend, Sunday is now weekend.
        let split = svc.weekendWeekdaySplit(currency: .omr, transactions: txns, weekendDays: [1, 7])
        XCTAssertEqual(split.weekendTotal.amountMinor, 10_000)
        XCTAssertEqual(split.weekdayCount, 0)
    }

    // MARK: - FB2-41 pay-cycle

    func testPayCycleStartBeforeAndAfterPayday() {
        // payday 25: a tx on the 10th belongs to the PREVIOUS month's cycle; on the 26th, this month's.
        XCTAssertEqual(svc.payCycleStart(for: date(2026, 6, 10), payday: 25), cal.startOfDay(for: date(2026, 5, 25)))
        XCTAssertEqual(svc.payCycleStart(for: date(2026, 6, 26), payday: 25), cal.startOfDay(for: date(2026, 6, 25)))
        XCTAssertEqual(svc.payCycleStart(for: date(2026, 6, 25), payday: 25), cal.startOfDay(for: date(2026, 6, 25)))
    }

    func testPayCycleReportBucketsBySalaryCycle() {
        let txns = [
            tx(5_000, date(2026, 6, 26)),   // cycle starting Jun 25
            tx(3_000, date(2026, 7, 2)),    // same Jun-25 cycle
            tx(9_000, date(2026, 7, 27)),   // cycle starting Jul 25
        ]
        let report = svc.payCycleReport(payday: 25, currency: .omr, transactions: txns)
        XCTAssertEqual(report.total.amountMinor, 17_000)
        // Two active cycles (Jun-25 = 8.000, Jul-25 = 9.000).
        let active = report.buckets.filter { $0.total.amountMinor > 0 }
        XCTAssertEqual(active.count, 2)
        XCTAssertEqual(active.first?.total.amountMinor, 8_000)
        XCTAssertEqual(report.average.amountMinor, 8_500)
    }
}
