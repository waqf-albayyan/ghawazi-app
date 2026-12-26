// FB1-33 — decide WHEN to ask the user to confirm a balance ("yes, my real balance is X").
//
// The prompt must stay rare — it only appears when the displayed balance is genuinely *uncertain*, never
// as routine nagging. Two triggers, both for a SINGLE-account scope only (so "your balance is X" is
// unambiguous — combined/multi-currency scopes never prompt):
//
//   • noAnchor   — the account has activity but no bank-stated balance to anchor on, so the figure is a
//                  zero-start running total (a guess about the true starting balance).
//   • staleAnchor — the last bank-stated balance is older than `staleAfter` and transactions have landed
//                  since, so drift may have accumulated.
//
// A confirmation writes a fresh user anchor (BalanceLedger.userConfirm), which clears both triggers; a
// dismissal is remembered per account for `snoozeWindow` so the user isn't re-asked immediately.
import Foundation

/// Why the shown balance is uncertain (nil ⇒ confident, no prompt).
public enum BalanceUncertainty: Equatable, Sendable {
    case noAnchor
    case staleAnchor(since: Date)
}

public enum BalanceReconciliation {

    /// An anchor older than this (with later transactions) is considered potentially drifted.
    public static let staleAfter: TimeInterval = 45 * 86_400
    /// After a dismissal, suppress the prompt for this account for this long.
    public static let snoozeWindow: TimeInterval = 30 * 86_400

    /// The account a single-account `scope` resolves to, or `nil` for combined/custom scopes.
    public static func soleAccount(_ scope: BalanceScope, accounts: [Account]) -> Account? {
        let resolved = scope.resolve(against: accounts)
        return resolved.count == 1 ? resolved.first : nil
    }

    /// Decide whether to prompt for the current scope. Returns the uncertainty reason or `nil`.
    ///
    /// Pure: all inputs injected (snapshots from the ledger, the account's transaction count, the last
    /// dismissal time, and `now`). Only fires for a single-account scope with activity.
    public static func uncertainty(
        scope: BalanceScope,
        accounts: [Account],
        snapshots: [BalanceSnapshot],
        transactions: [Transaction],
        lastDismissed: Date?,
        now: Date
    ) -> BalanceUncertainty? {
        guard let account = soleAccount(scope, accounts: accounts) else { return nil }

        // Respect a recent dismissal (snooze).
        if let lastDismissed, now.timeIntervalSince(lastDismissed) < snoozeWindow { return nil }

        let accountTxns = transactions.filter { $0.accountId == account.id }
        guard !accountTxns.isEmpty else { return nil }   // nothing to be unsure about

        guard let anchor = BalanceService.latestAnchor(for: account, snapshots: snapshots) else { return .noAnchor }

        let capturedAt = anchor.snapshot.capturedAt
        let hasLaterActivity = accountTxns.contains { $0.status.affectsBalance && anchor.includesMovement(on: $0.date) }
        if hasLaterActivity, now.timeIntervalSince(capturedAt) > staleAfter {
            return .staleAnchor(since: capturedAt)
        }
        return nil
    }
}

// MARK: - Bank-balance-supersedes-ledger (founder requirement, 2026-07-31)
//
// "Make sure account balance in SMS and in the app are in sync and let SMS value supersede but warn the
// user that an untracked transaction has affected the balance." `BalanceLedger.reconcile` already lets
// the newest bank-stated balance win as the account's anchor; this decides WHEN that win is silent
// (nothing to say) vs. a genuine gap worth warning about, and produces the auditable record either way.

/// Compares a parsed message's bank-stated balance against what Ghawazi's own ledger expected for that
/// account, and — when they disagree — produces a `BalanceAdjustmentAlert` describing the gap. Pure and
/// stateless; `IngestionService` supplies the account, the prior anchor, and the parsed fields.
public enum BankBalanceReconciler {

    /// Eligible account types for this comparison. A credit card's "balance" is an OUTSTANDING DEBT, not
    /// cash — comparing it against a cash-style running total would be comparing different things, and
    /// `LiabilityReconciliation` (NF-046) already owns the credit-card-vs-liability comparison. Until
    /// bank-balance-vs-ledger is explicitly modeled for liability accounts, they are excluded here rather
    /// than risk corrupting a liability figure with cash-account math.
    public static func isEligible(_ account: Account) -> Bool {
        switch account.type {
        case .debit, .savings, .cash: return true
        case .credit: return false
        }
    }

    /// Evaluate one message's stated balance against the account's currently-known anchor.
    ///
    /// - `priorAnchor`: the account's last-known balance and its own date, BEFORE this message is
    ///   applied. `nil` means this is the first balance-bearing message ever seen for the account — there
    ///   is nothing to compare against yet, so this establishes the baseline silently (no warning).
    /// - `amount`/`direction`: this message's own transaction, applied on top of `priorAnchor.balance` to
    ///   compute what Ghawazi's ledger would EXPECT the resulting balance to be.
    /// - `bankBalance`/`messageDate`: the message's own stated post-transaction balance and the message's
    ///   OWN timestamp (never arrival/ingestion time).
    /// - `toleranceMinor`: an exact-integer tolerance in the currency's OWN minor units. Defaults to `0`:
    ///   money is stored as exact integer minor units (OMR's 3 decimals — never assumed to be 2 — are
    ///   already baked into `amountMinor`), so there is no floating-point rounding to absorb here.
    ///
    /// Returns `nil` when: there is no prior anchor, the currencies involved don't all match (no implicit
    /// FX), the account type is ineligible (see `isEligible`), the message is **older than or equal to**
    /// the anchor's own date (an older message must never re-litigate a balance a newer one established),
    /// or the expected and stated balances already agree within tolerance.
    public static func evaluate(
        account: Account,
        priorAnchor: (balance: Money, date: Date)?,
        amount: Money,
        direction: TransactionDirection,
        bankBalance: Money,
        messageDate: Date,
        toleranceMinor: Int64 = 0
    ) -> BalanceAdjustmentAlert? {
        guard isEligible(account) else { return nil }
        guard bankBalance.currency.code == amount.currency.code else { return nil }
        guard let priorAnchor, priorAnchor.balance.currency.code == bankBalance.currency.code else { return nil }
        // Out-of-order / same-instant: never let a message that isn't strictly newer than the existing
        // anchor re-litigate it.
        guard messageDate > priorAnchor.date else { return nil }

        let expectedMinor = priorAnchor.balance.amountMinor + direction.signedMinor(amount.amountMinor)
        let deltaMinor = bankBalance.amountMinor - expectedMinor
        guard abs(deltaMinor) > max(0, toleranceMinor) else { return nil }

        return BalanceAdjustmentAlert(
            accountId: account.id,
            deltaMinor: deltaMinor,
            currencyCode: bankBalance.currency.code,
            newBalanceMinor: bankBalance.amountMinor,
            messageDate: messageDate
        )
    }
}
