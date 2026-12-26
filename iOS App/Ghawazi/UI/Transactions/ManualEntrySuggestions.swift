// Pure helpers that smooth manual entry: recent-merchant quick-pick + learned-category prediction.
import Foundation

/// SwiftUI-free logic behind the manual-entry conveniences (v0.13.6), so it is unit-testable and reusable
/// on Android later. None of it touches the network or AI — recent merchants come from the local store and
/// the category prediction is the deterministic learned-rule lookup.
enum ManualEntrySuggestions {

    /// Distinct, non-empty merchant names from the most recent transactions, newest first, capped at
    /// `limit`. Powers the quick-pick chips so a user re-entering a frequent merchant taps instead of types.
    /// Case-insensitive de-dup keeps the first (most recent) spelling.
    static func recentMerchants(from transactions: [Transaction], limit: Int = 8) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for tx in transactions.sorted(by: { $0.date > $1.date }) {
            guard let raw = tx.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            if seen.insert(raw.lowercased()).inserted {
                out.append(raw)
                if out.count >= limit { break }
            }
        }
        return out
    }

    /// The category the learning loop would assign this merchant, or `nil`. Used to pre-fill the category
    /// the moment a known merchant is entered — the same deterministic rule the ingestion path applies, so
    /// manual entry and automatic intake categorize a merchant identically.
    static func predictedCategory(forMerchant merchant: String, using learner: RuleLearner) -> UUID? {
        let trimmed = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return learner.category(forMerchant: trimmed)
    }
}
