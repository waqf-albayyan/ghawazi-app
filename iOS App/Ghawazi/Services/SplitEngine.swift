// Pure, deterministic split math for Category 15 (#117 bill splitting, #118 who-owes-me netting).
//
// Stateless and `Sendable` — the caller passes the data, the engine does the arithmetic — so it is
// trivially unit-testable and reusable on Android. Mirrors `ReportingService`'s discipline: integer
// minor units only (OMR is 3-decimal, never assume 2), one currency per split (no implicit FX). The
// cardinal rule: **every breakdown sums back to the exact total** — the indivisible remainder is
// distributed deterministically rather than lost or invented.
import Foundation

/// One participant's computed share of a bill, in minor units.
public struct SplitShare: Hashable, Sendable, Identifiable {
    public let participant: SplitParticipant
    /// This participant's share in minor units (always ≥ 0). The shares of a split sum to the total.
    public let amountMinor: Int64
    public var id: UUID { participant.id }

    public init(participant: SplitParticipant, amountMinor: Int64) {
        self.participant = participant
        self.amountMinor = amountMinor
    }
}

/// What a split could not compute, with bilingual-ready reasons the UI can surface before saving.
public enum SplitError: Error, Equatable, Sendable {
    case noParticipants
    /// `.exactAmounts`: the per-person amounts don't sum to the total.
    case exactAmountsMismatch(expected: Int64, found: Int64)
    /// `.percentage`: the percents don't sum to 100.
    case percentagesMustSumTo100(found: Int)
    /// `.shares`: the total weight is zero (nothing to divide by).
    case sharesMustBePositive
}

/// One person's net position across many splits — the who-owes-me tracker (#118). Positive means the
/// person owes the user; negative means the user owes them. Aggregated by `contactKey` so the same
/// person across multiple bills nets to a single line.
public struct OwedBalance: Hashable, Sendable, Identifiable {
    /// Stable identity: the contact identifier when known, else the lowercased name.
    public let contactKey: String
    public let name: String
    public let currency: Currency
    /// Net minor units this person owes the user (positive) or the user owes them (negative).
    public let netMinor: Int64

    public var id: String { contactKey + "|" + currency.code }
    public var net: Money { Money(amountMinor: netMinor, currency: currency) }
    public var owesMe: Bool { netMinor > 0 }
    public var iOwe: Bool { netMinor < 0 }

    public init(contactKey: String, name: String, currency: Currency, netMinor: Int64) {
        self.contactKey = contactKey
        self.name = name
        self.currency = currency
        self.netMinor = netMinor
    }
}

public struct SplitEngine: Sendable {

    public init() {}

    // MARK: - #117 Per-bill breakdown

    /// The per-participant breakdown for `split`, summing **exactly** to `totalMinor`.
    ///
    /// Remainder handling: when a method can't divide evenly (e.g. 1000 baisa / 3 people, or a
    /// percentage/shares split with a rounding tail), the leftover minor units are handed out one at a
    /// time to the highest-weighted participants first, with a deterministic id tie-break — so the
    /// result is stable across recomputes and the shares always reconcile to the total.
    public func shares(for split: BillSplit) throws -> [SplitShare] {
        let participants = split.participants
        guard !participants.isEmpty else { throw SplitError.noParticipants }
        let total = split.totalMinor

        switch split.method {
        case .equal:
            let weights = participants.map { _ in Int64(1) }
            return distribute(total: total, weights: weights, participants: participants)

        case .exactAmounts:
            let amounts = participants.map { max(0, $0.exactMinor ?? 0) }
            let sum = amounts.reduce(Int64(0), +)
            guard sum == total else {
                throw SplitError.exactAmountsMismatch(expected: total, found: sum)
            }
            return zip(participants, amounts).map { SplitShare(participant: $0, amountMinor: $1) }

        case .percentage:
            let percents = participants.map { max(0, $0.percent ?? 0) }
            let sum = percents.reduce(0, +)
            guard sum == 100 else { throw SplitError.percentagesMustSumTo100(found: sum) }
            let weights = percents.map { Int64($0) }
            return distribute(total: total, weights: weights, participants: participants)

        case .shares:
            let weights = participants.map { max(0, Int64($0.shares ?? 0)) }
            guard weights.reduce(Int64(0), +) > 0 else { throw SplitError.sharesMustBePositive }
            return distribute(total: total, weights: weights, participants: participants)
        }
    }

