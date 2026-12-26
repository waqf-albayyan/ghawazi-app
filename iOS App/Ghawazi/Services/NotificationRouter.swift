// Feature B — "deep-link taps to the right destination" (transaction detail, or the review queue).
//
// Pure, stateless mapping from a delivered notification's `categoryIdentifier` (== `AlertKind.rawValue`,
// see `NotificationService.makeContent`) + its stable `id` (see `AlertDecision.id`) to what the app
// should show when the user taps it. No UIKit/UserNotifications import here on purpose: this is the
// decoupled decision layer, unit-testable without a real notification response. The host (a
// `UNUserNotificationCenterDelegate`, wired at the composition root) reads the tapped notification's
// `request.content.categoryIdentifier`/`identifier` and asks this router what to do, then performs the
// actual navigation (switch tab / present the review queue / push transaction detail).
import Foundation

/// Where a tapped notification should take the user.
public enum NotificationDestination: Equatable, Sendable {
    /// Open a specific transaction's detail screen.
    case transactionDetail(UUID)
    /// Open the low-confidence review queue.
    case reviewQueue
    /// Nothing specific to navigate to — land on Home (the default/fallback).
    case home

    var tab: NavDestination {
        switch self {
        case .transactionDetail: return .transactions
        case .reviewQueue, .home: return .home
        }
    }
}

public enum NotificationRouter {

    /// Resolve a destination from a delivered/tapped notification's stable identifiers.
    ///
    /// - `categoryIdentifier`: `content.categoryIdentifier`, which `NotificationService.makeContent`
    ///   always sets to `decision.kind.rawValue`.
    /// - `requestIdentifier`: `content`/`request.identifier`, which equals `decision.id` — for
    ///   `.transactionParsed` ("parsed.<uuid>") this carries the transaction id; for every other kind it
    ///   carries no navigable id (a batched digest, a threshold-banded review count, etc.).
    public static func destination(categoryIdentifier: String, requestIdentifier: String) -> NotificationDestination {
        guard let kind = AlertKind(rawValue: categoryIdentifier) else { return .home }
        switch kind {
        case .parseNeedsReview, .reviewQueueNudge:
            return .reviewQueue
        case .transactionParsed:
            guard let uuid = transactionId(from: requestIdentifier, prefix: "parsed.") else { return .home }
            return .transactionDetail(uuid)
        case .largeTransaction:
            guard let uuid = transactionId(from: requestIdentifier, prefix: "large.") else { return .home }
            return .transactionDetail(uuid)
        case .unusualSpend:
            guard let uuid = transactionId(from: requestIdentifier, prefix: "unusual.") else { return .home }
            return .transactionDetail(uuid)
        case .salaryReceived:
            guard let uuid = transactionId(from: requestIdentifier, prefix: "salary.") else { return .home }
            return .transactionDetail(uuid)
        case .duplicateDetected, .untrackedBalanceChange, .plannedPaymentReminder, .spendDigest:
            return .home
        }
    }

    /// Strip a known prefix and parse the remainder as a `UUID`. Defensive: any unexpected shape (a
    /// future id-format change, a malformed/foreign identifier) resolves to `nil` — the caller falls
    /// back to `.home` rather than crash or navigate somewhere wrong.
    private static func transactionId(from identifier: String, prefix: String) -> UUID? {
        guard identifier.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(prefix.count)))
    }
}
