// Tasks 22, 23, 24 — installment scheduling, reducing-balance amortization, and statement/due-date math.
import XCTest
@testable import Ghawazi

final class AmortizationCalculatorTests: XCTestCase {

    private let calc = AmortizationCalculator()
    private let omr = Currency.omr
    private func money(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: omr) }

    // MARK: - Task 22 · flat installment

    func testFlatInstallmentSplitsEvenly() {
        // 600.000 over 12 months → 50.000 each, no profit.
        let s = calc.flatInstallment(total: money(600_000), months: 12)
        XCTAssertEqual(s.entries.count, 12)
        XCTAssertTrue(s.entries.allSatisfy { $0.payment.amountMinor == 50_000 })
        XCTAssertEqual(s.totalPaid.amountMinor, 600_000)
        XCTAssertEqual(s.entries.last?.remainingBalance.amountMinor, 0)
    }

    func testFlatInstallmentFoldsRemainderIntoFirstPayment() {
        // 100.000 over 3 months → 33.334 + 33.333 + 33.333 (remainder 1 minor unit on first).
        let s = calc.flatInstallment(total: money(100_000), months: 3)
        XCTAssertEqual(s.entries.count, 3)
        let sum = s.entries.reduce(Int64(0)) { $0 + $1.payment.amountMinor }
        XCTAssertEqual(sum, 100_000)   // exact
        XCTAssertEqual(s.entries[0].payment.amountMinor, 33_334)
        XCTAssertEqual(s.entries[1].payment.amountMinor, 33_333)
    }

    func testFlatInstallmentWithProfitTracksInterestPortion() {
        // total repayable 660.000, profit 60.000, over 12 months.
        let s = calc.flatInstallment(total: money(660_000), months: 12, profit: money(60_000))
        XCTAssertEqual(s.totalInterest.amountMinor, 60_000)
        XCTAssertEqual(s.totalPaid.amountMinor, 660_000)
        // Principal = repayable - profit.
        XCTAssertEqual(s.principal.amountMinor, 600_000)
    }

    // MARK: - Task 23 · reducing-balance amortization

    func testAmortizeFullyRetiresPrincipalAtZero() {
        // 1,200.000 OMR, 12 months, 12% APR.
        let s = calc.amortize(principal: money(1_200_000), months: 12, aprBps: 1200)
        XCTAssertEqual(s.entries.count, 12)
        XCTAssertEqual(s.entries.last?.remainingBalance.amountMinor, 0)
        // Sum of principal portions equals the financed amount exactly.
        let principalSum = s.entries.reduce(Int64(0)) { $0 + $1.principal.amountMinor }
        XCTAssertEqual(principalSum, 1_200_000)
        // Interest is positive and total = sum of interest portions.
        XCTAssertGreaterThan(s.totalInterest.amountMinor, 0)
        let interestSum = s.entries.reduce(Int64(0)) { $0 + $1.interest.amountMinor }
        XCTAssertEqual(interestSum, s.totalInterest.amountMinor)
    }

    func testAmortizeInterestDecreasesOverTime() {
        let s = calc.amortize(principal: money(1_200_000), months: 12, aprBps: 1800)
        // In a reducing-balance schedule, interest portion falls each month.
        XCTAssertGreaterThan(s.entries.first!.interest.amountMinor, s.entries.last!.interest.amountMinor)
    }

    func testAmortizeZeroRateIsFlat() {
        let s = calc.amortize(principal: money(1_200_000), months: 12, aprBps: 0)
        XCTAssertEqual(s.totalInterest.amountMinor, 0)
        let principalSum = s.entries.reduce(Int64(0)) { $0 + $1.principal.amountMinor }
        XCTAssertEqual(principalSum, 1_200_000)
        XCTAssertEqual(s.entries.last?.remainingBalance.amountMinor, 0)
    }

    func testAmortizeTotalPaidEqualsPrincipalPlusInterest() {
        let s = calc.amortize(principal: money(500_000), months: 24, aprBps: 900)
        XCTAssertEqual(s.totalPaid.amountMinor, s.principal.amountMinor + s.totalInterest.amountMinor)
    }

    func testAmortizeAssignsDueDatesWhenStartGiven() {
        let start = ReportingService.reportCalendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let s = calc.amortize(principal: money(120_000), months: 3, aprBps: 0, startDate: start)
        XCTAssertNotNil(s.entries.first?.dueDate)
        let firstDue = ReportingService.reportCalendar.dateComponents([.year, .month], from: s.entries.first!.dueDate!)
        XCTAssertEqual(firstDue.month, 2)   // one month after start
    }

    func testEmptyScheduleForZeroMonths() {
        XCTAssertTrue(calc.amortize(principal: money(100_000), months: 0, aprBps: 1200).isEmpty)
        XCTAssertTrue(calc.flatInstallment(total: money(100_000), months: 0).isEmpty)
    }

    // MARK: - Task 24 · statement / due-date tracker

    func testNextDueDateThisMonthWhenDueDayAhead() {
        let tracker = StatementTracker()
        let cal = ReportingService.reportCalendar
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 10))!
        let cycle = StatementCycle(statementDay: 1, dueDay: 25, currency: omr,
                                   statementBalance: money(420_000), minimumDue: money(21_000))
        let status = tracker.status(for: cycle, now: now)
        let due = cal.dateComponents([.year, .month, .day], from: status.nextDueDate)
        XCTAssertEqual(due.month, 6)
        XCTAssertEqual(due.day, 25)
        XCTAssertEqual(status.daysUntilDue, 15)
        XCTAssertEqual(status.urgency, .ok)
    }

    func testNextDueDateRollsToNextMonthWhenDueDayPassed() {
        let tracker = StatementTracker()
        let cal = ReportingService.reportCalendar
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 26))!
        let cycle = StatementCycle(statementDay: 1, dueDay: 25, currency: omr,
                                   statementBalance: money(420_000), minimumDue: money(21_000))
        let status = tracker.status(for: cycle, now: now)
        let due = cal.dateComponents([.year, .month, .day], from: status.nextDueDate)
        XCTAssertEqual(due.month, 7)
        XCTAssertEqual(due.day, 25)
    }

    func testUrgencyDueWithinThreeDays() {
        let tracker = StatementTracker()
        let cal = ReportingService.reportCalendar
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 23))!
        let cycle = StatementCycle(statementDay: 1, dueDay: 25, currency: omr,
                                   statementBalance: money(420_000), minimumDue: money(21_000))
        let status = tracker.status(for: cycle, now: now)
        XCTAssertEqual(status.daysUntilDue, 2)
        XCTAssertEqual(status.urgency, .due)
    }

    func testStatementDayClampedToValidRange() {
        let cycle = StatementCycle(statementDay: 40, dueDay: 0, currency: omr,
                                   statementBalance: money(0), minimumDue: money(0))
        // CALC-07: clamp widened to 1...31 (real month length resolved at occurrence time), was 1...28.
        XCTAssertEqual(cycle.statementDay, 31)
        XCTAssertEqual(cycle.dueDay, 1)
    }

    func testPastDueFlaggedWhenDueDayPassedWithUnpaidBalance() {
        let tracker = StatementTracker()
        let cal = ReportingService.reportCalendar
        // Statement closes on the 1st, due on the 25th. Today is the 27th with a balance still owed →
        // the 25th deadline was missed: overdue, with negative days since the deadline.
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 27))!
        let cycle = StatementCycle(statementDay: 1, dueDay: 25, currency: omr,
                                   statementBalance: money(420_000), minimumDue: money(21_000))
        let status = tracker.status(for: cycle, now: now)
        XCTAssertTrue(status.isPastDue)
        XCTAssertEqual(status.urgency, .overdue)
        XCTAssertLessThan(status.daysUntilDue, 0, "Overdue cycles report negative days.")
    }

    func testNotPastDueWhenBalanceCleared() {
        let tracker = StatementTracker()
        let cal = ReportingService.reportCalendar
        // Same date past the due day, but the balance is zero → nothing overdue.
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 27))!
        let cycle = StatementCycle(statementDay: 1, dueDay: 25, currency: omr,
                                   statementBalance: money(0), minimumDue: money(0))
        let status = tracker.status(for: cycle, now: now)
        XCTAssertFalse(status.isPastDue)
        XCTAssertNotEqual(status.urgency, .overdue)
    }
}
