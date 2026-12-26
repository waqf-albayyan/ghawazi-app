// Whether a transaction moves money out of (debit) or into (credit) an account.
import Foundation

/// String raw values are fixed — changing them breaks persisted data.
public enum TransactionDirection: String, Codable, Hashable, Sendable, CaseIterable {
    case debit  = "debit"
    case credit = "credit"
    /// T1 — an internal move between the user's own accounts. Balance-/spend-/income-neutral:
    /// it must never count as spending or income in reports, balances, or insights. The actual
    /// money movement is modeled by the two real legs (linked via `linkedTransferId`, T4) or is
    /// purely informational for a single manual entry.
    case transfer = "transfer"

    /// The opposite money flow.
    ///
    /// Used by refund/reversal handling (ACC-10): a "reversal of <debit>" inverts the original
    /// flow, so the parser flips the *base* direction rather than echoing the verb embedded in
    /// the message text (a "reversal of a debit" is a credit, not a fresh debit). Raw values are
    /// unchanged, so persisted data is unaffected. A transfer's opposite is still a transfer.
    public var inverted: TransactionDirection {
        switch self {
        case .debit:    return .credit
        case .credit:   return .debit
        case .transfer: return .transfer
        }
    }

    /// Sign a positive magnitude for running-balance / signed-total arithmetic:
    /// negative for debits, positive for credits, **zero for transfers** (neutral).
    /// Centralizes the sign rule so callers can't silently treat a transfer as a credit.
    public func signedMinor(_ magnitudeMinor: Int64) -> Int64 {
        // SEC-361: debug-only invariant. Callers must pass a non-negative *magnitude*; a
        // negative value here would flip the applied sign (a debit reads as a credit-shaped
        // total), which is exactly the silent direction bug this guard is meant to catch.
        // Release builds keep the current behavior — assertions compile out.
        assert(magnitudeMinor >= 0, "signedMinor expects a non-negative magnitude, got \(magnitudeMinor)")
        switch self {
        case .debit:    return -magnitudeMinor
        case .credit:   return magnitudeMinor
        case .transfer: return 0
        }
    }
}
