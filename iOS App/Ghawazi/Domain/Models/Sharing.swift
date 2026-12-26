// Category 15 — Household, family & sharing. The on-device domain for bill splitting (#117), the
// who-owes-me tracker (#118), allowance / kids sub-accounts (#119), joint-goal contributions (#120),
// and the local half of the shared household ledger (#116, server sync deferred).
//
// Everything here is a pure value type, `Sendable`, integer-minor-units, and offline-first. There is
// **no AI** anywhere in this subsystem — split math, netting, allowance balances, and joint-goal
// progress are all deterministic, so the free tier ships the full tracking surface. OMR is 3-decimal:
// money never floats, presentation converts. Additive-optional `Codable` (like `Transaction`/`Goal`)
// so an older payload still loads after fields are added.
import Foundation

// MARK: - #117 Bill splitting

/// One person taking part in a split. A `contactIdentifier` (a `CNContact` identifier) is optional so
/// the feature works with no Contacts permission — a plain typed name always splits. "Me" is modeled
/// as a participant with `isMe == true` so the same arithmetic produces the user's own share and what
/// each *other* person owes the user.
public struct SplitParticipant: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// Display name (from Contacts or typed by hand). Never empty in practice; UI validates.
    public var name: String
    /// `CNContact.identifier` when picked from Contacts, else `nil` (typed name). Used to re-resolve a
    /// contact and to net "who owes me" across multiple splits with the same person.
    public var contactIdentifier: String?
    /// `true` for the device owner. Exactly one participant should be `isMe`; the engine tolerates none.
    public var isMe: Bool
    /// For `.exactAmounts`: this person's fixed share in minor units. For `.percentage`: their percent
    /// (0…100, as an integer in `percent`). For `.shares`: their weight in `shares`. Ignored by `.equal`.
    public var exactMinor: Int64?
    public var percent: Int?
    public var shares: Int?
    /// `true` once this person's share has been settled (paid you / you paid them). Drives the
    /// who-owes-me tracker so a paid split stops counting.
    public var isSettled: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        contactIdentifier: String? = nil,
        isMe: Bool = false,
        exactMinor: Int64? = nil,
        percent: Int? = nil,
        shares: Int? = nil,
        isSettled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.contactIdentifier = contactIdentifier
        self.isMe = isMe
        self.exactMinor = exactMinor
        self.percent = percent
        self.shares = shares
        self.isSettled = isSettled
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, contactIdentifier, isMe, exactMinor, percent, shares, isSettled
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id                = try c.decode(UUID.self, forKey: .id)
        name              = try c.decode(String.self, forKey: .name)
        contactIdentifier = try c.decodeIfPresent(String.self, forKey: .contactIdentifier)
        isMe              = try c.decodeIfPresent(Bool.self, forKey: .isMe) ?? false
        exactMinor        = try c.decodeIfPresent(Int64.self, forKey: .exactMinor)
        percent           = try c.decodeIfPresent(Int.self, forKey: .percent)
        shares            = try c.decodeIfPresent(Int.self, forKey: .shares)
        isSettled         = try c.decodeIfPresent(Bool.self, forKey: .isSettled) ?? false
    }
}

/// How the total is divided among participants.
public enum SplitMethod: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    /// Divide evenly; the indivisible remainder (e.g. 1000 / 3 baisa) is distributed deterministically
    /// so the shares always sum back to the exact total — no lost or invented baisa.
    case equal
    /// Each participant has a fixed `exactMinor`. Valid only when they sum to the total.
    case exactAmounts
    /// Each participant has an integer `percent`; must sum to 100. Remainder distributed like `equal`.
    case percentage
    /// Each participant has an integer weight in `shares`; total split proportionally. Remainder
    /// distributed like `equal`.
    case shares

    public var id: String { rawValue }
}

