// Pure, deterministic logic for Category 2 (Goals, savings & envelopes).
//
// Mirrors `ReportingService`: a stateless `Sendable` struct, integer minor units throughout, and the
// shared Gregorian/Asia-Muscat `reportCalendar` for every date boundary so cadence math agrees with the
// rest of the app. No AI, no network, no Apple-UI types — so it is callable from the UI and trivially
// testable, and the free tier ships all of it.
//
// Covers: #14 emergency-fund target, #15 round-up tracking, #16 goal auto-fund rule, #17 multi-goal
// prioritization, #18 milestone moment, #19 what-if-I-saved-X simulator.
import Foundation

public struct GoalEngine: Sendable {

    public init() {}

    /// All goal date math uses the same calendar as reports, so a cadence boundary near month-end
    /// doesn't shift when the device travels zones (ACC-22). Gregorian, Asia/Muscat, week starts Saturday.
    public static var calendar: Calendar { ReportingService.reportCalendar }

    // MARK: - #14 Emergency-fund target

    /// The recommended emergency-fund target in minor units: `months` × average **monthly spend**.
    ///
    /// Average monthly spend is derived deterministically from the user's own debit history via
    /// `ReportingService.report(period: .monthly)` — its active-bucket average (ACC-27), so quiet months
    /// don't deflate the figure. One currency only (no implicit FX). Returns zero when there's no spend
    /// to base it on, so the UI can prompt for a manual target instead.
    public func emergencyFundTarget(
        months: Int,
        currency: Currency,
        transactions: [Transaction],
        reporting: ReportingService = ReportingService()
    ) -> Money {
        let safeMonths = max(0, months)
        let monthly = reporting.report(period: .monthly, currency: currency, transactions: transactions).average
        let (target, overflow) = monthly.amountMinor.multipliedReportingOverflow(by: Int64(safeMonths))
        // On overflow, return zero (prompt for a manual target) rather than an absurd
        // `Int64.max` figure that would poison progress rings, pacing, and projections.
        return Money(amountMinor: overflow ? 0 : target, currency: currency)
    }

    // MARK: - #15 Round-up tracking

    /// The round-up for a single debit: the gap between the spent amount and the next whole **major**
    /// unit (e.g. OMR 6.325 → round up by 0.675 to 7.000). Honors the currency's true scale, so an OMR
    /// round-up is computed against 1000 baisa, never an assumed 100.
    ///
    /// A purchase already on a whole major unit yields zero (no phantom 1.000 round-up). Returns minor
    /// units; the caller decides whether to record it as a `GoalEntry`.
    public func roundUpMinor(forSpendMinor spendMinor: Int64, currency: Currency) -> Int64 {
        let per = currency.minorUnitsPerMajor
        guard per > 1, spendMinor > 0 else { return 0 }
        let remainder = spendMinor % per
        return remainder == 0 ? 0 : per - remainder
    }

    /// Total round-up to sweep into a goal from a batch of debit transactions in `currency` — sums each
    /// transaction's individual round-up. Only debits in the matching currency participate (no FX).
    public func roundUpSweepMinor(transactions: [Transaction], currency: Currency) -> Int64 {
        transactions
            .filter { ReportingService.movement($0) == .spend && $0.amount.currency == currency }
            .reduce(Int64(0)) { $0 + roundUpMinor(forSpendMinor: $1.amount.amountMinor, currency: currency) }
    }

    // MARK: - #16 Goal auto-fund rule (deterministic)

    /// The contribution an auto-fund rule owes as of `now`, in minor units — `0` when nothing is due.
    ///
    /// Deterministic and idempotent: a rule funds **once per elapsed cadence period**. With no
    /// `lastFundedAt` it is due immediately (the first contribution). Otherwise it's due once the cadence
    /// boundary after `lastFundedAt` has passed. It never compounds missed periods into a lump sum — one
    /// period due means one period's `amountMinor` — so a long-idle rule proposes a single, predictable
    /// contribution the user confirms, not a surprise backlog.
    public func dueContributionMinor(
        for rule: GoalAutoFundRule,
        now: Date,
        calendar: Calendar = GoalEngine.calendar
    ) -> Int64 {
        guard rule.amountMinor > 0 else { return 0 }
        guard let last = rule.lastFundedAt else { return rule.amountMinor }   // first run → due now
        guard let nextDue = calendar.date(byAdding: rule.cadence.component, value: 1, to: last) else {
            return 0
        }
        return now >= nextDue ? rule.amountMinor : 0
    }

