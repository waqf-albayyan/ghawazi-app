// Whether a parsed/stored transaction actually moved money, was rejected, or undoes an earlier one.
import Foundation

/// The settlement state of a transaction, orthogonal to its `TransactionDirection`.
///
/// Real bank alerts include events that are **not** a plain money movement:
///   - a **declined** card attempt ("تم رفض … رصيدك غير كاف" / "transaction declined") — money did *not*
///     leave the account, so it must never become a phantom debit;
///   - a **reversal** ("fund transfer … has been reversed and credited") — real money returning, stored as a
///     `.credit` whose `status` distinguishes it from ordinary income.
///
/// `posted` is the default for every normal transaction and for legacy rows that predate this field, so the
/// addition is backward-compatible. String raw values are fixed — changing them breaks persisted data.
public enum TransactionStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case posted   = "posted"     // money moved as described (the default)
    case declined = "declined"   // attempt rejected; no money moved
    case unpaid   = "unpaid"     // bill/obligation not yet settled; no money moved
    case reversed = "reversed"   // undoes an earlier debit/credit (stored as the opposite direction)
    public var affectsBalance: Bool { self == .posted || self == .reversed }
}