/// A single bill being split among people. `totalMinor` is integer minor units of `currency`. The
/// per-person breakdown is computed deterministically by `SplitEngine`, never stored, so it can never
/// drift from the inputs.
public struct BillSplit: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// What the bill was for (e.g. "Dinner at Bait Al Luban").
    public var title: String
    public var currency: Currency
    /// The full bill in minor units. Always ≥ 0.
    public var totalMinor: Int64
    public var method: SplitMethod
    public var participants: [SplitParticipant]
    public var date: Date
    public var note: String?
    /// Optional link back to a real transaction the bill was paid from, so a split can be attached to a
    /// recorded expense. `nil` for a free-standing split.
    public var transactionId: UUID?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        currency: Currency = .omr,
        totalMinor: Int64,
        method: SplitMethod = .equal,
        participants: [SplitParticipant] = [],
        date: Date = Date(),
        note: String? = nil,
        transactionId: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.currency = currency
        self.totalMinor = max(0, totalMinor)
        self.method = method
        self.participants = participants
        self.date = date
        self.note = note
        self.transactionId = transactionId
        self.createdAt = createdAt
    }

    public var total: Money { Money(amountMinor: totalMinor, currency: currency) }

    private enum CodingKeys: String, CodingKey {
        case id, title, currency, totalMinor, method, participants, date, note, transactionId, createdAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id            = try c.decode(UUID.self, forKey: .id)
        title         = try c.decode(String.self, forKey: .title)
        currency      = try c.decodeIfPresent(Currency.self, forKey: .currency) ?? .omr
        totalMinor    = max(0, try c.decode(Int64.self, forKey: .totalMinor))
        method        = try c.decodeIfPresent(SplitMethod.self, forKey: .method) ?? .equal
        participants  = try c.decodeIfPresent([SplitParticipant].self, forKey: .participants) ?? []
        date          = try c.decode(Date.self, forKey: .date)
        note          = try c.decodeIfPresent(String.self, forKey: .note)
        transactionId = try c.decodeIfPresent(UUID.self, forKey: .transactionId)
        createdAt     = try c.decode(Date.self, forKey: .createdAt)
    }
}

// MARK: - #119 Allowance / kids sub-accounts

/// A money movement on a sub-account: positive minor units add (top-up / allowance paid in), negative
/// minor units subtract (a spend / a chore deduction). Mirrors `GoalEntry`'s signed-entry shape so the
/// balance is always derived from history, never a free-floating number.
public struct SubAccountEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// Signed minor units in the sub-account's currency: positive = top-up, negative = spend.
    public var amountMinor: Int64
    public var date: Date
    public var note: String?
    /// `true` when created by the recurring allowance schedule, so the UI can label it.
    public var isAllowance: Bool

    public init(id: UUID = UUID(), amountMinor: Int64, date: Date = Date(),
                note: String? = nil, isAllowance: Bool = false) {
        self.id = id
        self.amountMinor = amountMinor
        self.date = date
        self.note = note
        self.isAllowance = isAllowance
    }

    private enum CodingKeys: String, CodingKey { case id, amountMinor, date, note, isAllowance }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id          = try c.decode(UUID.self, forKey: .id)
        amountMinor = try c.decode(Int64.self, forKey: .amountMinor)
        date        = try c.decode(Date.self, forKey: .date)
        note        = try c.decodeIfPresent(String.self, forKey: .note)
        isAllowance = try c.decodeIfPresent(Bool.self, forKey: .isAllowance) ?? false
    }
}

/// A recurring allowance: a fixed amount paid into a sub-account on a cadence. Deterministic — never
/// moves money on its own; it only *proposes* the due amount the user confirms (offline + transparent).
public struct AllowanceSchedule: Codable, Hashable, Sendable {
    public enum Cadence: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
        case weekly
        case monthly
        public var id: String { rawValue }
        var component: Calendar.Component { self == .weekly ? .weekOfYear : .month }
    }
    /// Fixed allowance per cadence in the sub-account's currency minor units. Always positive.
    public var amountMinor: Int64
    public var cadence: Cadence
    /// When the schedule last produced a (confirmed) allowance. `nil` until the first one is paid.
    public var lastPaidAt: Date?

    public init(amountMinor: Int64, cadence: Cadence, lastPaidAt: Date? = nil) {
        self.amountMinor = max(0, amountMinor)
        self.cadence = cadence
        self.lastPaidAt = lastPaidAt
    }
}

