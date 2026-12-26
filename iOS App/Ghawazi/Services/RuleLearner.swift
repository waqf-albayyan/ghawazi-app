// Turns repeated user edits into deterministic rules (e.g. merchant -> category).
import Foundation

/// Watches user merchant→category corrections and, once the *same* mapping is made `threshold` times,
/// promotes it to a deterministic learned `Rule` (v0.7.5). Learned rules let the app categorize a
/// recurring merchant on its own next time — cutting review and AI dependence — with **no AI and no
/// network**: matching uses the same normalize-then-fold the deterministic merchant cleanup uses, so a
/// learned rule is as transparent and offline as any hand-written one.
///
/// A value type with `mutating` recording (mirrors `DuplicateLedger`): the tallies + learned rules are
/// small and serializable, so a host can persist and reload them. Internal because it leans on the
/// internal `MerchantNormalizer`.
struct RuleLearner: Sendable {

    /// Identical corrections required before a rule is learned. Clamped to ≥1.
    let threshold: Int
    /// Learned rules, highest priority / most recent first (see `insertLearnedRule`/`recordCorrection`).
    var rules: [Rule] = []
    /// Not-yet-promoted correction tallies, keyed by (merchant, category). Persisted alongside `rules`
    /// (see the `Codable` extension below) so the threshold survives a relaunch.
    private var tallies: [Tally: Int] = [:]
    private let normalizer: MerchantNormalizer
    /// Task 49 — user merchant-alias merges, applied on top of the built-in normalizer so the tally/rule
    /// key follows a user's explicit merge (e.g. "STARBUCKS #123" merged into "Starbucks" tallies and
    /// matches as one merchant). Not persisted (mirrors `normalizer`): `Codable` decode always uses the
    /// default, which re-reads the on-device alias store. That is one small file read per `RuleLearner`
    /// load/record — the same granularity `LearnedRuleStore` already pays for the rules/tallies file
    /// itself — not a per-row cost, so no extra caching is needed here.
    private let resolver: MerchantAliasResolver

    init(threshold: Int = 2, normalizer: MerchantNormalizer = MerchantNormalizer(),
         resolver: MerchantAliasResolver = MerchantAliasStore.loadResolver()) {
        self.threshold = max(1, threshold)
        self.normalizer = normalizer
        self.resolver = resolver
    }

    private struct Tally: Hashable {
        let merchantKey: String
        let categoryId: UUID
    }

    // MARK: - Learning

    /// Record one user correction (a transaction's merchant assigned to `categoryId`). Returns the
    /// rule just learned when this correction reaches the threshold, otherwise `nil`. Re-confirming a
    /// mapping that is already a learned rule is a no-op.
    @discardableResult
    mutating func recordCorrection(merchant: String, categoryId: UUID, at date: Date = Date()) -> Rule? {
        guard let merchantKey = key(for: merchant) else { return nil }

        // Already learned exactly this mapping → nothing to do.
        if let existing = learnedRule(forKey: merchantKey), existing.categoryId == categoryId {
            return nil
        }

        let tally = Tally(merchantKey: merchantKey, categoryId: categoryId)
        let count = (tallies[tally] ?? 0) + 1
        tallies[tally] = count
        guard count >= threshold else { return nil }

        // Promote. A newer repeated mapping replaces any prior rule for the same merchant.
        let rule = Rule.learnedMerchantToCategory(
            merchant: normalizer.normalize(merchant, applying: resolver),   // store the canonical, alias-resolved name as pattern
            categoryId: categoryId,
            createdAt: date
        )
        rules.removeAll { MerchantNormalizer.fold($0.pattern) == merchantKey }
        rules.insert(rule, at: 0)
        tallies[tally] = nil   // consumed — don't re-emit on the next identical correction
        return rule
    }

    /// Inject an already-formed learned rule directly (no tally threshold) — the **cold-start seed**
    /// path (v0.13.6). A starter merchant→category map is promoted at low priority so the app can
    /// categorize common merchants on day one, before the user has corrected anything; a real user
    /// correction (priority 0) later wins over a seed (priority < 0) via `category(forMerchant:)`.
    /// Dedups by merchant key like the promote path, so re-seeding is idempotent and a user rule is
    /// never duplicated by a seed.
    mutating func insertLearnedRule(_ rule: Rule) {
        guard rule.type == .merchantToCategory else { return }
        let merchantKey = MerchantNormalizer.fold(rule.pattern)
        guard !merchantKey.isEmpty else { return }
        // ING-23 — never clobber a higher-priority (e.g. user, priority 0) rule with a lower-priority
        // seed (priority < 0). If any existing rule for this key already out-prioritizes the incoming
        // one, the seed could never win via `category(forMerchant:)` anyway, so skip it entirely rather
        // than delete the user's mapping. Only remove rules of equal-or-lower priority before inserting.
        let existing = rules.filter { MerchantNormalizer.fold($0.pattern) == merchantKey }
        if existing.contains(where: { $0.priority > rule.priority }) { return }
        rules.removeAll { MerchantNormalizer.fold($0.pattern) == merchantKey }
        rules.insert(rule, at: 0)
    }

