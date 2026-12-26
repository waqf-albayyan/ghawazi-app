// Savings goals, sinking funds/envelopes, and emergency-fund targets — the on-device "Goals" domain.
//
// Category 2 (Goals, savings & envelopes). One value type covers all three shapes because they share
// the same arithmetic — a target amount and an accumulated amount, both in **integer minor units** of
// one currency (OMR is 3-decimal, never assume 2). Money never floats; presentation converts.
//
// Everything here is pure, `Sendable`, and offline-first. There is no AI in this subsystem — progress,
// auto-funding, prioritization, round-ups, milestones, and the what-if simulator are all deterministic,
// so the free tier ships the full tracking surface (the what-if *simulator screen* is the only
// Advanced-gated piece, and even it is pure arithmetic).
import Foundation

/// What kind of goal this is. All three share the target+progress arithmetic; the kind only changes
/// copy, default behavior, and which UI section it appears in.
public enum GoalKind: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    /// A classic savings goal — save toward a one-off target (a trip, a gadget).
    case savings
    /// A sinking fund / envelope — a recurring expense category you set money aside for and draw down
    /// (car insurance, school fees). Conceptually the same math; the framing is "fund then spend".
    case sinkingFund
    /// An emergency fund — a safety target usually expressed as N months of expenses (task #14).
    case emergencyFund

    public var id: String { rawValue }
}

/// A contribution or withdrawal recorded against a goal. Positive minor units add to the goal's
/// balance; negative minor units draw it down (an envelope spend). Stored on the goal so progress is
/// derived, never a free-floating number that can drift from its history.
public struct GoalEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Signed minor units in the goal's currency: positive = contribution, negative = withdrawal/spend.
    public var amountMinor: Int64
    public var date: Date
    /// Optional note (e.g. "round-up", "payday auto-fund", "insurance renewal").
    public var note: String?
    /// `true` when this entry was created by the deterministic round-up tracker (task #15), so the UI
    /// can label it and the engine can total round-ups separately.
    public var isRoundUp: Bool
    /// `true` when created by the deterministic auto-fund rule (task #16).
    public var isAutoFund: Bool

    public init(id: UUID = UUID(), amountMinor: Int64, date: Date = Date(), note: String? = nil,
                isRoundUp: Bool = false, isAutoFund: Bool = false) {
        self.id = id
        self.amountMinor = amountMinor
        self.date = date
        self.note = note
        self.isRoundUp = isRoundUp
        self.isAutoFund = isAutoFund
    }

    // Additive-optional decode so an entry saved before `isRoundUp`/`isAutoFund` existed still loads.
    private enum CodingKeys: String, CodingKey { case id, amountMinor, date, note, isRoundUp, isAutoFund }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id          = try c.decode(UUID.self, forKey: .id)
        amountMinor = try c.decode(Int64.self, forKey: .amountMinor)
        date        = try c.decode(Date.self, forKey: .date)
        note        = try c.decodeIfPresent(String.self, forKey: .note)
        isRoundUp   = try c.decodeIfPresent(Bool.self, forKey: .isRoundUp) ?? false
        isAutoFund  = try c.decodeIfPresent(Bool.self, forKey: .isAutoFund) ?? false
    }
}

/// A deterministic rule that proposes a contribution on a schedule (task #16). It never moves money on
/// its own and never touches the bank — it only *proposes* a fixed amount the user confirms, keeping
/// the subsystem offline and transparent. "Deterministic" means: given the same `lastFundedAt` and
/// `now`, `dueContribution(...)` always returns the same answer.
public struct GoalAutoFundRule: Codable, Hashable, Sendable {
    public enum Cadence: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
        case weekly
        case monthly
        public var id: String { rawValue }