    /// Distribute `total` minor units across `participants` proportionally to integer `weights`,
    /// guaranteeing the shares sum **exactly** to `total`. Each base share is the floor of its
    /// proportional amount; the leftover (`total - Σ floors`) is handed out one minor unit at a time to
    /// the participants with the largest fractional remainder first (largest-remainder method), with a
    /// stable id tie-break so the outcome is deterministic.
    private func distribute(total: Int64, weights: [Int64], participants: [SplitParticipant]) -> [SplitShare] {
        let weightSum = weights.reduce(Int64(0), +)
        // A zero total or zero weight-sum yields all-zero shares (the engine never divides by zero).
        guard total > 0, weightSum > 0 else {
            return zip(participants, weights).map { p, _ in SplitShare(participant: p, amountMinor: 0) }
        }

        // Base floor share + the numerator of the fractional remainder, per participant.
        struct Allocation { let index: Int; var base: Int64; let remainderNumerator: Int64; let id: UUID }
        var allocations: [Allocation] = []
        var distributed: Int64 = 0
        for (index, weight) in weights.enumerated() {
            // share = total*weight/weightSum. `total*weight` can overflow Int64, but the TRUE quotient is
            // ≤ total and so always fits. Decompose total = q*weightSum + r, giving the exact quotient
            // q*weight + (r*weight)/weightSum without the overflowing intermediate: q*weight ≤ total (safe),
            // and the fractional term is < weightSum (compute it in Double only if r*weight itself would
            // overflow — the largest-remainder pass below corrects any ±few-unit drift). This keeps
            // `leftover` < participants.count, so the reconcile loop can't run away on huge inputs.
            let q = total / weightSum
            let r = total % weightSum
            let qTerm = q * weight                                   // ≤ total ⇒ no overflow
            let (rProduct, rOverflow) = r.multipliedReportingOverflow(by: weight)
            let rTerm = rOverflow
                ? Int64((Double(r) * Double(weight) / Double(weightSum)).rounded(.down))
                : rProduct / weightSum
            let base = qTerm + rTerm                                 // ≤ total ⇒ no overflow
            let remainder = rOverflow ? 0 : rProduct % weightSum
            allocations.append(Allocation(index: index, base: base, remainderNumerator: remainder,
                                          id: participants[index].id))
            distributed += base
        }

        var leftover = total - distributed
        // On the exact (non-overflow) path `0 ≤ leftover < participants.count`, but the Double-floor
        // fallback in the overflow branch can under-distribute by more than one unit per participant, so
        // `leftover` may exceed the participant count. Only the non-zero-weight participants can receive
        // leftover, so bound the reconcile by the count of eligible receivers times the pending leftover
        // (a finite ceiling) rather than trusting `leftover < count`.
        let eligible = allocations.indices.filter { weights[allocations[$0].index] > 0 }
        // Hand out the leftover to the largest fractional remainders first; tie-break on id for
        // determinism. A participant with zero weight has remainder 0 and never receives leftover.
        let order = eligible.sorted { a, b in
            let ra = allocations[a].remainderNumerator, rb = allocations[b].remainderNumerator
            if ra != rb { return ra > rb }
            return allocations[a].id.uuidString < allocations[b].id.uuidString
        }
        // `order` is non-empty because `weightSum > 0` guarantees at least one non-zero-weight
        // participant, so the loop always drains `leftover` and terminates.
        var i = 0
        while leftover > 0, !order.isEmpty {
            allocations[order[i]].base += 1
            leftover -= 1
            i += 1
            if i >= order.count { i = 0 }   // wrap; every eligible participant already got one extra
        }

        // Restore original participant order.
        return allocations
            .sorted { $0.index < $1.index }
            .map { SplitShare(participant: participants[$0.index], amountMinor: $0.base) }
    }

    /// What each *other* participant owes the user for one bill: the user pays the whole bill, so every
    /// non-`isMe`, non-settled participant owes their computed share. Returns `[]` if no participant is
    /// marked `isMe` (the user isn't the payer, so nothing is owed *to* them).
    public func amountsOwedToMe(for split: BillSplit) throws -> [SplitShare] {
        guard split.participants.contains(where: { $0.isMe }) else { return [] }
        return try shares(for: split).filter { !$0.participant.isMe && !$0.participant.isSettled && $0.amountMinor != 0 }
    }

    // MARK: - #118 Who-owes-me netting across many bills

