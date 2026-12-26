// Pure deterministic logic for Category 2 (Goals, savings & envelopes): GoalEngine + Goal model.
import XCTest
@testable import Ghawazi

final class GoalEngineTests: XCTestCase {

    private let engine = GoalEngine()
    private let cal = GoalEngine.calendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }
    private func omr(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: .omr) }
    private func debit(_ minor: Int64, _ date: Date = Date()) -> Transaction {
        Transaction(accountId: UUID(), amount: omr(minor), direction: .debit, date: date)
    }

    // MARK: - #12/#13 Goal progress (savings + envelope withdrawals)

    func testProgressIsDerivedFromEntriesAndFlooredAtZero() {
        var goal = Goal(name: "Trip", targetMinor: 100_000)   // OMR 100.000
        goal.entries = [GoalEntry(amountMinor: 30_000), GoalEntry(amountMinor: 20_000)]
        XCTAssertEqual(goal.savedMinor, 50_000)
        XCTAssertEqual(goal.remainingMinor, 50_000)
        XCTAssertEqual(goal.progress, 0.5, accuracy: 0.0001)
        XCTAssertFalse(goal.isComplete)

        // An envelope spend draws it down.
        goal.entries.append(GoalEntry(amountMinor: -10_000))
        XCTAssertEqual(goal.savedMinor, 40_000)

        // Net-negative never shows as negative progress.
        goal.entries.append(GoalEntry(amountMinor: -90_000))
        XCTAssertEqual(goal.savedMinor, 0)
        XCTAssertEqual(goal.progress, 0)
    }

    func testCompletionAndProgressClampToOne() {
        var goal = Goal(name: "Phone", targetMinor: 50_000)
        goal.entries = [GoalEntry(amountMinor: 60_000)]
        XCTAssertTrue(goal.isComplete)
        XCTAssertEqual(goal.progress, 1, accuracy: 0.0001)
        XCTAssertEqual(goal.remainingMinor, 0)
    }

    func testZeroTargetNeverDividesByZero() {
        let empty = Goal(name: "x", targetMinor: 0)
        XCTAssertEqual(empty.progress, 0)
        var funded = Goal(name: "y", targetMinor: 0)
        funded.entries = [GoalEntry(amountMinor: 1_000)]
        XCTAssertEqual(funded.progress, 1)   // something saved against no target reads complete
    }

    // MARK: - #14 Emergency-fund target

    func testEmergencyFundTargetIsMonthsTimesAverageMonthlySpend() {
        // Two active months: Jan 30.000, Mar 60.000 → active-average = 45.000.
        let txns = [
            debit(30_000, date(2026, 1, 15)),
            debit(60_000, date(2026, 3, 15)),
        ]
        let target = engine.emergencyFundTarget(months: 3, currency: .omr, transactions: txns)
        XCTAssertEqual(target.amountMinor, 135_000)   // 45.000 × 3
        XCTAssertEqual(target.currency, .omr)
    }

    func testEmergencyFundTargetIsZeroWithNoSpend() {
        XCTAssertEqual(engine.emergencyFundTarget(months: 6, currency: .omr, transactions: []).amountMinor, 0)
    }

    // MARK: - #15 Round-up tracking (OMR is 3-decimal!)

    func testRoundUpHonorsThreeDecimalOMR() {
        // 7.186 → next whole rial 8.000 → round up 0.814 (814 baisa). NOT computed against 100.
        XCTAssertEqual(engine.roundUpMinor(forSpendMinor: 7_186, currency: .omr), 814)
        // Already whole → no phantom round-up.
        XCTAssertEqual(engine.roundUpMinor(forSpendMinor: 8_000, currency: .omr), 0)
        // 0.001 → 0.999.
        XCTAssertEqual(engine.roundUpMinor(forSpendMinor: 1, currency: .omr), 999)
    }

    func testRoundUpTwoDecimalCurrency() {
        XCTAssertEqual(engine.roundUpMinor(forSpendMinor: 1_250, currency: .usd), 50)   // 12.50 → 13.00
        XCTAssertEqual(engine.roundUpMinor(forSpendMinor: 1_300, currency: .usd), 0)
    }

    func testRoundUpSweepSumsDebitsInCurrencyOnly() {
        let txns = [
            debit(7_186),                                   // 814
            debit(1),                                       // 999
            Transaction(accountId: UUID(), amount: Money(amountMinor: 1_250, currency: .usd),
                        direction: .debit, date: Date()),  // wrong currency → ignored
            Transaction(accountId: UUID(), amount: omr(5_000), direction: .credit, date: Date()), // credit → ignored
        ]
        XCTAssertEqual(engine.roundUpSweepMinor(transactions: txns, currency: .omr), 1_813)
    }

    // MARK: - #16 Auto-fund (deterministic, idempotent, no backlog compounding)

    func testAutoFundDueOnFirstRunThenSilentUntilNextPeriod() {
        let rule = GoalAutoFundRule(amountMinor: 10_000, cadence: .monthly, lastFundedAt: nil)
        XCTAssertEqual(engine.dueContributionMinor(for: rule, now: date(2026, 1, 1)), 10_000)

        let funded = GoalAutoFundRule(amountMinor: 10_000, cadence: .monthly, lastFundedAt: date(2026, 1, 1))
        // Same month → not due.
        XCTAssertEqual(engine.dueContributionMinor(for: funded, now: date(2026, 1, 20)), 0)
        // After one month boundary → due, exactly one period's amount (no compounding of skipped months).
        XCTAssertEqual(engine.dueContributionMinor(for: funded, now: date(2026, 5, 1)), 10_000)
    }

    func testAutoFundWeeklyBoundary() {
        let rule = GoalAutoFundRule(amountMinor: 5_000, cadence: .weekly, lastFundedAt: date(2026, 6, 1))
        XCTAssertFalse(engine.isAutoFundDue(for: rule, now: date(2026, 6, 5)))
        XCTAssertTrue(engine.isAutoFundDue(for: rule, now: date(2026, 6, 9)))
    }

    func testAutoFundZeroAmountNeverDue() {
        let rule = GoalAutoFundRule(amountMinor: 0, cadence: .monthly, lastFundedAt: nil)
        XCTAssertEqual(engine.dueContributionMinor(for: rule, now: Date()), 0)
    }

    // MARK: - #17 Multi-goal prioritization (waterfall)

    func testAllocateWaterfallByPriority() {
        let g1 = Goal(name: "A", targetMinor: 20_000, entries: [], priority: 1, createdAt: date(2026, 1, 1))
        let g2 = Goal(name: "B", targetMinor: 50_000, entries: [], priority: 2, createdAt: date(2026, 1, 2))
        // Budget 30.000: A takes its full 20.000, B gets the remaining 10.000.
        let allocs = engine.allocate(budgetMinor: 30_000, goals: [g2, g1], currency: .omr)
        XCTAssertEqual(allocs.count, 2)
        XCTAssertEqual(allocs[0].goalId, g1.id)
        XCTAssertEqual(allocs[0].allocatedMinor, 20_000)
        XCTAssertEqual(allocs[1].goalId, g2.id)
        XCTAssertEqual(allocs[1].allocatedMinor, 10_000)
    }

    func testAllocateSkipsCompleteArchivedAndOtherCurrency() {
        var complete = Goal(name: "Done", targetMinor: 10_000, priority: 1)
        complete.entries = [GoalEntry(amountMinor: 10_000)]
        var archived = Goal(name: "Old", targetMinor: 10_000, priority: 2)
        archived.isArchived = true
        let active = Goal(name: "Live", targetMinor: 10_000, priority: 3)
        let usd = Goal(name: "USD", currency: .usd, targetMinor: 10_000, priority: 0)
        let allocs = engine.allocate(budgetMinor: 100_000, goals: [complete, archived, active, usd], currency: .omr)
        XCTAssertEqual(allocs.count, 1)
        XCTAssertEqual(allocs[0].goalId, active.id)
        XCTAssertEqual(allocs[0].allocatedMinor, 10_000)
    }

    func testPrioritizedTieBreakIsDeterministic() {
        let a = Goal(name: "a", targetMinor: 1, priority: 5, createdAt: date(2026, 1, 1))
        let b = Goal(name: "b", targetMinor: 1, priority: 5, createdAt: date(2026, 1, 2))
        XCTAssertEqual(engine.prioritized([b, a]).map(\.id), [a.id, b.id])   // earlier createdAt first
    }

    // MARK: - #18 Milestone moment (once per milestone)

    func testReachedAndPendingMilestone() {
        var goal = Goal(name: "M", targetMinor: 100_000)
        goal.entries = [GoalEntry(amountMinor: 60_000)]   // 60%
        XCTAssertEqual(engine.reachedMilestone(goal), 50)
        XCTAssertEqual(engine.pendingMilestone(goal), 50)

        goal.lastCelebratedMilestone = 50
        XCTAssertNil(engine.pendingMilestone(goal))   // already celebrated → silent

        goal.entries.append(GoalEntry(amountMinor: 40_000))   // 100%
        XCTAssertEqual(engine.reachedMilestone(goal), 100)
        XCTAssertEqual(engine.pendingMilestone(goal), 100)
    }

    // MARK: - #19 What-if simulator

    func testProjectCeilingDivisionAndDate() {
        var goal = Goal(name: "W", targetMinor: 100_000)
        goal.entries = [GoalEntry(amountMinor: 25_000)]   // remaining 75.000
        // Save 30.000/month → 75.000 / 30.000 = 2.5 → ceil → 3 months.
        let p = engine.project(goal: goal, savingPerPeriodMinor: 30_000, cadence: .monthly, now: date(2026, 1, 1))
        XCTAssertEqual(p.periodsToTarget, 3)
        XCTAssertEqual(p.projectedDate, cal.date(byAdding: .month, value: 3, to: date(2026, 1, 1)))
    }

    func testProjectUnreachableWhenZeroPerPeriod() {
        let goal = Goal(name: "U", targetMinor: 100_000)
        let p = engine.project(goal: goal, savingPerPeriodMinor: 0, cadence: .weekly, now: Date())
        XCTAssertNil(p.periodsToTarget)
        XCTAssertNil(p.projectedDate)
    }

    func testProjectAlreadyMet() {
        var goal = Goal(name: "Met", targetMinor: 10_000)
        goal.entries = [GoalEntry(amountMinor: 10_000)]
        let p = engine.project(goal: goal, savingPerPeriodMinor: 5_000, cadence: .monthly, now: Date())
        XCTAssertEqual(p.periodsToTarget, 0)
        XCTAssertNil(p.projectedDate)
    }

    // MARK: - Aggregate progress

    func testTotalProgressPerCurrencyExcludesArchived() {
        var g1 = Goal(name: "1", targetMinor: 100_000)
        g1.entries = [GoalEntry(amountMinor: 25_000)]
        var g2 = Goal(name: "2", targetMinor: 100_000)
        g2.entries = [GoalEntry(amountMinor: 75_000)]
        var archived = Goal(name: "3", targetMinor: 100_000); archived.isArchived = true
        let total = engine.totalProgress(goals: [g1, g2, archived], currency: .omr)
        XCTAssertEqual(total.saved.amountMinor, 100_000)
        XCTAssertEqual(total.target.amountMinor, 200_000)
        XCTAssertEqual(total.fraction, 0.5, accuracy: 0.0001)
    }

    // MARK: - Codable backward-compat

    func testGoalDecodesWithMissingOptionalFields() throws {
        // A minimal JSON missing kind/currency/entries/priority etc. must still decode (additive-optional).
        let json = """
        {"id":"\(UUID().uuidString)","name":"Legacy","targetMinor":50000,"createdAt":0}
        """.data(using: .utf8)!
        let goal = try JSONDecoder().decode(Goal.self, from: json)
        XCTAssertEqual(goal.kind, .savings)
        XCTAssertEqual(goal.currency, .omr)
        XCTAssertEqual(goal.targetMinor, 50_000)
        XCTAssertEqual(goal.priority, Goal.defaultPriority)
        XCTAssertTrue(goal.entries.isEmpty)
    }
}
