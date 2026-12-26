// A currency identified by its ISO 4217 code plus the number of decimals its minor unit uses.
import Foundation

/// OMR uses 3 decimals (1 rial = 1000 baisa); most currencies use 2; some (e.g. JPY) use 0.
///
/// Modeled as a value type rather than a closed enum so new currencies can be added — or loaded
/// from data later — without changing this type. This matters because the app is multi-currency
/// from the start (Oman -> MENA -> global) and bank messages may reference currencies we have not
/// hard-coded yet.
public struct Currency: Hashable, Codable, Sendable {
    public let code: String        // ISO 4217, uppercased, e.g. "OMR", "USD"
    public let minorUnitScale: Int // number of fractional digits, e.g. OMR = 3, USD = 2, JPY = 0

    /// Valid range for `minorUnitScale`. ISO 4217 fractional digits never exceed 4 (e.g. CLF),
    /// and a negative scale is nonsensical. ACC-19: a malformed/absurd scale (from a decoded
    /// sync/import payload) must not silently corrupt every amount nor trap the formatter, so we
    /// clamp here and in `Decodable` rather than trusting raw input.
    static let scaleRange: ClosedRange<Int> = 0...4

    public init(code: String, minorUnitScale: Int) {
        self.code = code.uppercased()
        self.minorUnitScale = Currency.clampScale(minorUnitScale)
    }

    /// Build a currency from an ISO code, resolving the scale from the known table.
    /// Unknown codes default to 2 decimals (the most common case).
    ///
    /// NOTE (ACC-18): a *truly unknown* code is a scale hazard — many MENA dinars are 3-decimal,
    /// so defaulting an unknown code to 2 decimals can mis-scale by 1000x. Callers that can route
    /// to review (CSV import, message parsing) should prefer `init(validatingCode:)` and treat a
    /// `nil` result as a parse failure instead of silently constructing a 2-decimal currency.
    public init(code: String) {
        let upper = code.uppercased()
        self.code = upper
        self.minorUnitScale = Currency.knownScales[upper] ?? 2
    }

    /// Strict resolver for untrusted input: returns `nil` for a code whose minor-unit scale we do
    /// not know, so the caller can route the value to review rather than guessing 2 decimals.
    /// (ACC-18 — avoids the silent 1000x scale error on unknown 3-decimal currencies.)
    public init?(validatingCode code: String) {
        let upper = code.uppercased()
        guard let scale = Currency.knownScales[upper] else { return nil }
        self.code = upper
        self.minorUnitScale = scale
    }

    /// `true` when the ISO code has a known minor-unit scale (i.e. is safe to scale automatically).
    public static func hasKnownScale(_ code: String) -> Bool {
        knownScales[code.uppercased()] != nil
    }

    /// Clamp any scale into the valid range, defaulting an out-of-range value to 2 decimals.
    static func clampScale(_ scale: Int) -> Int {
        scaleRange.contains(scale) ? scale : 2
    }

    /// ISO 4217 minor-unit scales for currencies relevant to the launch markets.
    /// Note the 3-decimal Gulf currencies — getting these wrong corrupts every amount.
    static let knownScales: [String: Int] = [
        "OMR": 3, "BHD": 3, "KWD": 3,                       // 3-decimal Gulf currencies
        // 3-decimal MENA-roadmap dinars (ACC-18) — without these an unknown-code default of 2
        // would read "1.500" dinar as 1.50, a 1000x error stored at high confidence.
        "TND": 3, "LYD": 3, "IQD": 3, "JOD": 3,
        "USD": 2, "EUR": 2, "GBP": 2, "AED": 2, "SAR": 2, "QAR": 2,
        "EGP": 2, "MAD": 2, "DZD": 2,
        // M-03: TRY/INR are offered by `HomeCurrency.suggestedCodes` (common MENA/travel destinations)
        // but were missing here, so `HomeCurrency.set` (which guards on `hasKnownScale`) silently no-op'd
        // and the picker stayed on OMR with no feedback. Both are ISO 4217 2-decimal currencies.
        "TRY": 2, "INR": 2,
        // 0-decimal currencies — these have no minor unit at all.
        "JPY": 0, "KRW": 0, "VND": 0
    ]

    // Convenience presets.
    public static let omr = Currency(code: "OMR", minorUnitScale: 3)
    public static let usd = Currency(code: "USD", minorUnitScale: 2)
    public static let aed = Currency(code: "AED", minorUnitScale: 2)
    public static let sar = Currency(code: "SAR", minorUnitScale: 2)
    public static let eur = Currency(code: "EUR", minorUnitScale: 2)

    /// F21/F22 — the currencies the UI offers in pickers (account currency, per-transaction currency).
    /// Ordered Oman → Gulf → wider MENA → global, built from ISO codes so each resolves its scale from
    /// `knownScales` (the Gulf dinars stay 3-decimal). One source of truth for every currency picker.
    public static let selectable: [Currency] = [
        "OMR", "AED", "SAR", "QAR", "BHD", "KWD",   // Gulf (OMR/BHD/KWD are 3-decimal)
        "EGP", "JOD",                                 // wider MENA
        "USD", "EUR", "GBP"                          // global
    ].map(Currency.init(code:))

    /// 10^minorUnitScale — how many minor units make up one major unit.
    /// `minorUnitScale` is clamped to `scaleRange` at construction/decoding, so the loop count is
    /// always non-negative and this never returns a nonsensical factor (ACC-19).
    public var minorUnitsPerMajor: Int64 {
        let scale = Swift.max(0, minorUnitScale)
        return (0..<scale).reduce(Int64(1)) { acc, _ in acc * 10 }
    }

    // MARK: - Codable

    /// Custom `Decodable` so a sync/import payload carrying a negative or absurd `minorUnitScale`
    /// is clamped into the valid range instead of corrupting amounts or trapping the formatter
    /// (ACC-19). The synthesized `Encodable` is retained.
    private enum CodingKeys: String, CodingKey { case code, minorUnitScale }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawCode = try container.decode(String.self, forKey: .code)
        let rawScale = try container.decode(Int.self, forKey: .minorUnitScale)
        self.code = rawCode.uppercased()
        self.minorUnitScale = Currency.clampScale(rawScale)
    }
}