    /// Remove a learned rule by id — backs the advanced-mode "review/remove learned rules" list so a
    /// user can undo a wrong mapping the app picked up. Returns whether anything was removed.
    @discardableResult
    mutating func forget(ruleId: UUID) -> Bool {
        let before = rules.count
        rules.removeAll { $0.id == ruleId }
        return rules.count != before
    }

    // MARK: - Applying ("next time")

    /// The learned category for a merchant, or `nil` if none — the "apply next time" path. Highest
    /// priority, then most recent, wins (there is normally one learned rule per merchant).
    ///
    /// 2026-07-31 audit fix: a rule's stored `pattern` is the canonical, alias-resolved name **at the
    /// time it was learned** — but a user can merge merchant aliases (`MerchantAliasStore.merge`)
    /// *after* a rule is learned, renaming the canonical spelling. Comparing the stored pattern's RAW
    /// fold against the incoming merchant's freshly-resolved key (as this used to) silently orphaned
    /// the rule the moment its merchant's canonical name changed — the rule stopped applying, with no
    /// error, for even the exact raw string that taught it. Re-resolving the stored pattern through
    /// `key(for:)` (the SAME normalize-then-fold-through-the-live-resolver path the incoming merchant
    /// goes through) makes a learned rule follow a later alias merge instead of going stale.
    func category(forMerchant merchant: String) -> UUID? {
        guard let merchantKey = key(for: merchant) else { return nil }
        return rules
            .filter { $0.type == .merchantToCategory && key(for: $0.pattern) == merchantKey }
            .max { lhs, rhs in
                lhs.priority != rhs.priority ? lhs.priority < rhs.priority : lhs.createdAt < rhs.createdAt
            }?
            .categoryId
    }

    // MARK: - Helpers

    /// Case/diacritic-insensitive key for a merchant: normalize (canonicalize known aliases + any
    /// user-authored merge from `resolver`), then fold. `nil` for blank/uninformative input — we never
    /// learn a rule for an empty merchant.
    private func key(for merchant: String) -> String? {
        let folded = MerchantNormalizer.fold(normalizer.normalize(merchant, applying: resolver))
        return folded.isEmpty ? nil : folded
    }

    private func learnedRule(forKey merchantKey: String) -> Rule? {
        rules.first { $0.type == .merchantToCategory && MerchantNormalizer.fold($0.pattern) == merchantKey }
    }
}

// MARK: - Persistence (v0.13.6 — the self-feeding loop survives relaunches)

/// `Codable` so the whole learner — **learned rules and the not-yet-promoted tallies** — can be
/// persisted by `LearnedRuleStore` and reloaded at launch. Persisting the *tallies* (not just the
/// rules) is what makes the loop work across cold starts: one correction today plus an identical one
/// after a relaunch still reaches the threshold and promotes a rule. The `normalizer` is not encoded —
/// it is stateless config, rebuilt with its default on decode.
extension RuleLearner: Codable {
    private enum CodingKeys: String, CodingKey { case threshold, rules, tallies }

    /// Flattened tally entry (the live `[Tally: Int]` map isn't directly `Codable` because `Tally` is
    /// private); encoded as an array and rebuilt into the map on decode.
    private struct TallyCount: Codable {
        let merchantKey: String
        let categoryId: UUID
        let count: Int
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let threshold = try container.decodeIfPresent(Int.self, forKey: .threshold) ?? 2
        let rules = try container.decodeIfPresent([Rule].self, forKey: .rules) ?? []
        let tallyList = try container.decodeIfPresent([TallyCount].self, forKey: .tallies) ?? []
        self.init(threshold: threshold)
        self.rules = rules
        for entry in tallyList {
            tallies[Tally(merchantKey: entry.merchantKey, categoryId: entry.categoryId)] = entry.count
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(threshold, forKey: .threshold)
        try container.encode(rules, forKey: .rules)
        let tallyList = tallies.map {
            TallyCount(merchantKey: $0.key.merchantKey, categoryId: $0.key.categoryId, count: $0.value)
        }
        try container.encode(tallyList, forKey: .tallies)
    }
}
