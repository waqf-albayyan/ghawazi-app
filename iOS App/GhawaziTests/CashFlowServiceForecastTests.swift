// Focused tests for the additive CashFlowService items: NF-053 bill-aware safe-to-spend,
// NF-059 forecast min-data gate, NF-062 surplus-goal suggestion, NF-071 committed split, PE-055
// shared per-day series. Deterministic, integer-minor-unit, OMR (3-decimal). No AI, no network.
import XCTest
@testable import Ghawazi

final class CashFlowServiceForecastTests: XCTestCase {

    private let svc = CashFlowService()
    private let cal = ReportingService.reportCalendar

    private func debit(_ minor: Int64, _ date: Date, _ merchant: String? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .debit, date: date, merchantName: merchant)
    }
    private func credit(_ minor: Int64, _ date: Date, _ merchant: String? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .credit, date: date, merchantName: merchant)
    }
    private func day(_ offsetFromNow: Int, now: Date) -> Date {
        cal.date(byAdding: .day, value: offsetFromNow, to: now) ?? now
    }

    // MARK: - PE-055 shared series derivations match the per-transaction methods

    func testSharedSeriesMatchesDirectMethods() {
        let now = cal.startOfDay(for: Date())
        let txs = [
            debit(30_000, day(-2, now: now)),
            credit(120_000, day(-1, now: now)),
            debit(15_000, now),
        ]
        let series = svc.dailyNetSeries(currency: .omr, transactions: txs)

        let directDaily = svc.dailyCashFlow(currency: .omr, transactions: txs)
        let seriesDaily = svc.dailyCashFlow(from: series)
        XCTAssertEqual(directDaily, seriesDaily)

        let directProj = svc.monthEndProjection(currency: .omr, transactions: txs, now: now)
        let seriesProj = svc.monthEndProjection(from: series, now: now)
        XCTAssertEqual(directProj, seriesProj)

        let balance = Money(amountMinor: 500_000, currency: .omr)
        let directRunway = svc.runway(balance: balance, transactions: txs, now: now)
        let seriesRunway = svc.runway(from: series, balance: balance, now: now)
        XCTAssertEqual(directRunway, seriesRunway)

        let directCal = svc.monthlyCalendar(currency: .omr, transactions: txs, monthContaining: now)
        let seriesCal = svc.monthlyCalendar(from: series, monthContaining: now)
        XCTAssertEqual(directCal, seriesCal)
    }

    // MARK: - NF-059 forecast min-data gate

    func testForecastGateBlocksUntilEnoughSpendDays() {
        let now = cal.startOfDay(for: Date())
        // Two distinct spend days only.
        let txs = [debit(10_000, day(-1, now: now)), debit(5_000, now)]
        let gate = svc.forecastGate(currency: .omr, transactions: txs, now: now, requiredSpendDays: 5)
        XCTAssertEqual(gate.spendDays, 2)
        XCTAssertFalse(gate.hasEnoughData)
        XCTAssertEqual(gate.remainingDays, 3)
    }

    func testForecastGatePassesWithEnoughDistinctDays() {
        let now = cal.startOfDay(for: Date())
        let txs = (0..<5).map { debit(1_000, day(-$0, now: now)) }
        let gate = svc.forecastGate(currency: .omr, transactions: txs, now: now, requiredSpendDays: 5)
        XCTAssertTrue(gate.hasEnoughData)
        XCTAssertEqual(gate.remainingDays, 0)
    }

    func testForecastGateFromSeriesMatchesDirect() {
        let now = cal.startOfDay(for: Date())
        let txs = (0..<3).map { debit(2_000, day(-$0, now: now)) }
        let series = svc.dailyNetSeries(currency: .omr, transactions: txs)
        let direct = svc.forecastGate(currency: .omr, transactions: txs, now: now)
        let fromSeries = svc.forecastGate(from: series, now: now)
        XCTAssertEqual(direct, fromSeries)
    }

    // MARK: - NF-053 bill-aware safe-to-spend

    func testBillAwareSafeToSpendSubtractsCommittedBills() {
        // Use mid-month so there are remaining days but a modest run-rate.
        let now = cal.date(from: DateComponents(year: 2026, month: 3, day: 15)) ?? Date()
        let monthStart = cal.dateInterval(of: .month, for: now)?.start ?? now
        let txs = [debit(30_000, cal.date(byAdding: .day, value: 1, to: monthStart) ?? monthStart)]
        let balance = Money(amountMinor: 1_000_000, currency: .omr)

        // A rent bill due before month end.
        let rent = RecurringItem(
            name: "Rent",
            amount: Money(amountMinor: 200_000, currency: .omr),
            frequency: .monthly,
            direction: .debit,
            nextDueDate: cal.date(byAdding: .day, value: 5, to: now) ?? now
        )
        let sts = svc.safeToSpend(
            currency: .omr, balance: balance, transactions: txs,
            recurringItems: [rent], now: now
        )
        let unwrapped = try? XCTUnwrap(sts)
        XCTAssertNotNil(unwrapped)
        XCTAssertEqual(unwrapped?.committedMinor, 200_000)
        // Bill-aware is strictly below plain when there is a committed bill.
        if let s = unwrapped {
            XCTAssertLessThan(s.billAwareMinor, s.plainMinor)
            XCTAssertEqual(s.billAwareMinor, max(0, s.plainMinor - 200_000))
        }
    }

    func testSafeToSpendNilOnCurrencyMismatch() {
        let result = svc.safeToSpend(
            currency: .omr,
            balance: Money(amountMinor: 100, currency: .usd),
            transactions: []
        )
        XCTAssertNil(result)
    }

    // MARK: - NF-062 surplus-goal suggestion

    func testSurplusSuggestionRequiresConsecutivePositiveMonths() {
        let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 28)) ?? Date()
        // Build a positive net in each of the last 3 whole months + current month.
        var txs: [Transaction] = []
        for back in 0..<4 {
            guard let m = cal.date(byAdding: .month, value: -back, to: now),
                  let start = cal.dateInterval(of: .month, for: m)?.start else { continue }
            let mid = cal.date(byAdding: .day, value: 2, to: start) ?? start
            txs.append(credit(500_000, mid))
            txs.append(debit(100_000, mid))
        }
        let suggestion = svc.surplusGoalSuggestion(
            currency: .omr, transactions: txs, now: now, minPositiveMonths: 3
        )
        let unwrapped = try? XCTUnwrap(suggestion)
        XCTAssertNotNil(unwrapped)
        if let s = unwrapped {
            XCTAssertGreaterThanOrEqual(s.positiveMonths, 3)
            XCTAssertGreaterThan(s.suggestedMinor, 0)
        }
    }

    func testNoSurplusSuggestionWhenNetNegative() {
        let now = Date()
        let txs = [debit(300_000, now)]
        let suggestion = svc.surplusGoalSuggestion(currency: .omr, transactions: txs, now: now)
        XCTAssertNil(suggestion)
    }

    // MARK: - NF-071 committed split & trend

    func testCommittedSplitClassifiesRecurringAsCommitted() {
        let now = cal.startOfDay(for: Date())
        // "Netflix" charged across 3 distinct months → committed. A one-off café → discretionary.
        let txs = [
            debit(5_000, day(-65, now: now), "Netflix"),
            debit(5_000, day(-35, now: now), "Netflix"),
            debit(5_000, now, "Netflix"),
            debit(2_000, now, "Cafe"),
        ]
        let split = svc.committedSplit(currency: .omr, transactions: txs)
        XCTAssertEqual(split.committedMinor, 15_000)
        XCTAssertEqual(split.discretionaryMinor, 2_000)
        XCTAssertEqual(split.totalMinor, 17_000)
        XCTAssertGreaterThan(split.fixedCostRatio, 0.8)
    }

    func testCommittedTrendReturnsRequestedMonthCount() {
        let now = cal.startOfDay(for: Date())
        let txs = [debit(5_000, now, "Spotify")]
        let trend = svc.committedTrend(currency: .omr, transactions: txs, months: 6, now: now)
        XCTAssertEqual(trend.count, 6)
        // Oldest → newest ordering.
        if trend.count >= 2 {
            XCTAssertLessThan(trend[0].monthStart, trend[1].monthStart)
        }
    }
}