    /// Whether the rule has a contribution due as of `now`.
    public func isAutoFundDue(for rule: GoalAutoFundRule, now: Date,
                              calendar: Calendar = GoalEngine.calendar) -> Bool {
        dueContributionMinor(for: rule, now: now, calendar: calendar) > 0
    }

    // MARK: - #17 Multi-goal prioritization

    /// One goal's slice of a fixed funding budget, after prioritization.
    public struct FundingAllocation: Hashable, Sendable, Identifiable {
        public let goalId: UUID
        public let allocatedMinor: Int64
        public var id: UUID { goalId }
        public init(goalId: UUID, allocatedMinor: Int64) {
            self.goalId = goalId
            self.allocatedMinor = allocatedMinor
        }
        public func allocated(in currency: Currency) -> Money {
            Money(amountMinor: allocatedMinor, currency: currency)
        }
    }

    /// Split a fixed `budgetMinor` across goals **in priority order**, each goal taking only what it
    /// still needs (`remainingMinor`) before the next goal gets anything (waterfall). Deterministic:
    /// goals are ordered by `priority` ascending, then `createdAt`, then `id` — so equal priorities never
    /// reorder between runs. Only active, same-currency, not-yet-complete goals participate (no FX).
    /// Leftover budget after every goal is satisfied is simply not allocated.
    public func allocate(
        budgetMinor: Int64,
        goals: [Goal],
        currency: Currency
    ) -> [FundingAllocation] {
        let ordered = prioritized(goals).filter {
            $0.currency == currency && !$0.isArchived && $0.remainingMinor > 0
        }
        var remainingBudget = max(0, budgetMinor)
        var result: [FundingAllocation] = []
        for goal in ordered {
            guard remainingBudget > 0 else {
                result.append(FundingAllocation(goalId: goal.id, allocatedMinor: 0))
                continue
            }
            let take = min(remainingBudget, goal.remainingMinor)
            result.append(FundingAllocation(goalId: goal.id, allocatedMinor: take))
            remainingBudget -= take
        }
        return result
    }

