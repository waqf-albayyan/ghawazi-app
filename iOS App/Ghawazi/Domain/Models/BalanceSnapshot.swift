// A point-in-time balance reading captured from a parsed message, per account.
import Foundation

/// A balance figure extracted from an SMS or statement and pinned to a moment in time.
///
/// Snapshots are additive — they do not replace each other. The most recent snapshot
/// per account is used for "current balance" display when running-total calculation
/// is not possible (e.g. account history is incomplete).
public struct BalanceSnapshot: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let accountId: UUID
    public let balance: Money
    public let capturedAt: Date      // timestamp from the message, not ingestion time
    public let source: ImportSource

    public init(
        id: UUID = UUID(),
        accountId: UUID,
        balance: Money,
        capturedAt: Date,
        source: ImportSource
    ) {
        self.id = id
        self.accountId = accountId
        self.balance = balance
        self.capturedAt = capturedAt
        self.source = source
    }
}
