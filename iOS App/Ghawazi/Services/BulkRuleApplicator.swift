// Advanced (#110): apply a rule (or direction override) retroactively to existing transactions.
import Foundation

/// Computes which existing transactions a deterministic rule would change, and returns the **edited
/// copies** — without persisting anything. Persistence is the caller's job (it loops the returned
/// transactions through `TransactionRepository.update`), so this stays a pure, offline, testable value
/// type with no storage or AI dependency.
///
/// "Rule-to-history" closes the gap where a learned/authored rule only affects *future* transactions:
/// a power user who just created "Carrefour → Groceries" can sweep it back over the months of
/// already-recorded Carrefour rows. The same engine retro-applies a per-merchant direction override
/// (#111). Matching reuses `MerchantNormalizer.fold` so it is identical to the forward path.
public struct BulkRuleApplicator: Sendable {

    public init() {}

    /// One previewed change: the transaction before, and the copy after the rule is applied.
    public struct Change: Hashable, Sendable, Identifiable {
        public let before: Transaction
        public let after: Transaction
        public var id: UUID { before.id }
        public init(before: Transaction, after: Transaction) {
            self.before = before
            self.after = after
        }
    }

    // MARK: - merchant → category

    /// The transactions a "merchant → category" rule would re-categorize: those whose merchant matches
    /// `merchant` (folded) and whose current `categoryId` differs from the target. Returns the changes
    /// (before/after) so the UI can show a count/preview before the user confirms. A transaction already
    /// in the target category is skipped (no needless write).
    public func categoryChanges(
        merchant: String,
        categoryId: UUID,
        in transactions: [Transaction]
    ) -> [Change] {
        let key = MerchantNormalizer.fold(merchant)
        guard !key.isEmpty else { return [] }
        return transactions.compactMap { tx in
            // Cheap guard first: skip rows already in the target category before paying for the
            // expensive `fold` (Arabic-aware, allocates + scans per char) on their merchant name.
            guard tx.categoryId != categoryId else { return nil }
            guard let name = tx.merchantName, MerchantNormalizer.fold(name) == key else { return nil }
            var after = tx
            after.categoryId = categoryId
            return Change(before: tx, after: after)
        }
    }

    // MARK: - merchant → direction (#111 retro-apply)

    /// The transactions a per-merchant direction override would flip: those whose merchant matches and
    /// whose current direction differs from `direction`.
    public func directionChanges(
        merchant: String,
        direction: TransactionDirection,
        in transactions: [Transaction]
    ) -> [Change] {
        let key = MerchantNormalizer.fold(merchant)
        guard !key.isEmpty else { return [] }
        return transactions.compactMap { tx in
            // Cheap guard first: skip rows already in the target direction before paying for the
            // expensive `fold` (Arabic-aware, allocates + scans per char) on their merchant name.
            guard tx.direction != direction else { return nil }
            guard let name = tx.merchantName, MerchantNormalizer.fold(name) == key else { return nil }
            return Change(before: tx, after: Self.withDirection(tx, direction))
        }
    }

    static func withDirection(_ tx: Transaction, _ direction: TransactionDirection) -> Transaction {
        tx.withDirection(direction)
    }

    // MARK: - generic Rule entry point

    /// Apply a deterministic `Rule` to history. Only `merchantToCategory` rules produce history changes
    /// (a `senderToAccount` rule keys on the SMS sender, which a stored transaction no longer carries,
    /// so it has nothing to retro-match). Returns the would-be changes, unpersisted.
    public func changes(for rule: Rule, in transactions: [Transaction]) -> [Change] {
        switch rule.type {
        case .merchantToCategory:
            guard let categoryId = rule.categoryId else { return [] }
            return categoryChanges(merchant: rule.pattern, categoryId: categoryId, in: transactions)
        case .senderToAccount:
            return []
        }
    }
}
