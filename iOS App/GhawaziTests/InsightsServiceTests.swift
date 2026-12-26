// Phase 8 insights & wrapped pure-analytics tests: monthly story (62), year-in-review (63), category
// trends (64), growing/shrinking movers (65), rest-of-month forecast (66), savings rate (67),
// personal-baseline comparison (68). All integer-minor-units, pinned to the report calendar (ACC-22).
import XCTest
@testable import Ghawazi

final class InsightsServiceTests: XCTestCase {

    private let svc = InsightsService()
    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }
    private func debit(_ minor: Int64, _ date: Date, category: UUID? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .debit, date: date, categoryId: category)
    }
    private func credit(_ minor: Int64, _ date: Date) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .credit, date: date)
    }

    // MARK: - Item 62: monthly money story

    func testMonthlyStoryTotalsAndActiveDays() {
        let food = UUID()
        let txns = [
            debit(10_000, date(2026, 6, 3), category: food),
            debit(5_000,  date(2026, 6, 3), category: food),   // same day → 1 active day so far
            debit(20_000, date(2026, 6, 10)),
            credit(300_000, date(2026, 6, 1)),                 // income
            debit(99_000, date(2026, 5, 30)),                  // previous month → excluded
        ]
        let story = svc.monthlyStory(currency: .omr, transactions: txns, reference: date(2026, 6, 15))
        XCTAssertEqual(story.totalSpent.amountMinor, 35_000)
        XCTAssertEqual(story.totalIncome.amountMinor, 300_000)
        XCTAssertEqual(story.net.amountMinor, 265_000)
        XCTAssertEqual(story.activeSpendingDays, 2)
        XCTAssertEqual(story.transactionCount, 4)         // 3 debits + 1 credit in June
        XCTAssertEqual(story.topCategory?.categoryId, food)
        XCTAssertEqual(story.topCategory?.total.amountMinor, 15_000)
        XCTAssertEqual(story.biggestPurchase?.amountMinor, 20_000)
    }

    func testMonthlyStorySpendChangeVsPreviousMonth() {
        let txns = [
            debit(100_000, date(2026, 5, 10)),   // previous month
            debit(150_000, date(2026, 6, 10)),   // current month → +50%
        ]
        let story = svc.monthlyStory(currency: .omr, transactions: txns, reference: date(2026, 6, 15))
        XCTAssertEqual(story.spendChangeVsPreviousMonth ?? 0, 0.5, accuracy: 0.0001)
    }

    func testMonthlyStoryEmptyMonthIsZeroedNotNil() {
        let story = svc.monthlyStory(currency: .omr, transactions: [], reference: date(2026, 6, 15))
        XCTAssertTrue(story.isEmpty)
        XCTAssertEqual(story.totalSpent.amountMinor, 0)
        XCTAssertNil(story.savingsRate)
        XCTAssertNil(story.spendChangeVsPreviousMonth)
    }

    // MARK: - Item 67: savings rate

    func testSavingsRatePositive() {
        let rate = svc.savingsRate(currency: .omr,
                                   income: Money(amountMinor: 1_000_000, currency: .omr),
                                   spend: Money(amountMinor: 750_000, currency: .omr))
        XCTAssertEqual(rate.saved.amountMinor, 250_000)
        XCTAssertEqual(rate.rate, 0.25, accuracy: 0.0001)
        XCTAssertFalse(rate.isNegative)
    }

    func testSavingsRateNegativeWhenOverspending() {
        let rate = svc.savingsRate(currency: .omr,
                                   income: Money(amountMinor: 100_000, currency: .omr),
                                   spend: Money(amountMinor: 150_000, currency: .omr))
        XCTAssertEqual(rate.saved.amountMinor, -50_000)
        XCTAssertLessThan(rate.rate, 0)
        XCTAssertTrue(rate.isNegative)
    }

    func testSavingsRateNilWithoutIncome() {
        let txns = [debit(50_000, date(2026, 6, 5))]
        XCTAssertNil(svc.savingsRate(currency: .omr, transactions: txns))
    }

    // MARK: - Item 64: category trends

    func testCategoryTrendsAreContiguousAndZeroFilled() {
        let food = UUID()
        let txns = [
            debit(10_000, date(2026, 4, 5), category: food),   // 3 months back
            debit(30_000, date(2026, 6, 5), category: food),   // current month; May is a gap
        ]
        let trends = svc.categoryTrends(currency: .omr, transactions: txns, months: 3, reference: date(2026, 6, 20))
        XCTAssertEqual(trends.count, 1)
        XCTAssertEqual(trends[0].points, [10_000, 0, 30_000])   // Apr, May(gap), Jun
        XCTAssertEqual(trends[0].latest, 30_000)
        XCTAssertEqual(trends[0].peak, 30_000)
    }

    // MARK: - Item 65: growing / shrinking movers

    func testCategoryMovementsClassifyGrowingShrinkingAndNew() {
        let food = UUID(), transport = UUID(), shopping = UUID()
        let cur = (date(2026, 6, 1))..<(date(2026, 7, 1))
        let prev = (date(2026, 5, 1))..<(date(2026, 6, 1))
        let txns = [
            // food grew 100 → 200
            debit(100_000, date(2026, 5, 10), category: food),
            debit(200_000, date(2026, 6, 10), category: food),
            // transport shrank 80 → 30
            debit(80_000, date(2026, 5, 12), category: transport),
            debit(30_000, date(2026, 6, 12), category: transport),
            // shopping new this month
            debit(40_000, date(2026, 6, 14), category: shopping),
        ]
        let moves = svc.categoryMovements(currency: .omr, transactions: txns, current: cur, previous: prev)
        let foodMove = moves.first { $0.categoryId == food }!
        XCTAssertEqual(foodMove.delta.amountMinor, 100_000)
        XCTAssertTrue(foodMove.isGrowing)
        XCTAssertEqual(foodMove.changeFraction ?? 0, 1.0, accuracy: 0.0001)

        let shopMove = moves.first { $0.categoryId == shopping }!
        XCTAssertTrue(shopMove.isNew)
        XCTAssertNil(shopMove.changeFraction)

        let growing = svc.topGrowing(moves, limit: 3)
        XCTAssertEqual(growing.first?.categoryId, food)   // largest positive delta first
        let shrinking = svc.topShrinking(moves, limit: 3)
        XCTAssertEqual(shrinking.first?.categoryId, transport)
        XCTAssertEqual(shrinking.first?.delta.amountMinor, -50_000)
    }

    // MARK: - Item 66: rest-of-month forecast

    func testForecastProjectsLinearRunRate() {
        // Spent 100.000 by day 10 of a 30-day month → projects 300.000.
        let txns = [
            debit(40_000, date(2026, 6, 2)),
            debit(60_000, date(2026, 6, 8)),
        ]
        let forecast = svc.restOfMonthForecast(currency: .omr, transactions: txns, now: date(2026, 6, 10))
        XCTAssertEqual(forecast.spentSoFar.amountMinor, 100_000)
        XCTAssertEqual(forecast.elapsedDays, 10)
        XCTAssertEqual(forecast.daysInMonth, 30)
        XCTAssertEqual(forecast.projectedTotal.amountMinor, 300_000)
        XCTAssertEqual(forecast.projectedRemaining.amountMinor, 200_000)
        XCTAssertEqual(forecast.daysRemaining, 20)
    }

    func testForecastNeverProjectsBelowSpentSoFar() {
        // On the LAST day of the month, projection == spent (no rounding down below actual).
        let txns = [debit(123_456, date(2026, 6, 5))]
        let forecast = svc.restOfMonthForecast(currency: .omr, transactions: txns, now: date(2026, 6, 30))
        XCTAssertGreaterThanOrEqual(forecast.projectedTotal.amountMinor, forecast.spentSoFar.amountMinor)
    }

    func testForecastVsBaseline() {
        let txns = [debit(100_000, date(2026, 6, 10))]
        let forecast = svc.restOfMonthForecast(
            currency: .omr, transactions: txns, now: date(2026, 6, 10),
            baseline: Money(amountMinor: 250_000, currency: .omr)
        )
        // projected 300.000 vs baseline 250.000 → +50.000
        XCTAssertEqual(forecast.vsBaseline?.amountMinor, 50_000)
    }

    // MARK: - Item 68: personal-baseline comparison

    func testMonthlySpendBaselineAveragesActiveMonthsOnly() {
        // Reference June: baseline over the 3 prior months Mar/Apr/May. May has no spend (gap) → average
        // over the 2 ACTIVE months only.
        let txns = [
            debit(60_000, date(2026, 3, 10)),
            debit(120_000, date(2026, 4, 10)),
            // May: nothing
            debit(999_000, date(2026, 6, 10)),   // current month → excluded from baseline
        ]
        let baseline = svc.monthlySpendBaseline(currency: .omr, transactions: txns, months: 3, reference: date(2026, 6, 15))
        XCTAssertEqual(baseline.amountMinor, 90_000)   // (60 + 120) / 2 active months
    }

    func testBaselineComparisonDelta() {
        let txns = [
            debit(100_000, date(2026, 4, 10)),
            debit(100_000, date(2026, 5, 10)),
            debit(150_000, date(2026, 6, 10)),   // current
        ]
        let cmp = svc.baselineComparison(currency: .omr, transactions: txns, baselineMonths: 3, reference: date(2026, 6, 20))
        XCTAssertEqual(cmp.current.amountMinor, 150_000)
        XCTAssertEqual(cmp.baseline.amountMinor, 100_000)
        XCTAssertEqual(cmp.delta.amountMinor, 50_000)
        XCTAssertTrue(cmp.isAboveBaseline)
        XCTAssertEqual(cmp.changeFraction ?? 0, 0.5, accuracy: 0.0001)
    }

    // MARK: - Item 63: year-in-review / wrapped

    func testYearWrappedAggregatesByMonthAndHighlights() {
        let food = UUID()
        let txns = [
            debit(50_000, date(2026, 2, 10), category: food),
            debit(80_000, date(2026, 2, 20), category: food),   // Feb busiest (130.000)
            debit(40_000, date(2026, 7, 1)),
            credit(500_000, date(2026, 1, 5)),
            debit(99_000, date(2025, 12, 31)),                  // prior year → excluded
        ]
        let wrapped = svc.yearWrapped(currency: .omr, transactions: txns, year: 2026)
        XCTAssertEqual(wrapped.totalSpent.amountMinor, 170_000)
        XCTAssertEqual(wrapped.totalIncome.amountMinor, 500_000)
        XCTAssertEqual(wrapped.net.amountMinor, 330_000)
        XCTAssertEqual(wrapped.monthlySpend.count, 12)
        XCTAssertEqual(wrapped.monthlySpend[1], 130_000)        // February (index 1)
        XCTAssertEqual(wrapped.busiestMonthIndex, 1)
        XCTAssertEqual(wrapped.topCategory?.categoryId, food)
        XCTAssertEqual(wrapped.transactionCount, 4)
        XCTAssertTrue(wrapped.highlights.contains { $0.kind == .savedThisYear })
    }

    func testYearWrappedEmptyYear() {
        let wrapped = svc.yearWrapped(currency: .omr, transactions: [], year: 2026)
        XCTAssertTrue(wrapped.isEmpty)
        XCTAssertNil(wrapped.busiestMonthIndex)
        XCTAssertEqual(wrapped.monthlySpend, Array(repeating: Int64(0), count: 12))
    }

    // MARK: - Currency isolation

    func testInsightsAreCurrencyScoped() {
        let txns = [
            debit(100_000, date(2026, 6, 5)),                                                  // OMR
            Transaction(accountId: UUID(), amount: Money(amountMinor: 999_99, currency: .usd), // USD ignored
                        direction: .debit, date: date(2026, 6, 6)),
        ]
        let story = svc.monthlyStory(currency: .omr, transactions: txns, reference: date(2026, 6, 15))
        XCTAssertEqual(story.totalSpent.amountMinor, 100_000)
        XCTAssertEqual(story.transactionCount, 1)
    }

    // MARK: - excludedFromReports honored by insights/wrapped aggregators

    func testMonthlyStoryDropsExcludedRows() {
        let excluded = Transaction(accountId: UUID(), amount: Money(amountMinor: 99_000, currency: .omr),
                                   direction: .debit, date: date(2026, 6, 5), excludedFromReports: true)
        let txns = [
            debit(20_000, date(2026, 6, 3)),
            excluded,                                  // must not feed totals
            credit(300_000, date(2026, 6, 1)),
        ]
        let story = svc.monthlyStory(currency: .omr, transactions: txns, reference: date(2026, 6, 15))
        XCTAssertEqual(story.totalSpent.amountMinor, 20_000,
                       "An excluded debit must not count toward the monthly story.")
        XCTAssertEqual(story.transactionCount, 2)
    }

    func testYearWrappedDropsExcludedRows() {
        let excluded = Transaction(accountId: UUID(), amount: Money(amountMinor: 500_000, currency: .omr),
                                   direction: .debit, date: date(2026, 3, 5), excludedFromReports: true)
        let txns = [
            debit(100_000, date(2026, 1, 1)),
            excluded,                                  // must not feed the year-in-review
        ]
        let wrapped = svc.yearWrapped(currency: .omr, transactions: txns, year: 2026)
        XCTAssertEqual(wrapped.totalSpent.amountMinor, 100_000,
                       "An excluded debit must not feed the year-in-review totals.")
        XCTAssertEqual(wrapped.transactionCount, 1)
    }

    // MARK: - J3-01: `.declined` honored by monthlyStory + yearWrapped (matches ReportingService.report)

    func testMonthlyStoryDropsDeclinedRows() {
        let declined = Transaction(accountId: UUID(), amount: Money(amountMinor: 99_000, currency: .omr),
                                   direction: .debit, date: date(2026, 6, 5), status: .declined)
        let txns = [
            debit(20_000, date(2026, 6, 3)),
            declined,                                  // a failed attempt — must not count as spend
            credit(300_000, date(2026, 6, 1)),
        ]
        let story = svc.monthlyStory(currency: .omr, transactions: txns, reference: date(2026, 6, 15))
        XCTAssertEqual(story.totalSpent.amountMinor, 20_000,
                       "A declined debit must not count toward the monthly story (matches ReportingService.report).")
        XCTAssertEqual(story.transactionCount, 2, "the declined row is excluded from the count too")
    }

    func testYearWrappedDropsDeclinedRows() {
        let declined = Transaction(accountId: UUID(), amount: Money(amountMinor: 500_000, currency: .omr),
                                   direction: .debit, date: date(2026, 3, 5), status: .declined)
        let txns = [
            debit(100_000, date(2026, 1, 1)),
            declined,                                  // must not feed the year-in-review
        ]
        let wrapped = svc.yearWrapped(currency: .omr, transactions: txns, year: 2026)
        XCTAssertEqual(wrapped.totalSpent.amountMinor, 100_000,
                       "A declined debit must not feed the year-in-review totals.")
        XCTAssertEqual(wrapped.transactionCount, 1)
    }
}
