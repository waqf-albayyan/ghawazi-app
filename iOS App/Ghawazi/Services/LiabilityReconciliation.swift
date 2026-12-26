// NF-046 — reconcile a credit account's known outstanding balance against the linked
// `Liability.remainingAmount`, and flag drift.
//
// The `Liability` model already carries an optional `accountId` linking a tracked debt to a
// credit-card account, but nothing ever consumed it: a card's bank-stated outstanding balance and
// the liability the user logged payments against could silently diverge. This keeps the "what I
// owe" picture honest by surfacing that drift.
//
// Purely deterministic and free-tier-safe: no AI, no network, no mutation. Everything is injected
// (the accounts, the liabilities, and a map of each account's current outstanding balance) and the
// service returns plain value types the UI renders from. Currency mismatches and settled/missing
// data collapse to an explicit status rather than guessing — there is no implicit FX here, matching
// `CreditUtilizationService`.
import Foundation

public enum LiabilityReconciliation {

    /// Drift below this (in minor units) is treated as effectively reconciled — absorbs rounding
    /// and a single in-flight payment without nagging. 3 OMR-baisa ≈ a rounding wobble; the default
    /// is generous enough to ignore noise yet small relative to any real divergence.
    public static let defaultToleranceMinor: Int64 = 500

    /// The outcome of comparing one linked liability against its account's outstanding balance.
    public enum Status: Equatable, Sendable {
        /// Account outstanding and liability remaining agree within tolerance.
        case reconciled
        /// They differ by more than tolerance. `delta` = liability.remaining − account.outstanding
        /// (positive ⇒ the logged liability claims more is owed than the bank says; negative ⇒ less).
        case drifted(delta: Money)
        /// The liability is marked settled but the account still shows a positive outstanding balance.
        case settledButOutstanding(outstanding: Money)
        /// Cannot compare: no outstanding figure for the account, or a currency mismatch.
        case indeterminate
    }

    /// One reconciliation result: the liability/account pair and how they compare.
    public struct Result: Equatable, Sendable, Identifiable {
        public let liabilityId: UUID
        public let accountId: UUID
        public let status: Status

        /// Stable identity for SwiftUI lists — one liability reconciles against at most one account.
        public var id: UUID { liabilityId }

        /// True when the user should be shown a drift flag.
        public var needsAttention: Bool {
            switch status {
            case .reconciled, .indeterminate:       return false
            case .drifted, .settledButOutstanding:  return true
            }
        }

        public init(liabilityId: UUID, accountId: UUID, status: Status) {
            self.liabilityId = liabilityId
            self.accountId = accountId
            self.status = status
        }
    }

    // MARK: - Single pair

    /// Reconcile one liability against a known outstanding balance for its linked account.
    ///
    /// `outstanding` is the account's current outstanding owed amount (a positive magnitude). It is
    /// compared against `liability.remainingAmount`. Returns `.indeterminate` when the two
    /// currencies differ — no FX is assumed. `tolerance` is in minor units of that currency.
    public static func status(
        liability: Liability,
        outstanding: Money,
        tolerance: Int64 = defaultToleranceMinor
    ) -> Status {
        let remaining = liability.remainingAmount
        // Compare magnitudes only: outstanding/remaining are conceptually positive owed amounts,
        // but persisted signs can vary, so normalise before differencing.
        let outMinor = Swift.abs(outstanding.amountMinor)
        let remMinor = Swift.abs(remaining.amountMinor)

        guard remaining.currency == outstanding.currency else { return .indeterminate }

        if liability.isSettled {
            // A settled debt should leave nothing outstanding on the card.
            return outMinor > Swift.max(0, tolerance)
                ? .settledButOutstanding(outstanding: Money(amountMinor: outMinor, currency: outstanding.currency))
                : .reconciled
        }

        let deltaMinor = remMinor - outMinor
        if Swift.abs(deltaMinor) <= Swift.max(0, tolerance) {
            return .reconciled
        }
        return .drifted(delta: Money(amountMinor: deltaMinor, currency: remaining.currency))
    }

    /// Reconcile one liability given a lookup of outstanding balances by account id.
    /// Returns `nil` when the liability isn't linked to an account or no outstanding figure exists.
    public static func reconcile(
        liability: Liability,
        outstandingByAccount: [UUID: Money],
        tolerance: Int64 = defaultToleranceMinor
    ) -> Result? {
        guard let accountId = liability.accountId else { return nil }
        guard let outstanding = outstandingByAccount[accountId] else {
            // Linked but no balance known yet — cannot judge drift.
            return Result(liabilityId: liability.id, accountId: accountId, status: .indeterminate)
        }
        let status = status(liability: liability, outstanding: outstanding, tolerance: tolerance)
        return Result(liabilityId: liability.id, accountId: accountId, status: status)
    }

    // MARK: - Batch

    /// Reconcile every account-linked liability. Unlinked liabilities are skipped. Order follows the
    /// input `liabilities` order so the UI stays stable.
    public static func reconcileAll(
        liabilities: [Liability],
        outstandingByAccount: [UUID: Money],
        tolerance: Int64 = defaultToleranceMinor
    ) -> [Result] {
        liabilities.compactMap {
            reconcile(liability: $0, outstandingByAccount: outstandingByAccount, tolerance: tolerance)
        }
    }

    /// Just the results that warrant a user-facing drift flag (drifted or settled-but-outstanding).
    public static func driftFlags(
        liabilities: [Liability],
        outstandingByAccount: [UUID: Money],
        tolerance: Int64 = defaultToleranceMinor
    ) -> [Result] {
        reconcileAll(
            liabilities: liabilities,
            outstandingByAccount: outstandingByAccount,
            tolerance: tolerance
        ).filter { $0.needsAttention }
    }

    /// True when at least one linked liability has drifted from its account's outstanding balance.
    public static func hasDrift(
        liabilities: [Liability],
        outstandingByAccount: [UUID: Money],
        tolerance: Int64 = defaultToleranceMinor
    ) -> Bool {
        for liability in liabilities {
            if let result = reconcile(
                liability: liability,
                outstandingByAccount: outstandingByAccount,
                tolerance: tolerance
            ), result.needsAttention {
                return true
            }
        }
        return false
    }

    // MARK: - Auto-link suggestion

    /// Suggest an account to link an *unlinked* liability to, by exact-magnitude match against a
    /// candidate account's outstanding balance (same currency). Deterministic: only returns a match
    /// when exactly one credit account's outstanding equals the liability's remaining within
    /// `tolerance`, so an ambiguous set never auto-links. Returns `nil` otherwise.
    ///
    /// `creditAccountIds` restricts candidates to genuine credit-card accounts (the caller filters
    /// `Account.isCreditCard` to avoid importing account-type logic here).
    public static func suggestLink(
        for liability: Liability,
        outstandingByAccount: [UUID: Money],
        creditAccountIds: Set<UUID>,
        tolerance: Int64 = defaultToleranceMinor
    ) -> UUID? {
        guard liability.accountId == nil, !liability.isSettled else { return nil }
        let remaining = liability.remainingAmount
        let remMinor = Swift.abs(remaining.amountMinor)

        var match: UUID?
        for accountId in creditAccountIds {
            guard let outstanding = outstandingByAccount[accountId],
                  outstanding.currency == remaining.currency else { continue }
            let outMinor = Swift.abs(outstanding.amountMinor)
            guard Swift.abs(remMinor - outMinor) <= Swift.max(0, tolerance) else { continue }
            if match != nil { return nil }   // ambiguous — refuse to guess
            match = accountId
        }
        return match
    }
}
