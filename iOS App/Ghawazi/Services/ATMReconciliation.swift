// Task 52 — ATM cash reconciliation: track how much of a withdrawn-cash balance is still unaccounted for.
//
// An ATM withdrawal is money that LEFT the bank account but hasn't been categorized into real spending yet
// — it becomes untracked "cash in hand". This pure value type lets the user reconcile that: it sums ATM
// (cash) withdrawals, subtracts cash transactions the user has logged as spent from that cash, and reports
// the remaining unaccounted balance. Deterministic, offline, integer-minor-units, one currency at a time —
// the same discipline as ReportingService/BalanceService. Free-tier: no AI, no network.
import Foundation

/// The reconciled state of withdrawn cash for one currency (Task 52).
public struct CashReconciliation: Hashable, Sendable {
    public let currency: Currency
    /// Total cash pulled from ATMs (debits flagged as cash withdrawals).
    public let withdrawn: Money
    /// Total the user has marked as cash spending (manual cash-out entries).
    public let accountedFor: Money
    /// withdrawn − accountedFor, floored at zero (you can't have negative unaccounted cash; an over-log
    /// just means everything is reconciled).
    public let unaccounted: Money
    public let withdrawalCount: Int

    public var isReconciled: Bool { unaccounted.amountMinor == 0 }

    public init(currency: Currency, withdrawn: Money, accountedFor: Money, unaccounted: Money, withdrawalCount: Int) {
        self.currency = currency
        self.withdrawn = withdrawn
        self.accountedFor = accountedFor
        self.unaccounted = unaccounted
        self.withdrawalCount = withdrawalCount
    }
}

/// Pure ATM-cash reconciliation. Stateless; the caller supplies the transactions and tells us which ones
/// are ATM withdrawals vs. cash spending via small classifier closures (so the rule can evolve without
/// touching this math). Defaults recognize the common Oman-bank "ATM"/"CASH WDL" merchant/raw markers and
/// a dedicated `cashSpend` category id.
public struct ATMReconciliation: Sendable {

    public init() {}

    /// Default heuristic for "is this debit an ATM cash withdrawal": the merchant or raw text mentions ATM
    /// or a cash-withdrawal marker. Word-boundary aware and case-insensitive; deterministic.
    ///
    /// Matching is on whole word tokens, not raw substrings — so a merchant like "Atmosphere Café" (contains
    /// "ATM") or a debit reading "EARLY WITHDRAWAL FEE" is NOT misclassified as an ATM cash withdrawal. Each
    /// marker is a sequence of one or more tokens that must appear consecutively as whole tokens.
    public static func isATMWithdrawal(_ tx: Transaction) -> Bool {
        guard tx.status.affectsBalance && tx.direction == .debit else { return false }
        let hay = ((tx.merchantName ?? "") + " " + (tx.rawMessage ?? "")).uppercased()
        // Multi-token markers only (bare "WITHDRAWAL" dropped: too broad, e.g. "EARLY WITHDRAWAL FEE").
        let markers: [[Substring]] = [
            ["ATM"],
            ["CASH", "WDL"],
            ["CASH", "WITHDRAWAL"],
            ["CASH", "WITHDRAWL"],
            ["\u{0635}\u{0631}\u{0627}\u{0641}"],               // صراف
            ["\u{0633}\u{062D}\u{0628}", "\u{0646}\u{0642}\u{062F}"] // سحب نقد
        ].map { $0.map { Substring($0) } }
        // Tokenize into whole words: split on any non-alphanumeric (keeps Latin + Arabic letters/digits).
        let tokens = hay.split { !$0.isLetter && !$0.isNumber }
        guard !tokens.isEmpty else { return false }
        return markers.contains { marker in
            containsSequence(tokens, marker)
        }
    }

    /// True if `sequence` appears as a consecutive run of whole tokens inside `tokens`.
    private static func containsSequence(_ tokens: [Substring], _ sequence: [Substring]) -> Bool {
        guard !sequence.isEmpty, tokens.count >= sequence.count else { return false }
        for start in 0...(tokens.count - sequence.count) {
            var matched = true
            for offset in 0..<sequence.count where tokens[start + offset] != sequence[offset] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }

    /// Reconcile cash for one currency.
    ///
    /// - `isWithdrawal`: classifies a debit as an ATM cash withdrawal (defaults to `isATMWithdrawal`).
    /// - `isCashSpend`: classifies a debit as cash the user has already logged as spent (e.g. a manual
    ///   transaction tagged to a `cashSpendCategoryId`). These DEBIT the unaccounted pool.
    ///
    /// A transaction that is both (an ATM withdrawal AND tagged as cash spend) counts only as a withdrawal —
    /// it can't simultaneously fund and drain the pool.
    public func reconcile(currency: Currency, transactions: [Transaction],
                          isWithdrawal: (Transaction) -> Bool = ATMReconciliation.isATMWithdrawal,
                          isCashSpend: (Transaction) -> Bool) -> CashReconciliation {
        var withdrawnMinor: Int64 = 0
        var accountedMinor: Int64 = 0
        var count = 0
        for tx in transactions where tx.amount.currency == currency && tx.status.affectsBalance && tx.direction == .debit {
            if isWithdrawal(tx) {
                withdrawnMinor += tx.amount.amountMinor
                count += 1
            } else if isCashSpend(tx) {
                accountedMinor += tx.amount.amountMinor
            }
        }
        let unaccountedMinor = max(0, withdrawnMinor - accountedMinor)
        return CashReconciliation(
            currency: currency,
            withdrawn: Money(amountMinor: withdrawnMinor, currency: currency),
            accountedFor: Money(amountMinor: accountedMinor, currency: currency),
            unaccounted: Money(amountMinor: unaccountedMinor, currency: currency),
            withdrawalCount: count)
    }

    /// Convenience: reconcile using a single cash-spend category id (the common case — a "Cash" category the
    /// user assigns to cash purchases).
    public func reconcile(currency: Currency, transactions: [Transaction], cashSpendCategoryId: UUID?) -> CashReconciliation {
        reconcile(currency: currency, transactions: transactions,
                  isCashSpend: { tx in cashSpendCategoryId != nil && tx.categoryId == cashSpendCategoryId && !Self.isATMWithdrawal(tx) })
    }
}