    /// Net every person's position across `splits`, one balance per (person, currency). For each split
    /// where the user is the payer (`isMe` present), each other unsettled participant's share is added
    /// to what they owe the user. Bills are netted by `contactKey` (contact identifier when known, else
    /// the lowercased name) so the same person across multiple dinners shows as one line.
    ///
    /// Currencies never mix (no implicit FX): a person who owes you in OMR and in USD shows two lines.
    /// Sorted largest-owed-to-me first, then by name, for a stable, useful list.
    public func netBalances(across splits: [BillSplit]) -> [OwedBalance] {
        // key: "contactKey|currencyCode" → (contactKey, name, currency, netMinor). The contactKey is
        // stored verbatim (not re-derived from the map key) so a name containing '|' can't corrupt it.
        var byKey: [String: (contactKey: String, name: String, currency: Currency, minor: Int64)] = [:]

        for split in splits {
            guard split.participants.contains(where: { $0.isMe }) else { continue }
            guard let computed = try? shares(for: split) else { continue }
            for share in computed where !share.participant.isMe && !share.participant.isSettled {
                let person = share.participant
                let contactKey = Self.contactKey(for: person)
                let mapKey = contactKey + "|" + split.currency.code
                var entry = byKey[mapKey] ?? (contactKey: contactKey, name: person.name, currency: split.currency, minor: 0)
                entry.minor += share.amountMinor       // they owe the user this much
                // Prefer a non-empty, contact-resolved name if one appears.
                if entry.name.isEmpty { entry.name = person.name }
                byKey[mapKey] = entry
            }
        }

        return byKey
            .map { _, value in
                OwedBalance(contactKey: value.contactKey, name: value.name,
                            currency: value.currency, netMinor: value.minor)
            }
            .filter { $0.netMinor != 0 }
            .sorted {
                if $0.netMinor != $1.netMinor { return $0.netMinor > $1.netMinor }
                if $0.name != $1.name { return $0.name < $1.name }
                return $0.id < $1.id
            }
    }

    /// Total still owed **to** the user across all splits in one currency (positive balances only).
    public func totalOwedToMe(across splits: [BillSplit], currency: Currency) -> Money {
        let minor = netBalances(across: splits)
            .filter { $0.currency == currency && $0.netMinor > 0 }
            .reduce(Int64(0)) { $0 + $1.netMinor }
        return Money(amountMinor: minor, currency: currency)
    }

    /// Stable identity for netting: the contact identifier when picked from Contacts, else the
    /// lowercased, whitespace-trimmed name. Two typed "Ali"s net together; an "Ali" contact and a typed
    /// "ali" do not (different keys) — deliberate, so a contact-backed person stays distinct.
    public static func contactKey(for participant: SplitParticipant) -> String {
        if let cid = participant.contactIdentifier, !cid.isEmpty { return "cid:" + cid }
        let name = participant.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // A nameless participant (e.g. a former household payer recovered from the ledger by id only —
        // see `settle(household:)`) is keyed by its stable UUID, so it nets correctly and two such
        // payers never collide on an empty "name:" key.
        if name.isEmpty { return "uid:" + participant.id.uuidString }
        return "name:" + name
    }

    // MARK: - #116 Household settlement (local; same netting reused)

    /// Settle a household from its ledger: who paid more than their equal share is owed; who paid less
    /// owes. Returns one `OwedBalance` per member where positive = the household owes them (they
    /// fronted money), negative = they owe the household. Equal-share settlement; the remainder is
    /// distributed deterministically so the balances sum to zero.
    public func settle(household members: [SplitParticipant], entries: [HouseholdLedgerEntry],
                       currency: Currency) -> [OwedBalance] {
        let relevant = entries.filter { $0.currency == currency }
        guard !members.isEmpty, !relevant.isEmpty else { return [] }

        var paidByMember: [UUID: Int64] = [:]
        for e in relevant { paidByMember[e.payerId, default: 0] += e.amountMinor }

        // Balances must cover EVERY payer, not just current members: a person who fronted money but was
        // since removed from the household still has a claim, and omitting them means the balances don't
        // net to zero. Build the participant set as the union of current members and any payer in the
        // ledger, keeping current members' richer identity (name/contact) where both exist.
        var participants = members
        var seenIds = Set(members.map { $0.id })
        for e in relevant where !seenIds.contains(e.payerId) {
            // A former payer no longer in the member list: name isn't recoverable from the ledger, so the
            // participant carries an empty name. The balance still appears and the totals net to zero.
            participants.append(SplitParticipant(id: e.payerId, name: ""))
            seenIds.insert(e.payerId)
        }

        let totalMinor = relevant.reduce(Int64(0)) { $0 + $1.amountMinor }
        // Each participant's equal share of the total (largest-remainder distribution → sums to total).
        let equalShares = distribute(total: totalMinor,
                                     weights: participants.map { _ in Int64(1) },
                                     participants: participants)
        var shareByMember: [UUID: Int64] = [:]
        for s in equalShares { shareByMember[s.participant.id] = s.amountMinor }

        return participants.map { member in
            let paid = paidByMember[member.id] ?? 0
            let owes = shareByMember[member.id] ?? 0
            // net = paid - fair share. Positive → the household owes them back.
            return OwedBalance(contactKey: Self.contactKey(for: member), name: member.name,
                               currency: currency, netMinor: paid - owes)
        }
        .filter { $0.netMinor != 0 }
        .sorted {
            if $0.netMinor != $1.netMinor { return $0.netMinor > $1.netMinor }
            return $0.name < $1.name
        }
    }
}

