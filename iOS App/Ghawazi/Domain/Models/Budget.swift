// Budget model + rollover carry-over ledger (NF-063).
//
// PROJECT_DESCRIPTION names "optional rollover" for budgets, but nothing modeled the carried balance.
// This file adds the deterministic, integer-minor-unit value type that does — the budget analogue of
// `EnvelopeRolloverEntry` (NF-064, in `SpendingEnvelope.swift`): when a period closes UNDER cap, the
// surplus is carried into the next period as an explicit ledger entry; optionally an overrun is
// carried as a negative (borrowed) balance. Pure arithmetic, no `Double`, no FX, no AI.
//
// Budgeting is the Premium subsystem (parent NF-060) — the gate is the CALLER's. This value type is
// free of any entitlement check so it stays a testable, offline-first model. The persisted budget base
// (NF-060) is not yet wired; this models the carry ledger now so it composes when that lands.
//
// Currency: integer minor units of one `Currency` throughout (OMR is 3-decimal — never assume 2).
import Foundation

/// How a budget treats the balance left at the end of a period.
///
/// String raw values are persisted with a stored budget; do not change them. Mirrors
/// `EnvelopeRolloverPolicy` so the budget and envelope subsystems read the same way.
public enum BudgetRolloverPolicy: String, Codable, CaseIterable, Sendable, Identifiable {
    /// No rollover — every period starts fresh at its cap (default; today's behavior).
    case none
    /// Carry unspent surplus forward; an overrun is dropped (never borrowed).
    case carryUnspent
    /// Carry unspent forward AND carry an overrun as a negative (borrowed) balance into next period.
    case carryAndBorrow

    public var id: String { rawValue }

    public var displayNameEn: String {
        switch self {
        case .none:           return "No rollover"
        case .carryUnspent:   return "Carry unspent forward"
        case .carryAndBorrow: return "Carry & borrow"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .none:           return "بدون ترحيل"
        case .carryUnspent:   return "ترحيل المتبقي"
        case .carryAndBorrow: return "ترحيل واقتراض"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }

    /// `true` when the policy carries an overrun (negative) forward rather than dropping it.
    public var borrowsOverrun: Bool { self == .carryAndBorrow }
    /// `true` when any surplus/overrun is carried at all.
    public var carriesAnything: Bool { self != .none }
}

/// One immutable carry struck when a budget period closes under a rollover policy.
///
/// Signed minor units: `+` surplus carried forward into the next period, `-` overrun borrowed from
/// (reducing) the next period. Pure value type, integer minor units, like `GoalEntry` /
/// `EnvelopeRolloverEntry`. The ledger of these is the source of truth for the carried balance, so a
/// budget's effective cap can never drift away from its own carry history.
public struct BudgetRolloverEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// The budget this carry belongs to.
    public var budgetID: UUID
    /// Signed carry: `+` surplus carried forward, `-` overrun borrowed from next period.
    public var amountMinor: Int64
    public var currency: Currency
    /// The boundary at which the carry was struck (the end of the closing period).
    public var struckAt: Date

    public init(
        id: UUID = UUID(),
        budgetID: UUID,
        amountMinor: Int64,
        currency: Currency = .omr,
        struckAt: Date = Date()
    ) {
        self.id = id
        self.budgetID = budgetID
        self.amountMinor = amountMinor
        self.currency = currency
        self.struckAt = struckAt
    }

    // Additive-tolerant decode so an entry written before `currency` existed still loads (OMR default).
    private enum CodingKeys: String, CodingKey { case id, budgetID, amountMinor, currency, struckAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id          = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        budgetID    = try c.decode(UUID.self, forKey: .budgetID)
        amountMinor = try c.decode(Int64.self, forKey: .amountMinor)
        currency    = try c.decodeIfPresent(Currency.self, forKey: .currency) ?? .omr
        struckAt    = try c.decode(Date.self, forKey: .struckAt)
    }

    public var amount: Money { Money(amountMinor: amountMinor, currency: currency) }
    /// `true` when this row carries an overrun forward (a borrow) rather than a surplus.
    public var isBorrow: Bool { amountMinor < 0 }
    /// `true` when this row carries a surplus forward.
    public var isSurplus: Bool { amountMinor > 0 }
}