    /// Active goals in deterministic funding order (priority ↑, createdAt ↑, id ↑).
    public func prioritized(_ goals: [Goal]) -> [Goal] {
        goals.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    // MARK: - #18 Goal milestone moment

    /// The milestone percentages a goal celebrates as it fills. 100 included so completion is a moment.
    public static let milestones: [Int] = [25, 50, 75, 100]

    /// The highest milestone the goal has reached (0 if below the first), e.g. 50 at 60% progress.
    public func reachedMilestone(_ goal: Goal) -> Int {
        let pct = Int((goal.progress * 100).rounded(.down))
        return GoalEngine.milestones.filter { pct >= $0 }.max() ?? 0
    }

    /// A milestone "moment" to celebrate **once** — the newly reached milestone that is higher than the
    /// one the goal last celebrated (`lastCelebratedMilestone`), or `nil` if nothing new was crossed.
    /// The caller shows the celebration then advances `lastCelebratedMilestone` so it fires once per
    /// milestone, not on every recompute.
    public func pendingMilestone(_ goal: Goal) -> Int? {
        let reached = reachedMilestone(goal)
        return reached > goal.lastCelebratedMilestone ? reached : nil
    }

    // MARK: - #19 What-if-I-saved-X simulator (Advanced)

    /// The projection of saving a fixed amount per period into a goal.
    public struct SavingProjection: Hashable, Sendable {
        public let currency: Currency
        /// Whole periods needed to reach the target from the current balance. `0` if already met;
        /// `nil` if the per-period amount is ≤ 0 (the goal would never be reached).
        public let periodsToTarget: Int?
        /// The projected completion date (period start + N periods), or `nil` when unreachable / already met.
        public let projectedDate: Date?
        /// The per-period contribution this projection assumed, in minor units.
        public let perPeriodMinor: Int64
        public let cadence: GoalAutoFundRule.Cadence

        public func perPeriod(in currency: Currency) -> Money {
            Money(amountMinor: perPeriodMinor, currency: currency)
        }
    }

    /// "If I saved X every week/month, when do I finish?" — pure projection over the goal's *remaining*
    /// amount. Deterministic ceiling division on minor units (no floating money), then walks the shared
    /// calendar forward that many cadence periods from `now`. `perPeriodMinor ≤ 0` ⇒ unreachable
    /// (`periodsToTarget == nil`). An already-met goal returns `0` periods and a `nil` date (nothing to do).
    public func project(
        goal: Goal,
        savingPerPeriodMinor: Int64,
        cadence: GoalAutoFundRule.Cadence,
        now: Date = Date(),
        calendar: Calendar = GoalEngine.calendar
    ) -> SavingProjection {
        let remaining = goal.remainingMinor
        if remaining <= 0 {
            return SavingProjection(currency: goal.currency, periodsToTarget: 0, projectedDate: nil,
                                    perPeriodMinor: savingPerPeriodMinor, cadence: cadence)
        }
        guard savingPerPeriodMinor > 0 else {
            return SavingProjection(currency: goal.currency, periodsToTarget: nil, projectedDate: nil,
                                    perPeriodMinor: savingPerPeriodMinor, cadence: cadence)
        }
        // Ceiling division: the last partial period still counts as a whole period to *reach* the target.
        let periods = Int((remaining + savingPerPeriodMinor - 1) / savingPerPeriodMinor)
        let date = calendar.date(byAdding: cadence.component, value: periods, to: now)
        return SavingProjection(currency: goal.currency, periodsToTarget: periods, projectedDate: date,
                                perPeriodMinor: savingPerPeriodMinor, cadence: cadence)
    }

    // MARK: - Aggregate progress (UI summary)

    /// Combined progress across goals **of one currency** (no implicit FX): total saved / total target.
    /// Archived goals are excluded. Returns zeros when there are no matching goals.
    public func totalProgress(goals: [Goal], currency: Currency) -> (saved: Money, target: Money, fraction: Double) {
        let active = goals.filter { $0.currency == currency && !$0.isArchived }
        let saved = active.reduce(Int64(0)) { $0 + $1.savedMinor }
        let target = active.reduce(Int64(0)) { $0 + $1.targetMinor }
        let fraction = target > 0 ? min(1, Double(saved) / Double(target)) : 0
        return (Money(amountMinor: saved, currency: currency),
                Money(amountMinor: target, currency: currency),
                fraction)
    }

    // MARK: - NF-057 Required-pace indicator ("am I on track?")

    /// On-track status relative to a goal's `targetDate`.
    public enum PaceStatus: String, Hashable, Sendable {
        /// No deadline set, or the goal is already met / has nothing left to fund.
        case noDeadline
        /// A deadline exists but it's already in the past with the goal unmet — pace is undefined.
        case overdue
        /// On or ahead of the pace required to finish by the deadline.
        case onTrack
        /// Behind the required pace — finishing on time needs more per period than implied so far.
        case behind
    }

    /// The inverse of `project` (#19): given a goal's `targetDate`, the *required* contribution per
    /// cadence period to finish exactly on time — answering "am I on track?" instead of "when do I finish?".
    public struct RequiredPace: Hashable, Sendable {
        public let currency: Currency
        public let cadence: GoalAutoFundRule.Cadence
        /// Whole cadence periods remaining between `now` and the deadline (≥ 0). `0` once the deadline
        /// is here/past — see `status` for `overdue`.
        public let periodsRemaining: Int
        /// Required contribution **per period**, in minor units, to close `remainingMinor` over the
        /// periods remaining. `0` when there's nothing left to fund. When `periodsRemaining == 0` but
        /// money is still owed, this is the full `remainingMinor` (it's all due now).
        public let requiredPerPeriodMinor: Int64
        /// Minor units still needed at `now` (the goal's `remainingMinor`).
        public let remainingMinor: Int64
        public let status: PaceStatus

        public func requiredPerPeriod(in currency: Currency) -> Money {
            Money(amountMinor: requiredPerPeriodMinor, currency: currency)
        }
    }

    /// Compute the required per-period pace to hit `goal.targetDate`. Deterministic ceiling division on
    /// minor units over the whole cadence periods between `now` and the deadline (shared calendar).
    ///
    /// - `noDeadline`  when the goal has no `targetDate`, is already met, or owes nothing.
    /// - `overdue`     when the deadline is on/before `now` but money is still owed (pace is undefined;
    ///                 `requiredPerPeriodMinor` carries the full remaining as "all due now").
    /// - otherwise the required per-period amount is returned; `status` is `onTrack`/`behind` only when
    ///   an `achievedPerPeriodMinor` baseline is supplied (what the user is *currently* contributing).
    public func requiredPace(
        for goal: Goal,
        cadence: GoalAutoFundRule.Cadence,
        achievedPerPeriodMinor: Int64? = nil,
        now: Date = Date(),
        calendar: Calendar = GoalEngine.calendar
    ) -> RequiredPace {
        let remaining = goal.remainingMinor
        guard let deadline = goal.targetDate, remaining > 0 else {
            return RequiredPace(currency: goal.currency, cadence: cadence, periodsRemaining: 0,
                                requiredPerPeriodMinor: 0, remainingMinor: remaining, status: .noDeadline)
        }
        // Cadence periods from now to the deadline, counting the trailing partial period the user can
        // still contribute in (ceiling of days / period-length) rather than truncating to whole periods.
        let dayComps = calendar.dateComponents([.day], from: now, to: deadline)
        let daysRemaining = max(0, dayComps.day ?? 0)
        let periodDays = cadence.component == .weekOfYear ? 7 : 30
        let periods = (daysRemaining + periodDays - 1) / periodDays

        if deadline <= now || periods == 0 {
            // Deadline here/past with money owed → it's all due now; pace is undefined going forward.
            return RequiredPace(currency: goal.currency, cadence: cadence, periodsRemaining: 0,
                                requiredPerPeriodMinor: remaining, remainingMinor: remaining,
                                status: deadline <= now ? .overdue : .behind)
        }

        // Ceiling division so the last partial shortfall still rounds up into a full per-period ask.
        let required = (remaining + Int64(periods) - 1) / Int64(periods)
        let status: PaceStatus
        if let achieved = achievedPerPeriodMinor {
            status = achieved >= required ? .onTrack : .behind
        } else {
            status = .onTrack   // no baseline supplied → report the requirement without a verdict
        }
        return RequiredPace(currency: goal.currency, cadence: cadence, periodsRemaining: periods,
                            requiredPerPeriodMinor: required, remainingMinor: remaining, status: status)
    }

    /// Convenience: is the goal behind the pace it needs to hit its deadline, given what the user is
    /// currently saving per period? `false` when there's no deadline or nothing left to fund.
    public func isBehindPace(
        for goal: Goal,
        cadence: GoalAutoFundRule.Cadence,
        achievedPerPeriodMinor: Int64,
        now: Date = Date(),
        calendar: Calendar = GoalEngine.calendar
    ) -> Bool {
        let pace = requiredPace(for: goal, cadence: cadence,
                                achievedPerPeriodMinor: achievedPerPeriodMinor, now: now, calendar: calendar)
        return pace.status == .behind || pace.status == .overdue
    }

    // MARK: - NF-075 Goals-progress report + savings-velocity

    /// One goal's row in the consolidated goals report.
    public struct GoalProgressRow: Hashable, Sendable, Identifiable {
        public let goalId: UUID
        public let name: String
        public let savedMinor: Int64
        public let targetMinor: Int64
        public let remainingMinor: Int64
        public let fraction: Double
        /// Projected completion date at the goal's own auto-fund pace, or `nil` if no rule / unreachable.
        public let projectedDate: Date?
        public var id: UUID { goalId }
    }

    /// The whole goals dashboard for one currency: per-goal rows in projected-completion order, the
    /// combined saved/target, monthly savings velocity, and "saved this year toward goals".
    public struct GoalsReport: Hashable, Sendable {
        public let currency: Currency
        /// Rows sorted by projected completion (soonest first; goals with no projection sort last).
        public let rows: [GoalProgressRow]
        public let totalSavedMinor: Int64
        public let totalTargetMinor: Int64
        public let totalFraction: Double
        /// Net contributions toward goals over the trailing window, divided by months in it — the user's
        /// recent monthly savings velocity in minor units.
        public let monthlyVelocityMinor: Int64
        /// Net contributions toward goals since the start of the current calendar year, in minor units.
        public let savedThisYearMinor: Int64

        public func totalSaved(in currency: Currency) -> Money { Money(amountMinor: totalSavedMinor, currency: currency) }
        public func totalTarget(in currency: Currency) -> Money { Money(amountMinor: totalTargetMinor, currency: currency) }
        public func monthlyVelocity(in currency: Currency) -> Money { Money(amountMinor: monthlyVelocityMinor, currency: currency) }
        public func savedThisYear(in currency: Currency) -> Money { Money(amountMinor: savedThisYearMinor, currency: currency) }
    }

    /// Build the consolidated goals report for a single currency (no implicit FX). Archived goals are
    /// excluded. Each goal's projection uses its own auto-fund rule, so "completion order" reflects how
    /// the user is actually funding. `velocityWindowMonths` (default 3) sets the trailing window for
    /// monthly savings velocity; entries inside it are summed and averaged per month.
    public func goalsReport(
        goals: [Goal],
        currency: Currency,
        velocityWindowMonths: Int = 3,
        now: Date = Date(),
        calendar: Calendar = GoalEngine.calendar
    ) -> GoalsReport {
        let active = goals.filter { $0.currency == currency && !$0.isArchived }

        let rows: [GoalProgressRow] = active.map { goal in
            var projected: Date? = nil
            if let rule = goal.autoFund, rule.amountMinor > 0 {
                projected = project(goal: goal, savingPerPeriodMinor: rule.amountMinor,
                                    cadence: rule.cadence, now: now, calendar: calendar).projectedDate
            }
            return GoalProgressRow(
                goalId: goal.id, name: goal.name, savedMinor: goal.savedMinor,
                targetMinor: goal.targetMinor, remainingMinor: goal.remainingMinor,
                fraction: goal.progress, projectedDate: projected)
        }
        // Soonest projected completion first; rows without a projection sort last, then by name/id stably.
        let sortedRows = rows.sorted { lhs, rhs in
            switch (lhs.projectedDate, rhs.projectedDate) {
            case let (l?, r?) where l != r: return l < r
            case (.some, .none): return true
            case (.none, .some): return false
            default:
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.goalId.uuidString < rhs.goalId.uuidString
            }
        }

        let totalSaved = active.reduce(Int64(0)) { $0 + $1.savedMinor }
        let totalTarget = active.reduce(Int64(0)) { $0 + $1.targetMinor }
        let totalFraction = totalTarget > 0 ? min(1, Double(totalSaved) / Double(totalTarget)) : 0

        // Savings velocity: net contributions in the trailing window / months.
        let windowMonths = max(1, velocityWindowMonths)
        let windowStart = calendar.date(byAdding: .month, value: -windowMonths, to: now) ?? now
        let windowNet = active.reduce(Int64(0)) { acc, goal in
            acc + goal.entries.filter { $0.date >= windowStart && $0.date <= now }
                              .reduce(Int64(0)) { $0 + $1.amountMinor }
        }
        let monthlyVelocity = windowNet / Int64(windowMonths)

        // Saved this (calendar) year toward goals.
        let yearStart = calendar.date(from: calendar.dateComponents([.year], from: now)) ?? now
        let savedThisYear = active.reduce(Int64(0)) { acc, goal in
            acc + goal.entries.filter { $0.date >= yearStart && $0.date <= now }
                              .reduce(Int64(0)) { $0 + $1.amountMinor }
        }

        return GoalsReport(
            currency: currency, rows: sortedRows,
            totalSavedMinor: totalSaved, totalTargetMinor: totalTarget, totalFraction: totalFraction,
            monthlyVelocityMinor: monthlyVelocity, savedThisYearMinor: savedThisYear)
    }

    /// Home-card line for NF-075: at the user's current per-period pace, how many whole cadence periods
    /// *sooner* the goal would finish vs. its own auto-fund rule. Positive = faster than the rule;
    /// `nil` when either projection is unreachable or there's no rule to compare against.
    public func periodsSooner(
        for goal: Goal,
        atPerPeriodMinor proposedPerPeriodMinor: Int64,
        now: Date = Date(),
        calendar: Calendar = GoalEngine.calendar
    ) -> Int? {
        guard let rule = goal.autoFund, rule.amountMinor > 0 else { return nil }
        let base = project(goal: goal, savingPerPeriodMinor: rule.amountMinor,
                           cadence: rule.cadence, now: now, calendar: calendar)
        let proposed = project(goal: goal, savingPerPeriodMinor: proposedPerPeriodMinor,
                               cadence: rule.cadence, now: now, calendar: calendar)
        guard let basePeriods = base.periodsToTarget, let propPeriods = proposed.periodsToTarget else { return nil }
        return basePeriods - propPeriods
    }
}
