// Deterministically normalizes merchant names using known aliases (no AI).
import Foundation

/// Turns the noisy merchant text banks put in SMS ("LULU HYPERMARKET BARKA OM", "OMAN OIL STN 14")
/// into a clean canonical display name ("Lulu Hypermarket", "OmanOil") using a fixed alias table.
///
/// Fully deterministic and offline — this is the free-tier path; AI merchant cleanup (Stage 7) only
/// ever augments it. Matching is **token-aware**: a raw string matches an alias only when the alias
/// appears as a run of whole, space-delimited tokens, so `OMAN` never matches `OMANTEL`. Unknown
/// merchants fall through to a light cleanup (trim + collapse internal whitespace) with their casing
/// preserved — we never invent a name we don't recognise.
public struct MerchantNormalizer: Sendable {

    /// One canonical name and the raw aliases that should map to it. Aliases are matched
    /// case- and diacritic-insensitively after folding; they may be multi-word ("OMAN OIL").
    public struct Rule: Equatable, Sendable {
        let canonical: String
        let aliases: [String]

        public init(_ canonical: String, _ aliases: [String]) {
            self.canonical = canonical
            self.aliases = aliases
        }
    }

    private let rules: [Rule]

    /// PE-033: precomputed first-token index. Each folded alias is bucketed by its **first** folded
    /// token, paired with a padded form (`" "+folded+" "`) and the rule's canonical name. `normalize`
    /// then probes only the buckets for tokens actually present in the raw string instead of rescanning
    /// the whole ~60-rule × multi-alias table for every ingested/edited txn (was O(rules×aliases)).
    ///
    /// NF-090's Arabic letterform fold is applied **here, once, at index-build time** (via `fold`, which
    /// now also calls `TemplateRegex.foldArabicForMatch`) rather than as a per-call extra pass — so the
    /// folding cost is paid once, not per merchant (resolves the C30 tension between PE-033 and NF-090).
    private struct IndexedAlias {
        let padded: String      // " " + folded alias + " "
        let canonical: String
    }
    private let aliasIndex: [String: [IndexedAlias]]
    /// Rules are evaluated in declaration order, so first-listed wins on overlap. To preserve that under
    /// the index, every indexed alias carries the rule's original position and matches are resolved by it.
    private let aliasOrder: [String: Int]   // padded alias -> rule index (lower = higher priority)

    public init(rules: [Rule] = MerchantNormalizer.defaultRules) {
        self.rules = rules

        // PERF-018: the fold+bucket index is expensive to build (O(rules×aliases) with per-alias
        // Arabic folding). The common case — the default rule table — is instantiated repeatedly
        // (once per detail view / categorizer / rule learner / insights), so reuse a single
        // precomputed index for it instead of rebuilding on every `MerchantNormalizer()`.
        if rules == MerchantNormalizer.defaultRules {
            self.aliasIndex = MerchantNormalizer.defaultIndex.aliasIndex
            self.aliasOrder = MerchantNormalizer.defaultIndex.aliasOrder
        } else {
            let built = MerchantNormalizer.buildIndex(rules)
            self.aliasIndex = built.aliasIndex
            self.aliasOrder = built.aliasOrder
        }
    }

    /// Builds the first-token index + priority map for a rule set. Pure function of `rules`.
    private static func buildIndex(_ rules: [Rule]) -> (aliasIndex: [String: [IndexedAlias]], aliasOrder: [String: Int]) {
        var index: [String: [IndexedAlias]] = [:]
        var order: [String: Int] = [:]
        for (ruleIdx, rule) in rules.enumerated() {
            for alias in rule.aliases where !alias.isEmpty {
                let folded = Self.fold(alias)
                guard !folded.isEmpty else { continue }
                let firstToken = folded.prefix { $0 != " " }
                let key = String(firstToken)
                let padded = " " + folded + " "
                index[key, default: []].append(IndexedAlias(padded: padded, canonical: rule.canonical))
                if order[padded] == nil { order[padded] = ruleIdx }
            }
        }
        return (index, order)
    }

    /// Precomputed index for `defaultRules`, built once and shared across all default instances.
    private static let defaultIndex = MerchantNormalizer.buildIndex(MerchantNormalizer.defaultRules)

