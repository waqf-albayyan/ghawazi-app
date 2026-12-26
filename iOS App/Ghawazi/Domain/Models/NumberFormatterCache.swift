// Thread-safe, LRU-bounded NumberFormatter cache backing Money.displayString — formatter allocation is
// expensive and displayString is called on every list row, so we reuse instances keyed by configuration.
import Foundation

/// A thread-safe, LRU-bounded cache for `NumberFormatter` instances.
/// Instantiating `NumberFormatter` is notoriously expensive in Swift; caching them by their
/// configuration dramatically improves performance in lists and loops where `displayString` is
/// called frequently.
///
/// Thread-safe via `NSLock`. All public methods acquire the lock for the full operation.
internal final class LRUNumberFormatterCache: @unchecked Sendable {
    static let shared = LRUNumberFormatterCache(limit: 16)

    private struct CacheKey: Hashable {
        let locale: Locale
        let showCode: Bool
        let currencyCode: String
        let scale: Int
    }

    private let lock = NSLock()
    private let limit: Int
    private var storage: [CacheKey: NumberFormatter] = [:]
    private var recency: [CacheKey] = []

    init(limit: Int) {
        self.limit = Swift.max(1, limit)
    }

    func format(amount: Decimal, locale: Locale, showCode: Bool, currencyCode: String, scale: Int) -> String? {
        let key = CacheKey(locale: locale, showCode: showCode, currencyCode: currencyCode, scale: scale)
        lock.lock()
        defer { lock.unlock() }

        let formatter: NumberFormatter
        if let cached = storage[key] {
            if let index = recency.firstIndex(of: key) {
                recency.remove(at: index)
                recency.append(key)
            }
            formatter = cached
        } else {
            formatter = NumberFormatter()
            formatter.locale = locale
            // Set numberStyle/currencyCode first: numberStyle = .currency applies the currency's
            // CLDR default fraction digits, which would overwrite our explicit scale if set afterward.
            if showCode {
                formatter.numberStyle = .currency
                formatter.currencyCode = currencyCode
            } else {
                formatter.numberStyle = .decimal
            }
            formatter.minimumFractionDigits = scale
            formatter.maximumFractionDigits = scale
            formatter.usesGroupingSeparator = true

            storage[key] = formatter
            recency.append(key)

            if recency.count > limit {
                let oldest = recency.removeFirst()
                storage.removeValue(forKey: oldest)
            }
        }

        return formatter.string(from: amount as NSDecimalNumber)
    }
}