// MARK: - #119 Allowance / #120 joint-goal deterministic helpers

/// Pure helpers for allowance scheduling and joint-goal per-member totals. Kept separate from
/// `SplitEngine` so the split math stays focused; both are stateless and `Sendable`.
public struct SharingEngine: Sendable {

    public init() {}

    // MARK: Allowance (#119)

    /// The allowance amount **due now** for a sub-account, or `nil` if none is due yet. Deterministic:
    /// given the same `lastPaidAt` and `now`, the answer never changes. Due when at least one full
    /// cadence period has elapsed since `lastPaidAt` (or immediately if never paid).
    public func dueAllowance(for sub: SubAccount, now: Date = Date(),
                             calendar: Calendar = ReportingService.reportCalendar) -> Money? {
        guard let schedule = sub.allowance, schedule.amountMinor > 0 else { return nil }
        guard let lastPaidAt = schedule.lastPaidAt else {
            return Money(amountMinor: schedule.amountMinor, currency: sub.currency)   // never paid → due
        }
        guard let nextDue = calendar.date(byAdding: schedule.cadence.component, value: 1, to: lastPaidAt)
        else { return nil }
        return now >= nextDue ? Money(amountMinor: schedule.amountMinor, currency: sub.currency) : nil
    }

    /// Whether a sub-account's balance is at/over its (optional) spending cap — a soft warning signal.
    public func isOverCap(_ sub: SubAccount) -> Bool {
        guard let cap = sub.spendingCapMinor else { return false }
        // "Over cap" means net spend (negative balance) at or deeper than the cap allows, i.e. the pocket
        // is empty/negative to the cap or beyond. For a positive-balance pocket this is never true.
        return sub.balanceMinor <= -cap
    }

    // MARK: Joint goal (#120)

    /// Each member's net contribution to a joint goal, in minor units, largest contributor first.
    /// Members with no contributions still appear (zero), so the UI can show who hasn't chipped in.
    public func memberTotals(for goal: JointGoal) -> [(member: SplitParticipant, contributed: Money)] {
        var minorByMember: [UUID: Int64] = [:]
        for c in goal.contributions { minorByMember[c.memberId, default: 0] += c.amountMinor }
        return goal.members
            .map { member in
                (member: member,
                 contributed: Money(amountMinor: minorByMember[member.id] ?? 0, currency: goal.currency))
            }
            .sorted {
                if $0.contributed.amountMinor != $1.contributed.amountMinor {
                    return $0.contributed.amountMinor > $1.contributed.amountMinor
                }
                return $0.member.id.uuidString < $1.member.id.uuidString
            }
    }

    /// A suggested **equal** contribution per member to close the remaining gap on a joint goal, in
    /// minor units — distributed with the same largest-remainder method so the suggestions sum exactly
    /// to the remaining amount. Returns `[]` when nothing remains or there are no members.
    public func suggestedRemainingShares(for goal: JointGoal) -> [SplitShare] {
        let remaining = goal.remainingMinor
        guard remaining > 0, !goal.members.isEmpty else { return [] }
        let pseudoSplit = BillSplit(title: goal.name, currency: goal.currency,
                                    totalMinor: remaining, method: .equal, participants: goal.members)
        return (try? SplitEngine().shares(for: pseudoSplit)) ?? []
    }
}
