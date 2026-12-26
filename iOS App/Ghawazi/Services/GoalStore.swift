// On-device persistence for Category 2 goals (savings goals, sinking funds/envelopes, emergency funds).
//
// Mirrors `CustomTemplateStore`/`DashboardLayoutStore`: a @MainActor ObservableObject over
// UserDefaults+JSON, with a `nonisolated` static loader for any background/off-main caller. Everything
// stays on device — goals never leave the phone here. A corrupt/missing decode reconciles to an empty
// list so the app never crashes on bad data.
import Foundation

@MainActor
public final class GoalStore: ObservableObject {

    @Published public private(set) var goals: [Goal]

    private var slot: DefaultsJSON.Slot<[Goal]>
    nonisolated static let storageKey = "ghawazi.goals"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.goals = slot.value ?? []
    }

    // MARK: - Goal CRUD

    /// Insert a new goal or replace an existing one with the same id. Newest first.
    @discardableResult
    public func upsert(_ goal: Goal) -> Bool {
        var next = goals
        if let idx = next.firstIndex(where: { $0.id == goal.id }) {
            next[idx] = goal
        } else {
            next.insert(goal, at: 0)
        }
        return persist(next)
    }

    @discardableResult
    public func remove(_ goal: Goal) -> Bool {
        var next = goals
        next.removeAll { $0.id == goal.id }
        return persist(next)
    }

    @discardableResult
    public func setArchived(_ goal: Goal, archived: Bool) -> Bool {
        var next = goals
        guard let idx = next.firstIndex(where: { $0.id == goal.id }) else { return false }
        next[idx].isArchived = archived
        return persist(next)
    }

    @discardableResult
    public func removeAll() -> Bool {
        return persist([])
    }

    // MARK: - DATA-001 durability adapter

    func requireCurrent() throws {
        try slot.requireCurrent()
    }

    public func exportPayload() throws -> Data {
        try requireCurrent()
        let values = goals.sorted { $0.id.uuidString < $1.id.uuidString }
        return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<[Goal]>
        do {
            decoded = try DefaultsJSON.decodePayload([Goal].self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.goals)
        }
        guard decoded.recordCount == decoded.value.count else {
            throw DurabilityArchiveError.invalidPayload(.goals)
        }
        try Self.validate(decoded.value)
    }

    nonisolated private static func validate(_ values: [Goal]) throws {
        try DurabilityPayloadCoder.requireUnique(values.map(\.id), domain: .goals)
        for goal in values {
            try DurabilityPayloadCoder.requireUnique(goal.entries.map(\.id), domain: .goals)
            // The model sums entries in order and releaseFunds negates that sum.
            var balance: Int64 = 0
            for entry in goal.entries {
                let (sum, overflow) = balance.addingReportingOverflow(entry.amountMinor)
                guard !overflow, sum != .min else { throw DurabilityArchiveError.invalidPayload(.goals) }
                balance = sum
            }
        }
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        let next = try DefaultsJSON.decodePayload([Goal].self, from: payload).value
        try slot.replace(next)
        goals = next
    }

    // MARK: - Entries (contributions / withdrawals / round-ups / auto-fund)

    /// Use the source debit ID as the round-up entry ID. Confirming the same
    /// snapshot twice (even after reopening or choosing another goal) cannot sweep it again.
    func pendingRoundUps(for currency: Currency, transactions: [Transaction]) -> [GoalEntry] {
        let engine = GoalEngine()
        var used = Set(goals.flatMap { $0.entries.map(\.id) })
        return transactions.compactMap { tx in
            guard tx.amount.currency == currency, ReportingService.movement(tx) == .spend,
                  used.insert(tx.id).inserted else { return nil }
            let minor = engine.roundUpMinor(forSpendMinor: tx.amount.amountMinor, currency: currency)
            guard minor > 0 else { return nil }
            return GoalEntry(id: tx.id, amountMinor: minor, isRoundUp: true)
        }
    }

    func sweepRoundUps(for id: UUID, transactions: [Transaction]) -> Goal? {
        guard var goal = goals.first(where: { $0.id == id }) else { return nil }
        let pending = pendingRoundUps(for: goal.currency, transactions: transactions)
        guard !pending.isEmpty else { return nil }
        goal.entries.append(contentsOf: pending)
        return upsert(goal) ? goal : nil
    }

    /// Append a contribution or withdrawal to a goal and persist. Returns the updated goal (or `nil` if
    /// the goal id is unknown) so the caller can immediately evaluate a milestone moment, etc.
    @discardableResult
    public func addEntry(_ entry: GoalEntry, to goalId: UUID) -> Goal? {
        var next = goals
        guard let idx = next.firstIndex(where: { $0.id == goalId }) else { return nil }
        next[idx].entries.append(entry)
        guard persist(next) else { return nil }
        return next[idx]
    }

    @discardableResult
    public func removeEntry(_ entryId: UUID, from goalId: UUID) -> Bool {
        var next = goals
        guard let idx = next.firstIndex(where: { $0.id == goalId }) else { return false }
        next[idx].entries.removeAll { $0.id == entryId }
        return persist(next)
    }

    // MARK: - Auto-fund (#16) + milestone (#18) bookkeeping

    /// Confirm an auto-fund rule's due contribution: record the entry and advance the schedule anchor
    /// so the rule won't propose again until the next cadence period. No-op if the goal has no rule.
    ///
    /// FIN-10: the anchor is stamped to the *cadence boundary* (`previous lastFundedAt + one period`),
    /// not the confirm instant. Stamping `now` would let a late confirm (monthly rule due on the 1st,
    /// confirmed on the 5th) drift the anchor forward every period — a "monthly" rule then fires ~11×
    /// a year and wanders off the salary date. On the first run (`lastFundedAt == nil`) there is no prior
    /// boundary, so `now` establishes the anchor. Advancing by exactly one period matches
    /// `GoalEngine.dueContributionMinor` (one period due → one period funded); a long-idle rule stays
    /// re-armed and catches up one period per confirmation rather than drifting.
    @discardableResult
    public func confirmAutoFund(goalId: UUID, now: Date = Date()) -> Bool {
        var next = goals
        guard let idx = next.firstIndex(where: { $0.id == goalId }),
              var rule = next[idx].autoFund else { return false }
        let entry = GoalEntry(amountMinor: rule.amountMinor, date: now, isAutoFund: true)
        next[idx].entries.append(entry)
        if let last = rule.lastFundedAt {
            // Advance to the boundary that came due, keeping the schedule fixed to its original anchor.
            rule.lastFundedAt = GoalEngine.calendar
                .date(byAdding: rule.cadence.component, value: 1, to: last) ?? now
        } else {
            rule.lastFundedAt = now   // first run establishes the anchor
        }
        next[idx].autoFund = rule
        return persist(next)
    }

    /// Record that a milestone moment was shown, so it won't fire again for the same milestone (#18).
    @discardableResult
    public func markMilestoneCelebrated(goalId: UUID, milestone: Int) -> Bool {
        var next = goals
        guard let idx = next.firstIndex(where: { $0.id == goalId }) else { return false }
        next[idx].lastCelebratedMilestone = max(next[idx].lastCelebratedMilestone, milestone)
        return persist(next)
    }

    // MARK: - Priority (#17)

    @discardableResult
    public func setPriority(_ priority: Int, for goalId: UUID) -> Bool {
        var next = goals
        guard let idx = next.firstIndex(where: { $0.id == goalId }) else { return false }
        next[idx].priority = priority
        return persist(next)
    }

    // MARK: - NF-061 Retire-a-goal-into-account (release funds on completion)

    /// The outcome of releasing a completed goal's funds, returned so the caller can surface a
    /// confirmation (and, if the goal is bound to an account, optionally post a matching reconcile —
    /// that account-side posting lives outside this side-ledger and is not done here).
    public struct GoalRelease: Hashable, Sendable {
        public let goalId: UUID
        /// The saved total that is being released, as it stood at release time (integer minor units).
        public let releasedMinor: Int64
        public let currency: Currency
        public let releasedAt: Date
        public var released: Money { Money(amountMinor: releasedMinor, currency: currency) }
    }

    /// Retire a completed (or any) goal by "releasing" its accumulated funds: archives the goal so it
    /// leaves the active list, and — when `zeroLedger` is true — appends a single closing withdrawal that
    /// drives `savedMinor` back to zero, so reports stop counting the money as still set aside (it's now
    /// "available again"). Returns a `GoalRelease` describing the freed amount, or `nil` if the goal id is
    /// unknown. Deterministic, offline-first, integer-minor — no money actually moves; the account-side
    /// posting (NF-056 binding) is the caller's responsibility.
    @discardableResult
    public func releaseFunds(goalId: UUID, zeroLedger: Bool = true, now: Date = Date()) -> GoalRelease? {
        var next = goals
        guard let idx = next.firstIndex(where: { $0.id == goalId }) else { return nil }
        let releasedMinor = next[idx].savedMinor
        let currency = next[idx].currency
        // The reported `releasedMinor` is the (floored-at-zero) saved total the user sees, but the closing
        // entry must negate the *raw* running total — otherwise a goal whose raw sum differs from
        // `savedMinor` (withdrawals pushed it net-negative, so `savedMinor` floors to 0, or later entries
        // make raw ≠ floored) is left with a residual in the raw ledger that report sums still count.
        let rawSumMinor = next[idx].entries.reduce(Int64(0)) { $0 + $1.amountMinor }
        if zeroLedger && rawSumMinor != 0 {
            // Closing entry exactly negates the raw running balance so the ledger truly nets to zero
            // without mutating history. Idempotent in effect: a second call releases 0 (already drained).
            let closing = GoalEntry(
                amountMinor: -rawSumMinor,
                date: now,
                note: String(localized: "goal.release.note")
            )
            next[idx].entries.append(closing)
        }
        next[idx].isArchived = true
        guard persist(next) else { return nil }
        return GoalRelease(goalId: goalId, releasedMinor: releasedMinor, currency: currency, releasedAt: now)
    }

    /// `true` when a goal is in a releasable state — complete and not yet archived — so the UI can show
    /// the one-tap "release these funds" affordance only when it makes sense.
    public func isReleasable(goalId: UUID) -> Bool {
        guard let goal = goals.first(where: { $0.id == goalId }) else { return false }
        return goal.isComplete && !goal.isArchived
    }

    // MARK: - NF-069 Goal restore-revalidation (correctness after iCloud/backup restore)

    /// Outcome of a restore revalidation pass, so a caller can log/surface what was corrected.
    public struct RestoreRevalidation: Hashable, Sendable {
        /// Goal ids whose `autoFund.lastFundedAt` was clamped back from a future timestamp.
        public var clampedAutoFundGoalIds: [UUID] = []
        /// Goal ids whose `lastCelebratedMilestone` was lowered to the milestone actually reached.
        public var correctedMilestoneGoalIds: [UUID] = []
        /// Goal ids that had at least one future-dated ledger entry clamped to the restore clock.
        public var clampedEntryGoalIds: [UUID] = []
        public var changedAnything: Bool {
            !clampedAutoFundGoalIds.isEmpty || !correctedMilestoneGoalIds.isEmpty || !clampedEntryGoalIds.isEmpty
        }
    }

    /// Revalidate auto-fund timing and milestone state against a trusted clock after a restore, so a
    /// restored backup can never re-fire a past auto-fund or replay a stale milestone moment.
    ///
    /// Restore is upsert-by-id, which means a snapshot taken at time T can land on a device whose clock
    /// is at `now`. Three deterministic, idempotent corrections:
    ///  1. **Auto-fund**: a `lastFundedAt` in the *future* relative to `now` is impossible and would make
    ///     `dueContributionMinor` think the next period hasn't elapsed yet — or worse, re-arm a rule that
    ///     already funded. Clamp it down to `now` so the rule resumes from a real point in time.
    ///  2. **Entries**: a future-dated ledger entry (e.g. an auto-fund stamped ahead of the clock) is
    ///     clamped to `now` so pacing/progress math reflects a coherent timeline.
    ///  3. **Milestone**: `lastCelebratedMilestone` is lowered to the highest milestone actually reached
    ///     by `savedMinor`, so a snapshot can't suppress a celebration the user never saw — but it is
    ///     never *raised*, so a legitimately-dismissed milestone stays dismissed.
    ///
    /// Pure clamping (never advances a clock forward), so running it twice changes nothing the second
    /// time. Pass the device's current time as `now`.
    @discardableResult
    public func revalidateAfterRestore(now: Date = Date()) -> RestoreRevalidation {
        var next = goals
        var result = RestoreRevalidation()
        for idx in next.indices {
            // 1. Auto-fund lastFundedAt can't be in the future.
            if var rule = next[idx].autoFund, let last = rule.lastFundedAt, last > now {
                rule.lastFundedAt = now
                next[idx].autoFund = rule
                result.clampedAutoFundGoalIds.append(next[idx].id)
            }
            // 2. Future-dated entries → clamp date to the restore clock.
            var clampedAnEntry = false
            for eIdx in next[idx].entries.indices where next[idx].entries[eIdx].date > now {
                next[idx].entries[eIdx].date = now
                clampedAnEntry = true
            }
            if clampedAnEntry { result.clampedEntryGoalIds.append(next[idx].id) }
            // 3. Milestone may only be lowered to the actually-reached milestone, never raised.
            let reached = Self.reachedMilestone(progress: next[idx].progress)
            if next[idx].lastCelebratedMilestone > reached {
                next[idx].lastCelebratedMilestone = reached
                result.correctedMilestoneGoalIds.append(next[idx].id)
            }
        }
        if result.changedAnything && !persist(next) { return RestoreRevalidation() }
        return result
    }

    /// Highest 25%-step milestone (0/25/50/75/100) actually reached for a given fractional progress.
    /// Matches the milestone celebration cadence (#18) without depending on its UI.
    nonisolated static func reachedMilestone(progress: Double) -> Int {
        let pct = Int((max(0, min(1, progress)) * 100).rounded(.down))
        switch pct {
        case 100...: return 100
        case 75...:  return 75
        case 50...:  return 50
        case 25...:  return 25
        default:     return 0
        }
    }

    // MARK: - Persistence

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[Goal]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: validate)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        goals = slot.value ?? []
        return true
    }

    @discardableResult
    private func persist(_ next: [Goal]) -> Bool {
        guard slot.save(next) else { return false }
        goals = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [Goal] {
        open(defaults).value ?? []
    }
}
