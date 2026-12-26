// Tasks 20, 21, 25, 26, 27, 28 — deterministic debt-payoff intelligence (pure DebtPlanner logic).
import XCTest
@testable import Ghawazi

final class DebtPlannerTests: XCTestCase {

    private let planner = DebtPlanner()
    private let omr = Currency.omr

    private func money(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: omr) }

    private func debt(_ name: String, balance: Int64, aprBps: Int, min: Int64) -> DebtAccount {
        DebtAccount(id: UUID(), name: name, balance: money(balance), aprBps: aprBps, minimumPayment: money(min))
    }

    // MARK: - Task 20 · ordering

    func testAvalancheOrdersByHighestRateFirst() {
        let a = debt("A", balance: 100_000, aprBps: 1200, min: 5_000)   // 12%
        let b = debt("B", balance: 50_000,  aprBps: 2400, min: 2_500)   // 24%
        let order = planner.order([a, b], by: .avalanche)
        XCTAssertEqual(order.map(\.name), ["B", "A"])
    }

    func testSnowballOrdersBySmallestBalanceFirst() {
        let a = debt("A", balance: 100_000, aprBps: 1200, min: 5_000)
        let b = debt("B", balance: 50_000,  aprBps: 2400, min: 2_500)
        let order = planner.order([a, b], by: .snowball)
        XCTAssertEqual(order.map(\.name), ["B", "A"])
    }

    func testOrderingIsDeterministicOnTies() {
        // Same balance + same APR → tie broken by name then id, stably.
        let a = debt("Zebra", balance: 50_000, aprBps: 1000, min: 1_000)
        let b = debt("Apple", balance: 50_000, aprBps: 1000, min: 1_000)
        let order1 = planner.order([a, b], by: .snowball).map(\.name)
        let order2 = planner.order([b, a], by: .snowball).map(\.name)
        XCTAssertEqual(order1, order2)
        XCTAssertEqual(order1, ["Apple", "Zebra"])
    }

    // MARK: - Task 20 · plan rollover

    func testPlanClearsAllDebtsAndRollsOver() {
        let a = debt("Small", balance: 100_000, aprBps: 0, min: 10_000)
        let b = debt("Big",   balance: 300_000, aprBps: 0, min: 10_000)
        // Budget 50.000/mo, no interest. Total 400.000 → 8 months.
        let plan = planner.plan(debts: [a, b], strategy: .snowball, monthlyBudget: money(50_000), currency: omr)
        XCTAssertTrue(plan.isFeasible)
        XCTAssertEqual(plan.months, 8)
        XCTAssertEqual(plan.totalPaid.amountMinor, 400_000)
        XCTAssertEqual(plan.totalInterest.amountMinor, 0)
        // Snowball: small one cleared first.
        let smallCleared = plan.clearedMonthByDebt[a.id]!
        let bigCleared = plan.clearedMonthByDebt[b.id]!
        XCTAssertLessThan(smallCleared, bigCleared)
    }

    func testPlanIsInfeasibleWhenBudgetBelowInterest() {
        // Balance 1,000.000 OMR at 24% → ~20.000/mo interest. Budget 10.000 can't cover it.
        let d = debt("Card", balance: 1_000_000, aprBps: 2400, min: 10_000)
        let plan = planner.plan(debts: [d], strategy: .avalanche, monthlyBudget: money(10_000), currency: omr)
        XCTAssertFalse(plan.isFeasible)
        XCTAssertEqual(plan.months, 0)
    }

    func testAvalancheNeverCostsMoreInterestThanSnowball() {
        let a = debt("HighRate", balance: 200_000, aprBps: 3000, min: 5_000)
        let b = debt("LowRate",  balance: 200_000, aprBps: 600,  min: 5_000)
        let budget = money(40_000)
        let av = planner.plan(debts: [a, b], strategy: .avalanche, monthlyBudget: budget, currency: omr)
        let sn = planner.plan(debts: [a, b], strategy: .snowball, monthlyBudget: budget, currency: omr)
        XCTAssertTrue(av.isFeasible); XCTAssertTrue(sn.isFeasible)
        XCTAssertLessThanOrEqual(av.totalInterest.amountMinor, sn.totalInterest.amountMinor)
    }

    func testPlanIgnoresOtherCurrencies() {
        let usd = Currency.usd
        let omrDebt = debt("OMR", balance: 100_000, aprBps: 0, min: 10_000)
        let usdDebt = DebtAccount(id: UUID(), name: "USD", balance: Money(amountMinor: 50_000, currency: usd),
                                  aprBps: 0, minimumPayment: Money(amountMinor: 5_000, currency: usd))
        let plan = planner.plan(debts: [omrDebt, usdDebt], strategy: .snowball, monthlyBudget: money(50_000), currency: omr)
        XCTAssertEqual(plan.order.count, 1)
        XCTAssertEqual(plan.order.first?.name, "OMR")
    }

    // MARK: - Task 21 · debt-free date

    func testDebtFreeDateIsMonthsAhead() {
        let d = debt("D", balance: 100_000, aprBps: 0, min: 25_000)
        let plan = planner.plan(debts: [d], strategy: .snowball, monthlyBudget: money(25_000), currency: omr)
        XCTAssertEqual(plan.months, 4)
        let start = ReportingService.reportCalendar.date(from: DateComponents(year: 2026, month: 1, day: 15))!
        let dfd = planner.debtFreeDate(for: plan, from: start)!
        let expected = ReportingService.reportCalendar.date(from: DateComponents(year: 2026, month: 5, day: 15))!
        XCTAssertEqual(ReportingService.reportCalendar.startOfDay(for: dfd),
                       ReportingService.reportCalendar.startOfDay(for: expected))
    }

    func testDebtFreeDateNilWhenInfeasible() {
        let d = debt("D", balance: 1_000_000, aprBps: 2400, min: 1_000)
        let plan = planner.plan(debts: [d], strategy: .avalanche, monthlyBudget: money(1_000), currency: omr)
        XCTAssertNil(planner.debtFreeDate(for: plan))
    }

    // MARK: - Task 25 · min vs full

    func testMinimumVsFullSavesInterestAndMonths() {
        // 1,000.000 OMR at 18%; minimum 20.000 vs full 100.000.
        let d = debt("Card", balance: 1_000_000, aprBps: 1800, min: 20_000)
        let cmp = planner.compareMinimumVsFull(debt: d, fullPayment: money(100_000))
        XCTAssertTrue(cmp.minimumFeasible)
        XCTAssertTrue(cmp.fullMonths < cmp.minimumMonths)
        XCTAssertGreaterThan(cmp.interestSaved.amountMinor, 0)
        XCTAssertEqual(cmp.monthsSaved, cmp.minimumMonths - cmp.fullMonths)
    }

    func testMinimumOnlyMarkedInfeasibleWhenItNeverClears() {
        // Minimum below monthly interest → never clears.
        let d = debt("Card", balance: 1_000_000, aprBps: 2400, min: 5_000)
        let cmp = planner.compareMinimumVsFull(debt: d, fullPayment: money(150_000))
        XCTAssertFalse(cmp.minimumFeasible)
    }

    // MARK: - Task 26 · interest paid-to-date

    func testInterestPaidToDateProportionalToPrincipalRetired() {
        // Financed 600.000, total repayable 660.000 → 60.000 cost. Half repaid (remaining 300.000).
        let paid = planner.interestPaidToDate(
            totalRepayable: money(660_000), financed: money(600_000), remaining: money(300_000)
        )
        XCTAssertEqual(paid.amountMinor, 30_000)   // half the cost recognized
    }

    func testInterestPaidToDateZeroWhenNothingRepaid() {
        let paid = planner.interestPaidToDate(
            totalRepayable: money(660_000), financed: money(600_000), remaining: money(600_000)
        )
        XCTAssertEqual(paid.amountMinor, 0)
    }

    func testInterestPaidToDateDoesNotTrapOnHugeAmounts() {
        // `totalCost * principalPaid` would overflow Int64 here; the calc must clamp and return a finite,
        // non-negative figure instead of trapping (graceful degradation for a pathological input).
        let huge: Int64 = 9_000_000_000_000_000
        let paid = planner.interestPaidToDate(
            totalRepayable: money(huge * 2), financed: money(huge), remaining: money(0)
        )
        XCTAssertGreaterThanOrEqual(paid.amountMinor, 0, "Must not trap or return a negative on overflow.")
    }

    // MARK: - Task 20 · feasibility depends on budget alone

    func testZeroBudgetPlanIsInfeasibleEvenWithMinimum() {
        // A zero budget can never amortize even when a contractual minimum exists — the plan must report
        // infeasible immediately rather than simulating 600 months.
        let d = debt("Loan", balance: 100_000, aprBps: 0, min: 10_000)
        let plan = planner.plan(debts: [d], strategy: .snowball, monthlyBudget: money(0), currency: omr)
        XCTAssertFalse(plan.isFeasible)
        XCTAssertEqual(plan.months, 0)
    }

    func testZeroRatePlanFeasibleWithPositiveBudget() {
        // Zero interest + positive budget covering the balance is feasible (budget-alone rule).
        let d = debt("Loan", balance: 100_000, aprBps: 0, min: 0)
        let plan = planner.plan(debts: [d], strategy: .snowball, monthlyBudget: money(25_000), currency: omr)
        XCTAssertTrue(plan.isFeasible)
        XCTAssertEqual(plan.months, 4)
    }

    // MARK: - Task 27 · debt-to-income

    func testDebtToIncomeRatioBps() {
        // 360.000 debt / 1,000.000 income = 36.00% = 3600 bps.
        let dti = planner.debtToIncome(monthlyDebtPayments: money(360_000), monthlyIncome: money(1_000_000))
        XCTAssertEqual(dti.ratioBps, 3600)
        XCTAssertEqual(dti.band, .healthy)
    }

    func testDebtToIncomeBands() {
        XCTAssertEqual(planner.debtToIncome(monthlyDebtPayments: money(400_000), monthlyIncome: money(1_000_000)).band, .caution)
        XCTAssertEqual(planner.debtToIncome(monthlyDebtPayments: money(500_000), monthlyIncome: money(1_000_000)).band, .high)
    }

    func testDebtToIncomeNilOnZeroIncome() {
        let dti = planner.debtToIncome(monthlyDebtPayments: money(360_000), monthlyIncome: money(0))
        XCTAssertNil(dti.ratioBps)
        XCTAssertNil(dti.band)
    }

    // MARK: - Task 28 · extra payment impact

    func testExtraPaymentSavesInterestAndMonths() {
        let d = debt("Card", balance: 1_000_000, aprBps: 1800, min: 20_000)
        let impact = planner.extraPaymentImpact(
            debts: [d], strategy: .avalanche, monthlyBudget: money(50_000), extra: money(50_000), currency: omr
        )
        XCTAssertTrue(impact.bothFeasible)
        XCTAssertGreaterThan(impact.interestSaved.amountMinor, 0)
        XCTAssertGreaterThan(impact.monthsSaved, 0)
        XCTAssertLessThan(impact.acceleratedMonths, impact.baselineMonths)
    }

    func testExtraPaymentImpactNotBothFeasibleWhenBaselineInfeasible() {
        let d = debt("Card", balance: 1_000_000, aprBps: 2400, min: 1_000)
        let impact = planner.extraPaymentImpact(
            debts: [d], strategy: .avalanche, monthlyBudget: money(5_000), extra: money(1_000), currency: omr
        )
        XCTAssertFalse(impact.bothFeasible)
    }

    // MARK: - DebtAccount from Liability

    func testDebtAccountFromSettledLiabilityIsNil() {
        let l = Liability(name: "Done", type: .loan, totalAmount: money(100_000),
                          remainingAmount: money(0), isSettled: true)
        XCTAssertNil(DebtAccount(liability: l))
    }
}