        var component: Calendar.Component { self == .weekly ? .weekOfYear : .month }
    }

    /// Fixed contribution per cadence, in the goal's currency minor units. Always positive.
    public var amountMinor: Int64
    public var cadence: Cadence
    /// When the rule last produced a (confirmed) contribution. `nil` until the first one is funded.
    public var lastFundedAt: Date?

    public init(amountMinor: Int64, cadence: Cadence, lastFundedAt: Date? = nil) {
        self.amountMinor = max(0, amountMinor)
        self.cadence = cadence
        self.lastFundedAt = lastFundedAt
    }
}

/// A savings goal, sinking fund/envelope, or emergency-fund target. The single domain value type for
/// Category 2. `targetMinor` and the derived `savedMinor` are integer minor units of `currency`.
public struct Goal: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var kind: GoalKind
    public var currency: Currency
    /// Target amount in minor units (the finish line). Always ≥ 0.
    public var targetMinor: Int64
    /// Optional target date (a deadline for "on track" pacing). `nil` = no deadline.
    public var targetDate: Date?
    /// The contribution/withdrawal ledger. `savedMinor` is derived from this, so progress can never
    /// drift away from its own history.
    public var entries: [GoalEntry]
    /// Deterministic auto-fund rule (task #16), or `nil` if the user hasn't set one.
    public var autoFund: GoalAutoFundRule?
    /// Priority for multi-goal funding (task #17): lower number = funded first. Defaults to a large
    /// value so a goal with no explicit priority sorts after prioritized ones.
    public var priority: Int
    /// `true` once the user has dismissed the milestone celebration for the *current* highest reached
    /// milestone, so the moment (task #18) shows once per milestone rather than every render.
    public var lastCelebratedMilestone: Int
    public var isArchived: Bool
    /// NF-056 — optional binding to a real `Account.id`. When set, the funding layer (`GoalStore`) may
    /// post a matching `transfer` contribution / reconcile this goal against that account's balance,
    /// turning a goal from a pure side-ledger into something backed by a real account. Pure binding
    /// only: holding an id never moves money and never double-counts — the *posting* decision and the
    /// report-exclusion of any mirrored transfer are the store/reporting layer's, not this value type's.
    /// `nil` = unbound (today's behavior; a virtual goal).
    public var boundAccountID: UUID?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        kind: GoalKind = .savings,
        currency: Currency = .omr,
        targetMinor: Int64,
        targetDate: Date? = nil,
        entries: [GoalEntry] = [],
        autoFund: GoalAutoFundRule? = nil,
        priority: Int = Goal.defaultPriority,
        lastCelebratedMilestone: Int = 0,
        isArchived: Bool = false,
        boundAccountID: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.currency = currency
        self.targetMinor = max(0, targetMinor)
        self.targetDate = targetDate
        self.entries = entries
        self.autoFund = autoFund
        self.priority = priority
        self.lastCelebratedMilestone = lastCelebratedMilestone
        self.isArchived = isArchived
        self.boundAccountID = boundAccountID
        self.createdAt = createdAt
    }

    /// Goals without an explicit priority sort last (task #17).
    public static let defaultPriority = 1_000

    // MARK: - Codable (additive-optional, like Transaction)

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, currency, targetMinor, targetDate, entries
        case autoFund, priority, lastCelebratedMilestone, isArchived, boundAccountID, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id          = try c.decode(UUID.self, forKey: .id)
        name        = try c.decode(String.self, forKey: .name)
        kind        = try c.decodeIfPresent(GoalKind.self, forKey: .kind) ?? .savings
        currency    = try c.decodeIfPresent(Currency.self, forKey: .currency) ?? .omr
        targetMinor = max(0, try c.decode(Int64.self, forKey: .targetMinor))
        targetDate  = try c.decodeIfPresent(Date.self, forKey: .targetDate)
        entries     = try c.decodeIfPresent([GoalEntry].self, forKey: .entries) ?? []
        autoFund    = try c.decodeIfPresent(GoalAutoFundRule.self, forKey: .autoFund)
        priority    = try c.decodeIfPresent(Int.self, forKey: .priority) ?? Goal.defaultPriority
        lastCelebratedMilestone = try c.decodeIfPresent(Int.self, forKey: .lastCelebratedMilestone) ?? 0
        isArchived  = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        // NF-056 additive-optional decode: a goal saved before account-binding existed loads unbound.
        boundAccountID = try c.decodeIfPresent(UUID.self, forKey: .boundAccountID)
        createdAt   = try c.decode(Date.self, forKey: .createdAt)
    }

    // MARK: - Derived progress

    /// Net saved so far in minor units (contributions minus withdrawals), floored at zero — a goal's
    /// progress is never shown as negative even if withdrawals briefly exceed contributions.
    public var savedMinor: Int64 {
        max(0, entries.reduce(Int64(0)) { $0 + $1.amountMinor })
    }

    public var saved: Money { Money(amountMinor: savedMinor, currency: currency) }
    public var target: Money { Money(amountMinor: targetMinor, currency: currency) }

    /// Remaining to target in minor units, floored at zero (a met/overfunded goal needs nothing more).
    public var remainingMinor: Int64 { max(0, targetMinor - savedMinor) }
    public var remaining: Money { Money(amountMinor: remainingMinor, currency: currency) }

    /// Fractional progress in `0...1`. A zero (or absent) target reads as complete only when something
    /// has been saved, otherwise 0 — so a malformed zero-target goal never divides by zero.
    public var progress: Double {
        guard targetMinor > 0 else { return savedMinor > 0 ? 1 : 0 }
        return min(1, Double(savedMinor) / Double(targetMinor))
    }

    /// `true` once `savedMinor` reaches the target (and the target is positive).
    public var isComplete: Bool { targetMinor > 0 && savedMinor >= targetMinor }

    /// Total of round-up entries (task #15), in minor units.
    public var roundUpTotalMinor: Int64 {
        entries.filter(\.isRoundUp).reduce(Int64(0)) { $0 + $1.amountMinor }
    }
    public var roundUpTotal: Money { Money(amountMinor: roundUpTotalMinor, currency: currency) }

    // MARK: - NF-056 — Funded-from-account binding

    /// `true` when this goal is backed by a real account (see `boundAccountID`). The funding layer can
    /// then mirror a contribution as a `transfer` transaction against that account; an unbound goal stays
    /// a pure side-ledger. Pure read — does not move money.
    public var isAccountBound: Bool { boundAccountID != nil }

    /// Returns a copy bound to `accountID` (or unbound when `nil`). Value-type, non-mutating, so callers
    /// that hold an immutable `Goal` (SwiftUI state, stores) can rebind without an inout dance.
    public func bound(to accountID: UUID?) -> Goal {
        var copy = self
        copy.boundAccountID = accountID
        return copy
    }

    /// Builds the side of the ledger entry a bound contribution records on the GOAL.
    ///
    /// Deterministic and currency-safe: returns `nil` when `accountCurrency` differs from the goal's
    /// currency (no implicit FX — the caller surfaces a mismatch rather than silently converting), or
    /// when `amountMinor <= 0` (a contribution is always positive). The returned `GoalEntry` is marked
    /// with the binding in its note so the UI can label "from <account>" and the store can recognize an
    /// account-sourced contribution. The MATCHING account-side `transfer` transaction (and its
    /// exclusion from spend reports, to avoid the double-count the spec warns about) is the store's job;
    /// this value type only models the goal-side row.
    public func boundContributionEntry(
        amountMinor: Int64,
        accountCurrency: Currency,
        date: Date = Date(),
        isAutoFund: Bool = false,
        note: String? = nil
    ) -> GoalEntry? {
        guard isAccountBound, accountCurrency == currency, amountMinor > 0 else { return nil }
        let resolvedNote = note ?? String(localized: "goal.boundContribution.note")
        return GoalEntry(
            amountMinor: amountMinor,
            date: date,
            note: resolvedNote,
            isRoundUp: false,
            isAutoFund: isAutoFund
        )
    }
}