    /// Canonical name for a raw merchant string. Returns "" for empty/whitespace input; returns a
    /// cleaned passthrough (original casing, collapsed whitespace) when no alias matches.
    public func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let foldedRaw = Self.fold(trimmed)
        guard !foldedRaw.isEmpty else { return Self.collapseWhitespace(trimmed) }
        let paddedRaw = " " + foldedRaw + " "

        // Probe only the buckets for tokens that actually appear in the raw string. A multi-word alias is
        // keyed by its first token, so testing each raw token against the index finds it wherever it sits.
        // Preserve declaration-order priority: the lowest rule index wins across all candidate buckets.
        var bestRuleIndex = Int.max
        var bestCanonical: String?
        for token in foldedRaw.split(separator: " ") {
            guard let bucket = aliasIndex[String(token)] else { continue }
            for candidate in bucket where paddedRaw.contains(candidate.padded) {
                let rank = aliasOrder[candidate.padded] ?? Int.max
                if rank < bestRuleIndex {
                    bestRuleIndex = rank
                    bestCanonical = candidate.canonical
                }
            }
        }
        if let bestCanonical { return bestCanonical }
        return Self.collapseWhitespace(trimmed)
    }

    /// Normalize, then apply the user's alias merges (Task 49) on top so a user merge always wins over the
    /// built-in table. Pass a resolver from `MerchantAliasStore.loadResolver()`.
    public func normalize(_ raw: String, applying resolver: MerchantAliasResolver) -> String {
        let base = normalize(raw)
        return resolver.canonical(for: base) ?? resolver.canonical(for: raw) ?? base
    }

    /// Optional convenience: `nil`/blank in → `nil` out; otherwise the normalized name.
    public func normalize(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return normalize(raw)
    }

    // MARK: - Folding helpers

    /// Uppercased, diacritic-stripped, with every non-alphanumeric run reduced to a single space.
    /// This is the matching key for both raw text and aliases.
    ///
    /// NF-090: also folds Arabic **letterform** variants (أ/إ/آ/ٱ→ا, ى→ي, ة→ه, tatweel/superscript-alef
    /// dropped) by first passing through the parser's `TemplateRegex.foldArabicForMatch`, so "احمد"
    /// matches "أحمد" in alias matching and free-text search. The ASCII fast path inside
    /// `foldArabicForMatch` keeps the common Latin-merchant case allocation-free.
    public static func fold(_ s: String) -> String {
        let unified = TemplateRegex.foldArabicForMatch(s)
        let stripped = unified.folding(options: .diacriticInsensitive, locale: nil).uppercased()
        var out = ""
        var pendingSpace = false
        for ch in stripped {
            if ch.isLetter || ch.isNumber {
                if pendingSpace { out.append(" "); pendingSpace = false }
                out.append(ch)
            } else if !out.isEmpty {
                pendingSpace = true
            }
        }
        return out
    }

    /// Trim + collapse internal whitespace, preserving original casing (for unknown merchants).
    static func collapseWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            .joined(separator: " ")
    }

    // MARK: - Default alias table

    /// Starter aliases skewed to Oman + common online merchants. Deterministic config, not a product
    /// lock — extend freely; later microstages can learn rules from user edits (v0.7.5).
    ///
    /// Token-aware matching (see `normalize`) means a single-word alias only matches that whole word,
    /// so short aliases like "TSC"/"MSFT" never get swallowed by a longer token. Expanded in v0.11.1+
    /// with more real Oman/Gulf retailers, fuel, telcos, delivery, and common global card merchants;
    /// the real-world hit list grows as TestFlight surfaces unrecognised merchants (Stage 11).
    public static let defaultRules: [Rule] = [
        // Grocery / hypermarkets
        Rule("Lulu Hypermarket", ["LULU", "LULU HYPERMARKET"]),
        Rule("Carrefour",        ["CARREFOUR"]),
        Rule("Nesto",            ["NESTO"]),
        Rule("Spar",             ["SPAR"]),
        Rule("Sultan Center",    ["SULTAN CENTER", "SULTAN CENTRE", "TSC"]),
        Rule("Khimji's Mart",    ["KHIMJIS MART", "KHIMJIS", "KHIMJI"]),
        Rule("Al Meera",         ["AL MEERA", "ALMEERA"]),
        // Fuel
        Rule("OmanOil",          ["OMANOIL", "OMAN OIL"]),
        Rule("Shell",            ["SHELL"]),
        Rule("Al Maha",          ["AL MAHA", "ALMAHA"]),
        // Telco / utilities
        Rule("Omantel",          ["OMANTEL"]),
        Rule("Ooredoo",          ["OOREDOO"]),
        Rule("Vodafone",         ["VODAFONE"]),
        // Pharmacy
        Rule("Life Pharmacy",    ["LIFE PHARMACY"]),
        Rule("Muscat Pharmacy",  ["MUSCAT PHARMACY"]),
        // Delivery / ride-hailing
        Rule("Talabat",          ["TALABAT"]),
        Rule("Careem",           ["CAREEM"]),
        Rule("Uber",             ["UBER"]),
        Rule("Marsool",          ["MARSOOL"]),
        // Online / marketplaces
        Rule("Amazon",           ["AMAZON", "AMZN"]),
        Rule("Noon",             ["NOON"]),
        Rule("SHEIN",            ["SHEIN"]),
        Rule("AliExpress",       ["ALIEXPRESS"]),
        // Subscriptions / big tech
        Rule("Apple",            ["APPLE", "ITUNES", "APPLE COM BILL"]),
        Rule("Google",           ["GOOGLE", "GOOGLE PLAY"]),
        Rule("Microsoft",        ["MICROSOFT", "MSFT"]),
        Rule("PayPal",           ["PAYPAL"]),
        Rule("Netflix",          ["NETFLIX"]),
        Rule("Spotify",          ["SPOTIFY"]),
        // Food & coffee
        Rule("Starbucks",        ["STARBUCKS"]),
        Rule("KFC",              ["KFC"]),
        Rule("McDonald's",       ["MCDONALDS", "MC DONALDS"]),
        Rule("Burger King",      ["BURGER KING"]),
        Rule("Pizza Hut",        ["PIZZA HUT"]),
        Rule("Domino's",         ["DOMINOS", "DOMINO S"]),
        Rule("Tim Hortons",      ["TIM HORTONS"]),
        Rule("Costa Coffee",     ["COSTA COFFEE", "COSTA"]),
        Rule("Subway",           ["SUBWAY"]),
        Rule("Dunkin",           ["DUNKIN", "DUNKIN DONUTS"]),
        Rule("Hardees",          ["HARDEES"]),
        Rule("Papa Johns",       ["PAPA JOHNS"]),
        Rule("Texas Chicken",    ["TEXAS CHICKEN"]),
        Rule("Caribou Coffee",   ["CARIBOU COFFEE", "CARIBOU"]),
        // More Oman/Gulf grocery & hypermarkets (v0.13.7 — curated, multi-word/distinctive to stay safe)
        Rule("Grand Hyper",      ["GRAND HYPER", "GRANDHYPER"]),
        Rule("Al Fair",          ["AL FAIR", "ALFAIR"]),
        Rule("Safeer",           ["SAFEER HYPERMARKET", "SAFEER HYPER", "SAFEER"]),
        // Retail / shopping
        Rule("Centrepoint",      ["CENTREPOINT", "CENTRE POINT"]),
        Rule("Jarir",            ["JARIR BOOKSTORE", "JARIR"]),
        Rule("Sharaf DG",        ["SHARAF DG"]),
        Rule("Home Centre",      ["HOME CENTRE", "HOMECENTRE"]),
        Rule("Max Fashion",      ["MAX FASHION"]),
        Rule("Babyshop",         ["BABYSHOP"]),
        Rule("Namshi",           ["NAMSHI"]),
        // Pharmacy
        Rule("Aster Pharmacy",   ["ASTER PHARMACY"]),
        // Cinemas / entertainment
        Rule("VOX Cinemas",      ["VOX CINEMAS"]),
        Rule("Novo Cinemas",     ["NOVO CINEMAS"]),
        // Airlines / travel
        Rule("Oman Air",         ["OMAN AIR", "OMANAIR"]),
        Rule("SalamAir",         ["SALAMAIR", "SALAM AIR"]),
    ]
}
