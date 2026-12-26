// Defines the selectable balance scopes the user can view (per account, combined cash, combined all, custom).
import Foundation

/// What set of accounts a balance figure covers. Balance meaning is user-selectable rather than
/// forced into one interpretation (product truth: "balance presentation must be user-selectable").
///
/// `resolve(against:)` turns a scope into the concrete accounts it includes — the single place that
/// defines each scope's membership, so the service and any UI agree.
public enum BalanceScope: Hashable, Sendable {
    /// One specific account or card (included even if archived — the user named it explicitly).
    case account(UUID)
    /// Every cash-type wallet (archived ones excluded).
    case combinedCash
    /// Every active account (archived ones excluded).
    case combinedAll
    /// An explicit user-selected set of accounts (each included if it still exists).
    case custom([UUID])
}

public extension BalanceScope {

    /// The accounts this scope covers, drawn from `accounts`.
    ///
    /// Aggregate scopes (`combinedCash`, `combinedAll`) drop archived accounts to match how the
    /// account list hides them. Explicit scopes (`account`, `custom`) keep an account even when
    /// archived, because the user referred to it by id.
    func resolve(against accounts: [Account]) -> [Account] {
        switch self {
        case .account(let id):
            return accounts.filter { $0.id == id }
        case .combinedCash:
            return accounts.filter { $0.type == .cash && !$0.isArchived }
        case .combinedAll:
            return accounts.filter { !$0.isArchived }
        case .custom(let ids):
            let wanted = Set(ids)
            return accounts.filter { wanted.contains($0.id) }
        }
    }
}

extension BalanceScope: Identifiable {
    /// Stable, order-independent identity — usable as a SwiftUI selection tag and in tests.
    public var id: String {
        switch self {
        case .account(let id): return "account:\(id.uuidString)"
        case .combinedCash:    return "combinedCash"
        case .combinedAll:     return "combinedAll"
        case .custom(let ids): return "custom:" + ids.map(\.uuidString).sorted().joined(separator: ",")
        }
    }
}