/// A category budget with an optional rollover ledger (NF-063).
///
/// `capMinor` is the per-period cap; `rolloverEntries` is the carry history. The *effective* cap for a
/// period is the base cap plus the net carried balance — so a period that closed under cap raises next
/// period's room, and (under `carryAndBorrow`) an overrun lowers it. All integer minor units of
/// `currency`. Premium gate is the caller's; this stays a pure value type.
public struct Budget: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var currency: Currency
    /// Category this budget caps, or `nil` for an overall/uncategorized budget.
    public var categoryId: UUID?
    /// Per-period cap in minor units. Always ≥ 0.
    public var capMinor: Int64
    /// When present, the live period income determines the base cap instead of capMinor.
    public var incomePercent: Int?
    /// How the period boundary is chosen (reuses the shared `BudgetPeriodReset` from `BudgetEngine`).
    public var reset: BudgetPeriodReset
    /// How the end-of-period balance rolls over.
    public var rolloverPolicy: BudgetRolloverPolicy
    /// The carry ledger. Net of this is added to `capMinor` for the effective cap.
    public var rolloverEntries: [BudgetRolloverEntry]
    public var isArchived: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        currency: Currency = .omr,
        categoryId: UUID? = nil,
        capMinor: Int64,
        incomePercent: Int? = nil,
        reset: BudgetPeriodReset = .calendarMonth,
        rolloverPolicy: BudgetRolloverPolicy = .none,
        rolloverEntries: [BudgetRolloverEntry] = [],
        isArchived: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.currency = currency
        self.categoryId = categoryId
        self.capMinor = max(0, capMinor)
        self.incomePercent = incomePercent.map { min(100, max(1, $0)) }
        self.reset = reset
        self.rolloverPolicy = rolloverPolicy
        self.rolloverEntries = rolloverEntries
        self.isArchived = isArchived
        self.createdAt = createdAt
    }

    // MARK: - Codable (additive-optional)

    private enum CodingKeys: String, CodingKey {
        case id, name, currency, categoryId, capMinor, incomePercent, reset
        case rolloverPolicy, rolloverEntries, isArchived, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        name            = try c.decode(String.self, forKey: .name)
        currency        = try c.decodeIfPresent(Currency.self, forKey: .currency) ?? .omr
        categoryId      = try c.decodeIfPresent(UUID.self, forKey: .categoryId)
        capMinor        = max(0, try c.decode(Int64.self, forKey: .capMinor))
        incomePercent = try c.decodeIfPresent(Int.self, forKey: .incomePercent)
        if let incomePercent, !(1...100).contains(incomePercent) {
            throw DecodingError.dataCorruptedError(forKey: .incomePercent, in: c,
                                                   debugDescription: "Invalid budget percentage")
        }
        reset           = try c.decodeIfPresent(BudgetPeriodReset.self, forKey: .reset) ?? .calendarMonth
        rolloverPolicy  = try c.decodeIfPresent(BudgetRolloverPolicy.self, forKey: .rolloverPolicy) ?? .none
        rolloverEntries = try c.decodeIfPresent([BudgetRolloverEntry].self, forKey: .rolloverEntries) ?? []
        isArchived      = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        createdAt       = try c.decode(Date.self, forKey: .createdAt)
    }

    // MARK: - Derived

    public var cap: Money { Money(amountMinor: capMinor, currency: currency) }

    /// Net carried balance in minor units: surplus carried forward minus overruns borrowed. Signed.
    /// Only entries in the budget's own currency count (no implicit FX); mismatched rows are ignored.
    public var carriedBalanceMinor: Int64 {
        rolloverEntries.reduce(Int64(0)) { acc, e in
            e.currency == currency ? acc + e.amountMinor : acc
        }
    }
    public var carriedBalance: Money { Money(amountMinor: carriedBalanceMinor, currency: currency) }

    /// The cap for the current period including the net carried balance, floored at zero — a deep borrow
    /// can zero out a period's room but never makes the cap negative. Pure.
    public var effectiveCapMinor: Int64 { max(0, capMinor + carriedBalanceMinor) }
    public var effectiveCap: Money { Money(amountMinor: effectiveCapMinor, currency: currency) }

    /// The signed carry this budget would hand to the next period given `spentMinor` for the CURRENT
    /// period, under its policy. `+remaining` when under the effective cap; `-overrun` only when the
    /// policy borrows; otherwise zero. Deterministic — same inputs, same answer. Does NOT mutate.
    public func carryForward(spentMinor: Int64) -> Int64 {
        guard rolloverPolicy.carriesAnything else { return 0 }
        let remaining = effectiveCapMinor - max(0, spentMinor)
        if remaining >= 0 { return remaining }                       // under cap → carry surplus
        return rolloverPolicy.borrowsOverrun ? remaining : 0         // over cap → borrow or drop
    }

    /// Returns a copy with the carry for the closing period appended to the ledger, struck at
    /// `struckAt`. A zero carry (policy `.none`, or an exactly-on-cap period) appends nothing, keeping
    /// the ledger free of no-op rows. Value-type, non-mutating.
    public func appendingCarry(spentMinor: Int64, struckAt: Date = Date()) -> Budget {
        let carry = carryForward(spentMinor: spentMinor)
        guard carry != 0 else { return self }
        var copy = self
        copy.rolloverEntries.append(
            BudgetRolloverEntry(budgetID: id, amountMinor: carry, currency: currency, struckAt: struckAt)
        )
        return copy
    }
}
