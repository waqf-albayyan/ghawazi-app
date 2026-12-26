// Multi-home-currency switch (Advanced): the user's base currency, with a small known set + resolver.
import Foundation

/// Resolves the user's HOME currency — the base everything FX-related converts back to (foreign-fee
/// estimate, trip "back home" view). Default OMR (Oman-first). A nonisolated UserDefaults mirror so the
/// background ingestion path and pure services can read it without a live `FeatureFlags` instance.
///
/// "Advanced" feature: switching the home currency is offered behind the advanced-mode toggle, because
/// it reshapes every FX figure and most users in the launch market stay on OMR. The switch itself
/// changes only *presentation/aggregation base* — it never converts stored money (each transaction keeps
/// its own currency); conversion stays explicit through `FXConverter`.
public enum HomeCurrency {

    public static let defaultsKey = "ghawazi.homeCurrencyCode"

    /// The launch-market default. Oman-first.
    public static let defaultCode = "OMR"

    /// A curated, ordered set of plausible home currencies for the picker (launch markets + common travel
    /// destinations). Not exhaustive — `Currency(code:)` accepts any ISO code the user types elsewhere.
    /// M-03: filtered by `hasKnownScale` so the picker can never offer a code `set(_:)` would silently
    /// refuse (a code without a known minor-unit scale is a scale hazard — see `set`'s doc comment).
    /// Every code below currently resolves, but the filter keeps that invariant true if this list grows.
    public static let suggestedCodes: [String] = [
        "OMR", "AED", "SAR", "QAR", "BHD", "KWD",   // Gulf
        "USD", "EUR", "GBP",                          // global majors
        "EGP", "JOD", "TRY", "INR"                    // common MENA/travel
    ].filter { Currency.hasKnownScale($0) }

    /// The resolved home `Currency` from the persisted code (defaults to OMR). `nonisolated`-safe:
    /// UserDefaults reads are thread-safe. Uses `validatingCode` so a persisted code without a known
    /// minor-unit scale falls back to OMR rather than silently resolving to a 2-decimal currency — a
    /// 1000x scale hazard for unlisted 3-decimal dinars (FX-29 / ACC-18).
    public static func current(defaults: UserDefaults = .standard) -> Currency {
        let code = defaults.string(forKey: defaultsKey) ?? defaultCode
        return Currency(validatingCode: code) ?? Currency.omr
    }

    /// Persist a new home-currency code (uppercased). No-op for an empty string or for a code whose
    /// minor-unit scale we do not know — persisting an unknown code would later resolve to the wrong
    /// scale and mis-scale every home-equivalent figure (FX-29).
    public static func set(_ code: String, defaults: UserDefaults = .standard) {
        let trimmed = code.trimmingCharacters(in: .whitespaces).uppercased()
        guard !trimmed.isEmpty, Currency.hasKnownScale(trimmed) else { return }
        defaults.set(trimmed, forKey: defaultsKey)
    }
}