/// A kids' / family member's allowance sub-account: a named pocket with its own balance, derived from
/// its entry ledger. Lives entirely on device.
public struct SubAccount: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// Whose pocket this is (e.g. "Sara", "Omar").
    public var name: String
    public var currency: Currency
    /// The top-up / spend ledger. Balance is derived, so it can never drift from its own history.
    public var entries: [SubAccountEntry]
    /// Optional recurring allowance, or `nil` if none set.
    public var allowance: AllowanceSchedule?
    /// Optional spending cap in minor units — a soft ceiling the UI warns against, not a hard block.
    /// `nil` = no cap.
    public var spendingCapMinor: Int64?
    public var isArchived: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        currency: Currency = .omr,
        entries: [SubAccountEntry] = [],
        allowance: AllowanceSchedule? = nil,
        spendingCapMinor: Int64? = nil,
        isArchived: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.currency = currency
        self.entries = entries
        self.allowance = allowance
        self.spendingCapMinor = spendingCapMinor.map { max(0, $0) }
        self.isArchived = isArchived
        self.createdAt = createdAt
    }

    /// Current balance in minor units (top-ups minus spends). Can legitimately go negative if the
    /// child overspends an off-app gift, so it is **not** floored — the UI shows a negative pocket.
    public var balanceMinor: Int64 {
        entries.reduce(Int64(0)) { $0 + $1.amountMinor }
    }
    public var balance: Money { Money(amountMinor: balanceMinor, currency: currency) }

    private enum CodingKeys: String, CodingKey {
        case id, name, currency, entries, allowance, spendingCapMinor, isArchived, createdAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id               = try c.decode(UUID.self, forKey: .id)
        name             = try c.decode(String.self, forKey: .name)
        currency         = try c.decodeIfPresent(Currency.self, forKey: .currency) ?? .omr
        entries          = try c.decodeIfPresent([SubAccountEntry].self, forKey: .entries) ?? []
        allowance        = try c.decodeIfPresent(AllowanceSchedule.self, forKey: .allowance)
        spendingCapMinor = try c.decodeIfPresent(Int64.self, forKey: .spendingCapMinor)
        isArchived       = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        createdAt        = try c.decode(Date.self, forKey: .createdAt)
    }
}

// MARK: - #120 Joint-goal contributions (Premium)

/// One person's contribution to a joint goal. Signed minor units (positive = put in, negative = took
/// out) so the per-member running balance is derived, never stored.
public struct JointGoalContribution: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// The contributing member (matches a `SplitParticipant.id` inside the goal's `members`).
    public var memberId: UUID
    public var amountMinor: Int64
    public var date: Date
    public var note: String?

    public init(id: UUID = UUID(), memberId: UUID, amountMinor: Int64,
                date: Date = Date(), note: String? = nil) {
        self.id = id
        self.memberId = memberId
        self.amountMinor = amountMinor
        self.date = date
        self.note = note
    }

    private enum CodingKeys: String, CodingKey { case id, memberId, amountMinor, date, note }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id          = try c.decode(UUID.self, forKey: .id)
        memberId    = try c.decode(UUID.self, forKey: .memberId)
        amountMinor = try c.decode(Int64.self, forKey: .amountMinor)
        date        = try c.decode(Date.self, forKey: .date)
        note        = try c.decodeIfPresent(String.self, forKey: .note)
    }
}

