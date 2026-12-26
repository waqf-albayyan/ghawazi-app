// Task 50 — "auto-categorize future transactions at this merchant" preference + decision.
//
// When the user categorizes a transaction at a merchant and flips ON "apply to future", every later
// transaction at that merchant should inherit the category automatically — deterministic, offline, no AI.
// This reuses the EXISTING `LearnedRuleStore` learning loop as the persistence + application substrate: the
// toggle simply records the correction so the learner immediately maps merchant→category (instead of
// waiting for the repeat-count threshold). That keeps one source of truth for merchant→category mappings
// rather than a parallel store.
import Foundation

/// The on-device preference for whether "auto-categorize future" defaults ON in the editor (a UI default
/// only — each save still carries the explicit per-transaction choice). Mirrors the `FeatureFlags`
/// `@AppStorage` accessor pattern with a `nonisolated` reader for non-main callers.
public enum AutoCategorizePreference {
    /// UserDefaults key for the editor's default state of the "apply to future" switch.
    nonisolated public static let defaultsKey = "ghawazi.autoCategorizeFuture"

    /// Whether the editor's "apply to future" switch defaults ON. Absent ⇒ OFF (the user opts in per save,
    /// matching the calm-by-default product stance — we don't silently spread a category).
    nonisolated public static func isOn(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: defaultsKey)
    }

    nonisolated public static func setOn(_ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: defaultsKey)
    }
}

/// Pure helper that turns the toggle into concrete actions. Kept separate from any store so it is
/// `Sendable` and unit-testable: given a merchant + chosen category + "apply to future" flag, it returns
/// the learned-rule mutation to perform and the set of EXISTING uncategorized transactions at that merchant
/// that should be back-filled now. The caller (the transaction-edit save path) then persists.
public struct AutoCategorizeFuture: Sendable {

    private let normalizer: MerchantNormalizer
    /// Task 49 — user merchant-alias merges, applied alongside `normalizer` so the back-fill treats two
    /// merged spellings ("STARBUCKS #123" / "Starbucks") as the SAME merchant. Defaults to a fresh load
    /// from the on-device store; a caller that already holds a resolver cached for its lifetime (e.g. the
    /// detail view that constructs this once per save) should pass it in explicitly instead.
    private let resolver: MerchantAliasResolver

    public init(normalizer: MerchantNormalizer = MerchantNormalizer(),
                resolver: MerchantAliasResolver = MerchantAliasStore.loadResolver()) {
        self.normalizer = normalizer
        self.resolver = resolver
    }

    /// The outcome of applying the toggle.
    public struct Plan: Equatable, Sendable {
        /// True when the caller should `LearnedRuleStore.record(merchant:categoryId:)` so future ingests at
        /// this merchant auto-apply the category.
        public let shouldLearnRule: Bool
        /// The canonical merchant key to learn the rule under (nil when the merchant can't be resolved).
        public let merchantKey: String?
        /// Ids of existing transactions at this merchant that currently have NO category and should be
        /// updated to `categoryId` now (back-fill). Empty when the toggle is off or nothing matches.
        public let backfillTransactionIds: [UUID]

        public init(shouldLearnRule: Bool, merchantKey: String?, backfillTransactionIds: [UUID]) {
            self.shouldLearnRule = shouldLearnRule
            self.merchantKey = merchantKey
            self.backfillTransactionIds = backfillTransactionIds
        }

        public static let noop = Plan(shouldLearnRule: false, merchantKey: nil, backfillTransactionIds: [])
    }

    /// Build the plan for assigning `categoryId` to the merchant of `edited`, with `applyToFuture` on/off,
    /// across `allTransactions`.
    ///
    /// - When `applyToFuture` is false → `.noop` (the single transaction is saved by the normal path).
    /// - When true → learn the merchant→category rule AND back-fill every OTHER currently-uncategorized
    ///   transaction at the same canonical merchant. Already-categorized transactions are left alone (we
    ///   never overwrite an explicit user choice).
    public func plan(for edited: Transaction, categoryId: UUID, applyToFuture: Bool,
                     allTransactions: [Transaction]) -> Plan {
        guard applyToFuture else { return .noop }
        guard let raw = edited.merchantName, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .noop
        }
        // ING-09 — key the back-fill (and stored merchantKey) on the SAME folded identity the learning
        // loop uses (`RuleLearner.key(for:)` = `fold(normalize(...))`). Comparing bare `normalize`
        // strings would let a merchant that folds equal but normalizes differently (case/punctuation)
        // be back-filled inconsistently with how the forward learned rule later auto-applies.
        let canonical = normalizer.normalize(raw, applying: resolver)   // readable, alias-resolved canonical name
        let key = MerchantNormalizer.fold(canonical)       // folded matching identity (== RuleLearner.key)
        guard !key.isEmpty else { return .noop }
        let backfill = allTransactions
            .filter { $0.id != edited.id
                && $0.categoryId == nil
                && ($0.merchantName.map { MerchantNormalizer.fold(normalizer.normalize($0, applying: resolver)) } == key) }
            .map(\.id)
        // merchantKey carries the readable canonical (record() re-folds it to the same match key); the
        // back-fill FILTER above is what ING-09 unifies onto the folded identity, not this display field.
        return Plan(shouldLearnRule: true, merchantKey: canonical, backfillTransactionIds: backfill)
    }
}
