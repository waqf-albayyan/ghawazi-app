// FB#38/#39/#40/#42/#44 cash-flow analytics — pure CashFlowService logic (no UI, no fetching).
import XCTest
@testable import Ghawazi

final class CashFlowServiceTests: XCTestCase {

    private let svc = CashFlowService()
    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = h
        return cal.date(from: c)!
    }
    private func debit(_ minor: Int64, _ date: Date, merchant: String? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .debit, date: date, merchantName: merchant)
    }
    private func credit(_ minor: Int64, _ date: Date, merchant: String? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .credit, date: date, merchantName: merchant)
    }
    private func transfer(_ minor: Int64, _ date: Date, merchant: String? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .transfer, date: date, merchantName: merchant)
    }

    /// T1 — a transfer must not register as inflow or outflow on its day.
    func testDailyCashFlowExcludesTransfers() {
        let txns = [
            credit(50_000, date(2026, 6, 1)),
            debit(20_000, date(2026, 6, 1)),
            transfer(99_000, date(2026, 6, 1)),   // internal move — neutral
        ]
        let series = svc.dailyCashFlow(currency: .omr, transactions: txns)
        XCTAssertEqual(series[0].inflow.amountMinor, 50_000)
        XCTAssertEqual(series[0].outflow.amountMinor, 20_000)
        XCTAssertEqual(series[0].netMinor, 30_000)   // transfer adds nothing either side
    }

    // MARK: - FB#38 / FB#39 daily cash flow

    func testDailyCashFlowNetsInflowMinusOutflowPerDay() {
        let txns = [
            credit(50_000, date(2026, 6, 1)),   // +50.000
            debit(20_000, date(2026, 6, 1)),    // −20.000  -> net +30.000 on day 1
            debit(10_000, date(2026, 6, 3)),    // net −10.000 on day 3
        ]
        let series = svc.dailyCashFlow(currency: .omr, transactions: txns)
        // Contiguous: Jun 1, 2, 3 (Jun 2 zero-filled).
        XCTAssertEqual(series.count, 3)
        XCTAssertEqual(series[0].netMinor, 30_000)
        XCTAssertEqual(series[0].inflow.amountMinor, 50_000)
        XCTAssertEqual(series[0].outflow.amountMinor, 20_000)
        XCTAssertEqual(series[0].count, 2)
        XCTAssertTrue(series[1].isFlat)           // gap day
        XCTAssertEqual(series[1].count, 0)
        XCTAssertEqual(series[2].netMinor, -10_000)
        XCTAssertTrue(series[2].isNegative)
    }

    func testDailyCashFlowEmptyForNoMatchingCurrency() {
        let txns = [debit(10_000, date(2026, 6, 1))]
        XCTAssertTrue(svc.dailyCashFlow(currency: .usd, transactions: txns).isEmpty)
    }

    /// M-01 — every sibling (monthlyCalendar, monthEndProjection, runway, dailyNetSeries…) already
    /// excludes `.declined`; this overload didn't, so a declined debit attempt showed real outflow in
    /// the FB#39 timeline while the FB#38 month calendar (same screen, same day) correctly showed zero.
    func testDailyCashFlowExcludesDeclinedTransactions() {
        let declined = Transaction(accountId: UUID(), amount: Money(amountMinor: 50_000, currency: .omr),
                                   direction: .debit, date: date(2026, 6, 1), status: .declined)
        let txns = [credit(20_000, date(2026, 6, 1)), declined]
        let series = svc.dailyCashFlow(currency: .omr, transactions: txns)
        XCTAssertEqual(series[0].outflow.amountMinor, 0, "the declined debit attempt is not real outflow")
        XCTAssertEqual(series[0].netMinor, 20_000)
    }

    func testMonthlyCalendarHasOneEntryPerDayOfMonth() {
        let txns = [debit(10_000, date(2026, 6, 10)), credit(40_000, date(2026, 6, 10))]
        let grid = svc.monthlyCalendar(currency: .omr, transactions: txns, monthContaining: date(2026, 6, 15))
        XCTAssertEqual(grid.count, 30)   // June has 30 days
        let tenth = grid.first { cal.component(.day, from: $0.day) == 10 }
        XCTAssertEqual(tenth?.netMinor, 30_000)
        // A quiet day is present and flat.
        let first = grid.first { cal.component(.day, from: $0.day) == 1 }
        XCTAssertEqual(first?.netMinor, 0)
    }

    // MARK: - FB#40 month-end projection (deterministic run-rate)

    func testMonthEndProjectionStraightLineRunRate() {
        // 10 days into a 30-day month, net so far = −30.000 -> projected = −90.000.
        let txns = [debit(30_000, date(2026, 6, 5))]
        let p = svc.monthEndProjection(currency: .omr, transactions: txns, now: date(2026, 6, 10))!
        XCTAssertEqual(p.daysElapsed, 10)
        XCTAssertEqual(p.daysInMonth, 30)
        XCTAssertEqual(p.actualNetMinor, -30_000)
        XCTAssertEqual(p.projectedNetMinor, -90_000)
        XCTAssertEqual(p.remainingNet.amountMinor, -60_000)
        XCTAssertFalse(p.isComplete)
    }

    func testMonthEndProjectionEqualsActualOnLastDay() {
        let txns = [credit(100_000, date(2026, 6, 5)), debit(40_000, date(2026, 6, 20))]
        let p = svc.monthEndProjection(currency: .omr, transactions: txns, now: date(2026, 6, 30))!
        XCTAssertTrue(p.isComplete)
        XCTAssertEqual(p.projectedNetMinor, p.actualNetMinor)
        XCTAssertEqual(p.actualNetMinor, 60_000)
    }

    func testMonthEndProjectionExcludesFutureAndOtherMonths() {
        let txns = [
            debit(10_000, date(2026, 5, 28)),   // previous month — excluded
            debit(20_000, date(2026, 6, 5)),    // counts
            debit(99_000, date(2026, 6, 25)),   // after `now` — excluded
        ]
        let p = svc.monthEndProjection(currency: .omr, transactions: txns, now: date(2026, 6, 10))!
        XCTAssertEqual(p.actualNetMinor, -20_000)
    }

    // MARK: - FB#42 runway

    func testRunwayDividesBalanceByDailyBurn() {
        // Over a 10-day window: 100.000 spent across 2 days -> burn = 100.000/10 = 10.000/day.
        let now = date(2026, 6, 20)
        let txns = [debit(60_000, date(2026, 6, 18)), debit(40_000, date(2026, 6, 19))]
        let est = svc.runway(balance: Money(amountMinor: 250_000, currency: .omr),
                             transactions: txns, now: now, windowDays: 10)
        XCTAssertEqual(est.averageDailyBurnMinor, 10_000)
        XCTAssertEqual(est.days, 25)   // 250.000 / 10.000
    }

    func testRunwayNilWhenNetPositive() {
        let now = date(2026, 6, 20)
        // Net positive over the window (more credit than debit) -> no finite runway.
        let txns = [credit(100_000, date(2026, 6, 19))]
        let est = svc.runway(balance: Money(amountMinor: 50_000, currency: .omr),
                             transactions: txns, now: now, windowDays: 10)
        XCTAssertEqual(est.averageDailyBurnMinor, 0)
        XCTAssertNil(est.days)
    }

    func testRunwayZeroWhenBalanceDepleted() {
        let now = date(2026, 6, 20)
        let txns = [debit(10_000, date(2026, 6, 19))]
        let est = svc.runway(balance: Money(amountMinor: 0, currency: .omr),
                             transactions: txns, now: now, windowDays: 10)
        XCTAssertEqual(est.days, 0)
        XCTAssertTrue(est.isDepleted)
    }

    func testRunwayBurnUsesNetNegativeDaysOnly() {
        // A day with both a big credit and a debit nets positive -> contributes 0 burn.
        let now = date(2026, 6, 20)
        let txns = [
            credit(100_000, date(2026, 6, 18)), debit(20_000, date(2026, 6, 18)), // day net +80.000 -> 0 burn
            debit(30_000, date(2026, 6, 19)),                                     // day net −30.000 -> burn 30.000
        ]
        let est = svc.runway(balance: Money(amountMinor: 300_000, currency: .omr),
                             transactions: txns, now: now, windowDays: 10)
        XCTAssertEqual(est.averageDailyBurnMinor, 3_000)   // 30.000 / 10 days
    }

    // MARK: - FB#44 recurring vs one-off

    func testRecurringSplitByDistinctMonths() {
        let txns = [
            debit(50_000, date(2026, 4, 1), merchant: "Rent"),   // 3 distinct months -> recurring
            debit(50_000, date(2026, 5, 1), merchant: "Rent"),
            debit(50_000, date(2026, 6, 1), merchant: "Rent"),
            debit(12_000, date(2026, 6, 7), merchant: "Cafe"),   // single month -> one-off
            debit(8_000, date(2026, 6, 9)),                      // no merchant -> one-off
        ]
        let split = svc.recurringSplit(currency: .omr, transactions: txns, minOccurrences: 2)
        XCTAssertEqual(split.recurringTotal.amountMinor, 150_000)
        XCTAssertEqual(split.recurringCount, 3)
        XCTAssertEqual(split.oneOffTotal.amountMinor, 20_000)
        XCTAssertEqual(split.oneOffCount, 2)
        XCTAssertEqual(split.recurringMerchants.count, 1)
        XCTAssertEqual(split.recurringMerchants.first?.name, "Rent")
        XCTAssertEqual(split.recurringMerchants.first?.monthsSeen, 3)
    }

    func testRecurringSameMonthRepeatsAreNotRecurring() {
        // Two charges in the SAME month is not a recurrence signal (1 distinct month < 2).
        let txns = [
            debit(5_000, date(2026, 6, 1), merchant: "Cafe"),
            debit(5_000, date(2026, 6, 15), merchant: "Cafe"),
        ]
        let split = svc.recurringSplit(currency: .omr, transactions: txns, minOccurrences: 2)
        XCTAssertEqual(split.recurringCount, 0)
        XCTAssertEqual(split.oneOffTotal.amountMinor, 10_000)
    }

    func testRecurringMerchantsSortedByTotalDescendingWithTieBreak() {
        let txns = [
            debit(10_000, date(2026, 5, 1), merchant: "Zeta"),
            debit(10_000, date(2026, 6, 1), merchant: "Zeta"),
            debit(10_000, date(2026, 5, 1), merchant: "Alpha"),  // equal total -> name tie-break
            debit(10_000, date(2026, 6, 1), merchant: "Alpha"),
            debit(40_000, date(2026, 5, 1), merchant: "Beta"),
            debit(40_000, date(2026, 6, 1), merchant: "Beta"),
        ]
        let split = svc.recurringSplit(currency: .omr, transactions: txns, minOccurrences: 2)
        XCTAssertEqual(split.recurringMerchants.map(\.name), ["Beta", "Alpha", "Zeta"])
    }

    // MARK: - CashFlowView gate (pure)

    func testCashFlowSectionStateHiddenWhenDisabled() {
        let state = CashFlowView.state(enabled: false, daily: [], recurring: nil, projection: nil, runway: nil)
        XCTAssertEqual(state, .hidden)
    }

    func testCashFlowSectionStateEmptyWhenEnabledButNoData() {
        let state = CashFlowView.state(enabled: true, daily: [], recurring: nil, projection: nil, runway: nil)
        XCTAssertEqual(state, .empty)
    }

    func testCashFlowSectionStateReadyWithDailyData() {
        let daily = svc.dailyCashFlow(currency: .omr, transactions: [debit(1_000, date(2026, 6, 1))])
        let state = CashFlowView.state(enabled: true, daily: daily, recurring: nil, projection: nil, runway: nil)
        XCTAssertEqual(state, .ready)
    }

    // MARK: - excludedFromReports honored by cash-flow aggregators

    private func excludedDebit(_ minor: Int64, _ date: Date, merchant: String? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .debit, date: date, merchantName: merchant, excludedFromReports: true)
    }

    func testDailyCashFlowDropsExcludedRows() {
        let txns = [
            debit(20_000, date(2026, 6, 1)),
            excludedDebit(99_000, date(2026, 6, 1)),   // must not feed outflow
        ]
        let series = svc.dailyCashFlow(currency: .omr, transactions: txns)
        XCTAssertEqual(series.count, 1)
        XCTAssertEqual(series[0].outflow.amountMinor, 20_000,
                       "An excluded debit must not feed daily cash-flow outflow.")
        XCTAssertEqual(series[0].count, 1)
    }

    func testRecurringSplitDropsExcludedRows() {
        let txns = [
            debit(10_000, date(2026, 5, 1), merchant: "Netflix"),
            debit(10_000, date(2026, 6, 1), merchant: "Netflix"),
            excludedDebit(50_000, date(2026, 6, 2), merchant: "Netflix"),  // excluded
        ]
        let split = svc.recurringSplit(currency: .omr, transactions: txns)
        XCTAssertEqual(split.recurringTotal.amountMinor, 20_000,
                       "An excluded debit must not feed the recurring/one-off split.")
    }
}
