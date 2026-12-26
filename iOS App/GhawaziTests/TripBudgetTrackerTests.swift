// Task 83 — pure trip-budget math (single currency, integer minor units, report calendar).
import XCTest
@testable import Ghawazi

final class TripBudgetTrackerTests: XCTestCase {

    private let tracker = TripBudgetTracker()
    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }
    private func debit(_ minor: Int64, _ date: Date, currency: Currency = .omr) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: currency), direction: .debit, date: date)
    }
    private func trip(_ budgetMinor: Int64) -> TripBudget {
        TripBudget(name: "Dubai", budget: Money(amountMinor: budgetMinor, currency: .omr),
                   startDate: date(2026, 6, 1), endDate: date(2026, 6, 7))
    }

    func testSpendInsideWindowCountsAndRemaining() {
        let txns = [debit(30_000, date(2026, 6, 2)), debit(20_000, date(2026, 6, 5))]
        let p = tracker.progress(for: trip(100_000), transactions: txns)
        XCTAssertEqual(p.spent.amountMinor, 50_000)
        XCTAssertEqual(p.remaining.amountMinor, 50_000)
        XCTAssertEqual(p.transactionCount, 2)
        XCTAssertEqual(p.fraction, 0.5, accuracy: 0.0001)
        XCTAssertFalse(p.isOverBudget)
    }

    func testTransactionsOutsideWindowExcluded() {
        let txns = [debit(30_000, date(2026, 5, 31)), debit(40_000, date(2026, 6, 8))]
        let p = tracker.progress(for: trip(100_000), transactions: txns)
        XCTAssertEqual(p.spent.amountMinor, 0)
        XCTAssertEqual(p.transactionCount, 0)
    }

    func testLastDayIsInclusive() {
        let p = tracker.progress(for: trip(100_000), transactions: [debit(10_000, date(2026, 6, 7))])
        XCTAssertEqual(p.spent.amountMinor, 10_000)
    }

    func testCreditsAndOtherCurrenciesIgnored() {
        let credit = Transaction(accountId: UUID(), amount: Money(amountMinor: 99_000, currency: .omr), direction: .credit, date: date(2026, 6, 3))
        let usd = debit(50_000, date(2026, 6, 3), currency: .usd)
        let p = tracker.progress(for: trip(100_000), transactions: [credit, usd])
        XCTAssertEqual(p.spent.amountMinor, 0)
    }

    func testOverBudgetFlagsAndClampsFraction() {
        let p = tracker.progress(for: trip(100_000), transactions: [debit(150_000, date(2026, 6, 3))])
        XCTAssertTrue(p.isOverBudget)
        XCTAssertEqual(p.remaining.amountMinor, -50_000)
        XCTAssertEqual(p.fraction, 1.0, accuracy: 0.0001)
    }

    func testZeroBudgetWithSpendIsOver() {
        let t = TripBudget(name: "X", budget: Money(amountMinor: 0, currency: .omr),
                           startDate: date(2026, 6, 1), endDate: date(2026, 6, 7))
        let p = tracker.progress(for: t, transactions: [debit(1_000, date(2026, 6, 2))])
        XCTAssertTrue(p.isOverBudget)
        XCTAssertEqual(p.fraction, 1.0, accuracy: 0.0001)
    }
}
