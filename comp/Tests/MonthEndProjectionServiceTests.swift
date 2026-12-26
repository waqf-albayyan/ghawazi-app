// [comp pilot] merge target: iOS App/GhawaziTests/MonthEndProjectionServiceTests.swift — implemented
//
// Feature #5 — deterministic end-of-month spend projection + weekly/monthly/yearly rows.
import XCTest
@testable import Ghawazi

final class MonthEndProjectionServiceTests: XCTestCase {

    private let svc = MonthEndProjectionService()
    private let cal = ReportingService.reportCalendar

    // MARK: - Fixtures (mirror CashFlowServiceTests conventions)

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = h
        return cal.date(from: c)!
    }
    private func debit(
        _ minor: Int64, _ date: Date, currency: Currency = .omr,
        status: TransactionStatus = .posted, excluded: Bool = false,
        category: UUID? = nil, merchant: String? = nil
    ) -> Transaction {
        Transaction(
            accountId: UUID(), amount: Money(amountMinor: minor, currency: currency),
            direction: .debit, date: date, merchantName: merchant, categoryId: category,
            status: status, excludedFromReports: excluded
        )
    }
    private func credit(_ minor: Int64, _ date: Date, currency: Currency = .omr) -> Transaction {
        Transaction(
            accountId: UUID(), amount: Money(amountMinor: minor, currency: currency),
            direction: .credit, date: date
        )
    }

    // MARK: - Guards: no spend → zeroed / nil

    /// Truly empty ledger → nil (no dominant spending currency, nothing to project).
    func testEmptyLedgerReturnsNil() {
        XCTAssertNil(svc.project(transactions: [], now: date(2026, 6, 10)))
    }

    /// A credit-only ledger has no *spending* currency → nil.
    func testCreditOnlyReturnsNil() {
        XCTAssertNil(svc.project(transactions: [credit(100_000, date(2026, 6, 3))], now: date(2026, 6, 10)))
    }

    /// A debit exists (so a currency exists) but only in a PRIOR month → guarded zero result, no crash.
    func testNoSpendThisMonthIsZeroAndGuarded() {
        let p = svc.project(transactions: [debit(50_000, date(2026, 5, 20))], now: date(2026, 6, 10))!
        XCTAssertEqual(p.currency, .omr)
        XCTAssertEqual(p.monthToDateSpend.amountMinor, 0)
        XCTAssertEqual(p.dailyAverage.amountMinor, 0)              // MTD 0 / 10 days = 0 (no divide-by-zero)
        XCTAssertEqual(p.projectedMonthTotal.amountMinor, 0)
        XCTAssertEqual(p.projectedRemaining.amountMinor, 0)
        XCTAssertFalse(p.hasSpend)
        XCTAssertTrue(p.rows.allSatisfy { $0.amount.amountMinor == 0 })
    }

    // MARK: - Mid-month run-rate

    /// 10 days into a 30-day month (June), MTD = 90.000 → daily 9.000 → projected 270.000.
    func testMidMonthRunRateProjectsCorrectly() {
        let txns = [
            debit(60_000, date(2026, 6, 3)),
            debit(30_000, date(2026, 6, 8)),
        ]
        let p = svc.project(transactions: txns, now: date(2026, 6, 10))!
        XCTAssertEqual(p.daysElapsed, 10)
        XCTAssertEqual(p.daysInMonth, 30)
        XCTAssertEqual(p.daysLeft, 20)
        XCTAssertEqual(p.monthToDateSpend.amountMinor, 90_000)
        XCTAssertEqual(p.dailyAverage.amountMinor, 9_000)          // 90_000 / 10
        XCTAssertEqual(p.projectedMonthTotal.amountMinor, 270_000) // 9_000 * 30
        XCTAssertEqual(p.projectedRemaining.amountMinor, 180_000)  // 270_000 − 90_000
        XCTAssertTrue(p.hasSpend)
        XCTAssertFalse(p.isComplete)
    }

    /// Future-dated rows later this month are not "spent so far"; a declined attempt, an excluded row, a
    /// transfer-category debit, and a foreign-currency debit are all excluded from the run-rate.
    func testMonthToDateExcludesFutureDeclinedExcludedTransferAndForeign() {
        let transferCat = UUID()
        let txns = [
            debit(40_000, date(2026, 6, 5)),                         // counts
            debit(99_000, date(2026, 6, 20)),                        // future (after now) — excluded
            debit(99_000, date(2026, 6, 4), status: .declined),      // declined — excluded
            debit(99_000, date(2026, 6, 4), excluded: true),         // excludedFromReports — excluded
            debit(99_000, date(2026, 6, 4), category: transferCat),  // transfer category — excluded
            debit(99_000, date(2026, 6, 4), currency: .usd),         // foreign currency — excluded
        ]
        let p = svc.project(transactions: txns, now: date(2026, 6, 10), transferCategoryIds: [transferCat])!
        XCTAssertEqual(p.currency, .omr)                             // OMR is the dominant spending currency
        XCTAssertEqual(p.monthToDateSpend.amountMinor, 40_000)       // only the single valid June-≤10 debit
        XCTAssertEqual(p.dailyAverage.amountMinor, 4_000)           // 40_000 / 10
    }

    // MARK: - Day-1 edge

    /// On the first day of the month, daysElapsed clamps to 1 (never 0): the whole MTD is the day's rate.
    func testDayOneEdgeGuardsDivision() {
        let p = svc.project(transactions: [debit(5_000, date(2026, 6, 1))], now: date(2026, 6, 1))!
        XCTAssertEqual(p.daysElapsed, 1)
        XCTAssertEqual(p.daysLeft, 29)
        XCTAssertEqual(p.dailyAverage.amountMinor, 5_000)           // 5_000 / 1
        XCTAssertEqual(p.projectedMonthTotal.amountMinor, 150_000)  // 5_000 * 30
    }

    /// Late-month integer rounding must never project BELOW what's already spent (the `max` floor).
    func testMonthEndProjectionNeverBelowActual() {
        // Day 30 of June, MTD = 100 baisa: dailyAverage = 100/30 = 3 (floor); 3*30 = 90 < 100 → clamp to 100.
        let p = svc.project(transactions: [debit(100, date(2026, 6, 2))], now: date(2026, 6, 30))!
        XCTAssertEqual(p.daysElapsed, 30)
        XCTAssertEqual(p.daysLeft, 0)
        XCTAssertTrue(p.isComplete)
        XCTAssertEqual(p.dailyAverage.amountMinor, 3)
        XCTAssertEqual(p.projectedMonthTotal.amountMinor, 100)      // floored at actual, not 90
        XCTAssertEqual(p.projectedRemaining.amountMinor, 0)
    }

    // MARK: - C-03: mtdMinor saturates instead of trapping on Int64 overflow

    /// Two debits whose sum overflows Int64 must clamp to `Int64.max` (matching the sibling services'
    /// saturating-add discipline, RPT-41) instead of trapping the plain `+=` this used to be.
    func testMonthToDateSaturatesOnOverflowInsteadOfTrapping() {
        let txns = [
            debit(Int64.max - 100, date(2026, 6, 3)),
            debit(200, date(2026, 6, 4)),
        ]
        let p = svc.project(transactions: txns, now: date(2026, 6, 10))!
        XCTAssertEqual(p.monthToDateSpend.amountMinor, Int64.max)
    }

    // MARK: - Projection rows scale

    /// The rows carry the canonical periods (7 / 30 / 365) in order.
    func testProjectionRowsHaveCanonicalPeriods() {
        let rows = svc.projections(dailyAverage: Money(amountMinor: 1_000, currency: .omr))
        XCTAssertEqual(rows.map { $0.id }, ["week", "month", "year"])
        XCTAssertEqual(rows.map { $0.days }, [7, 30, 365])
        XCTAssertTrue(rows.allSatisfy { $0.amount.currency == .omr })
        XCTAssertTrue(rows.allSatisfy { !$0.label.isEmpty })
    }

    /// weekly = daily×7, monthly = daily×30, yearly = daily×365; monthly ≈ weekly×~4, yearly ≈ monthly×~12.
    func testProjectionRowsScaleFromDailyAverage() {
        let daily: Int64 = 9_000
        let rows = svc.projections(dailyAverage: Money(amountMinor: daily, currency: .omr))
        let weekly = rows[0].amount.amountMinor
        let monthly = rows[1].amount.amountMinor
        let yearly = rows[2].amount.amountMinor

        XCTAssertEqual(weekly, daily * 7)      // 63_000
        XCTAssertEqual(monthly, daily * 30)    // 270_000
        XCTAssertEqual(yearly, daily * 365)    // 3_285_000

        // monthly is ~4× weekly (30/7 ≈ 4.29).
        XCTAssertGreaterThan(monthly, weekly * 4)
        XCTAssertLessThan(monthly, weekly * 5)
        // yearly is ~12× monthly (365/30 ≈ 12.17).
        XCTAssertGreaterThan(yearly, monthly * 12)
        XCTAssertLessThan(yearly, monthly * 13)
        // Exactly proportional (both derive from the same per-day rate): weekly×30 == monthly×7.
        XCTAssertEqual(weekly * 30, monthly * 7)
    }

    /// The rows on a full `project(...)` result match the standalone `projections(dailyAverage:)`.
    func testResultRowsMatchStandaloneProjections() {
        let p = svc.project(transactions: [debit(90_000, date(2026, 6, 3))], now: date(2026, 6, 10))!
        XCTAssertEqual(p.rows, svc.projections(dailyAverage: p.dailyAverage))
    }
}
