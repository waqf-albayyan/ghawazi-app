// A low-confidence parse result queued for the user to confirm or correct.
import Foundation

/// Lifecycle of a review item — drives badge visibility and queue inclusion.
/// String raw values are fixed: changing them breaks persisted data.
public enum ReviewStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case pending   = "pending"    // awaiting user action
    case confirmed = "confirmed"  // user accepted the parse as-is
    case corrected = "corrected"  // user edited one or more fields
    case dismissed = "dismissed"  // user chose to ignore without editing
}

/// A queued item surfacing a low-confidence transaction for user review.
///
/// `transactionId` points to the tentative `Transaction` already written to the store.
/// The transaction is valid and queryable immediately; review only refines it.
/// `parseResult` is retained so the detail screen can show what the parser extracted and
/// explain where uncertainty arose.
public struct ReviewItem: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let transactionId: UUID
    public let parseResult: ParseResult
    public var status: ReviewStatus
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        transactionId: UUID,
        parseResult: ParseResult,
        status: ReviewStatus = .pending,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.transactionId = transactionId
        self.parseResult = parseResult
        self.status = status
        self.createdAt = createdAt
    }

    public var isPending: Bool { status == .pending }
    public var isResolved: Bool { status != .pending }
}