/// A goal several people contribute to (a shared trip, a family gift). Premium (#120): it builds on the
/// shared-household notion, so it is gated like sync-adjacent features even though the math is local.
/// Progress and per-member totals are derived from `contributions`, so they never drift.
public struct JointGoal: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var currency: Currency
    /// Target in minor units (the finish line). Always ≥ 0.
    public var targetMinor: Int64
    public var targetDate: Date?
    /// The people contributing. Reuses `SplitParticipant` so contacts wiring is shared with #117.
    public var members: [SplitParticipant]
    public var contributions: [JointGoalContribution]
    public var isArchived: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        currency: Currency = .omr,
        targetMinor: Int64,
        targetDate: Date? = nil,
        members: [SplitParticipant] = [],
        contributions: [JointGoalContribution] = [],
        isArchived: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.currency = currency
        self.targetMinor = max(0, targetMinor)
        self.targetDate = targetDate
        self.members = members
        self.contributions = contributions
        self.isArchived = isArchived
        self.createdAt = createdAt
    }

    /// Net saved so far in minor units, floored at zero (progress is never shown negative).
    public var savedMinor: Int64 {
        max(0, contributions.reduce(Int64(0)) { $0 + $1.amountMinor })
    }
    public var saved: Money { Money(amountMinor: savedMinor, currency: currency) }
    public var target: Money { Money(amountMinor: targetMinor, currency: currency) }
    public var remainingMinor: Int64 { max(0, targetMinor - savedMinor) }
    public var remaining: Money { Money(amountMinor: remainingMinor, currency: currency) }

    /// Fractional progress in `0...1`; a zero target reads complete only if something was saved.
    public var progress: Double {
        guard targetMinor > 0 else { return savedMinor > 0 ? 1 : 0 }
        return min(1, Double(savedMinor) / Double(targetMinor))
    }
    public var isComplete: Bool { targetMinor > 0 && savedMinor >= targetMinor }

    private enum CodingKeys: String, CodingKey {
        case id, name, currency, targetMinor, targetDate, members, contributions, isArchived, createdAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id            = try c.decode(UUID.self, forKey: .id)
        name          = try c.decode(String.self, forKey: .name)
        currency      = try c.decodeIfPresent(Currency.self, forKey: .currency) ?? .omr
        targetMinor   = max(0, try c.decode(Int64.self, forKey: .targetMinor))
        targetDate    = try c.decodeIfPresent(Date.self, forKey: .targetDate)
        members       = try c.decodeIfPresent([SplitParticipant].self, forKey: .members) ?? []
        contributions = try c.decodeIfPresent([JointGoalContribution].self, forKey: .contributions) ?? []
        isArchived    = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        createdAt     = try c.decode(Date.self, forKey: .createdAt)
    }
}

// MARK: - #116 Shared household ledger (Premium · needs server sync — local model only here)

/// A shared expense recorded against a household. Locally this is a normal value type; the *sharing*
/// (multiple devices seeing the same household) requires the app-server sync that is **not built yet**,
/// so this models the on-device half only. Each entry is who paid, for how much, on behalf of the
/// household; `SplitEngine.netBalances` can later settle the household the same way it nets a bill.
public struct HouseholdLedgerEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// The household this entry belongs to (a local group until server sync lands).
    public var householdId: UUID
    /// Who paid (a `SplitParticipant.id`).
    public var payerId: UUID
    public var title: String
    public var currency: Currency
    /// Amount paid in minor units. Always ≥ 0.
    public var amountMinor: Int64
    public var date: Date
    public var note: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        householdId: UUID,
        payerId: UUID,
        title: String,
        currency: Currency = .omr,
        amountMinor: Int64,
        date: Date = Date(),
        note: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.householdId = householdId
        self.payerId = payerId
        self.title = title
        self.currency = currency
        self.amountMinor = max(0, amountMinor)
        self.date = date
        self.note = note
        self.createdAt = createdAt
    }

    public var amount: Money { Money(amountMinor: amountMinor, currency: currency) }

    private enum CodingKeys: String, CodingKey {
        case id, householdId, payerId, title, currency, amountMinor, date, note, createdAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id          = try c.decode(UUID.self, forKey: .id)
        householdId = try c.decode(UUID.self, forKey: .householdId)
        payerId     = try c.decode(UUID.self, forKey: .payerId)
        title       = try c.decode(String.self, forKey: .title)
        currency    = try c.decodeIfPresent(Currency.self, forKey: .currency) ?? .omr
        amountMinor = max(0, try c.decode(Int64.self, forKey: .amountMinor))
        date        = try c.decode(Date.self, forKey: .date)
        note        = try c.decodeIfPresent(String.self, forKey: .note)
        createdAt   = try c.decode(Date.self, forKey: .createdAt)
    }
}

/// A local household: a named group of members. The container for `HouseholdLedgerEntry`s until
/// multi-device sync lands (#116). Pure value type; lives on device.
public struct Household: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var members: [SplitParticipant]
    public var isArchived: Bool
    public let createdAt: Date

    public init(id: UUID = UUID(), name: String, members: [SplitParticipant] = [],
                isArchived: Bool = false, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.members = members
        self.isArchived = isArchived
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey { case id, name, members, isArchived, createdAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id         = try c.decode(UUID.self, forKey: .id)
        name       = try c.decode(String.self, forKey: .name)
        members    = try c.decodeIfPresent([SplitParticipant].self, forKey: .members) ?? []
        isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        createdAt  = try c.decode(Date.self, forKey: .createdAt)
    }
}
