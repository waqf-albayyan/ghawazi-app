// FB2-51 — resolve a transaction's location: parse it from the message when present, else (opt-in) fill
// from the user's device region — but only when that region matches the transaction's currency country.
//
// Design note: this uses the device REGION (offline, no permission, no network), not GPS. The project is
// offline-first and privacy-first, and a background App Intent can't reliably take a GPS fix anyway;
// reverse-geocoding a coordinate would require the network. The region is a coarse but offline, private
// "where is the user" signal. The currency-match guard means an online USD charge made while the device
// is set to Oman is NOT mislabelled "Oman" — only a same-country charge gets the region fill.
import Foundation

enum LocationResolver {

    /// Resolve the location for a parsed transaction, or nil.
    /// - In-message location (a labelled "Branch:/Location:/فرع:" value) always wins.
    /// - Else, when `regionFillEnabled` and the device `deviceRegion` matches the currency's home country,
    ///   return the localized country name. Otherwise nil.
    static func resolve(
        rawMessage: String?,
        currency: Currency,
        regionFillEnabled: Bool,
        deviceRegion: String?,
        locale: Locale = .current
    ) -> String? {
        if let inMessage = extractFromMessage(rawMessage) { return inMessage }
        guard regionFillEnabled,
              let region = deviceRegion?.uppercased(),
              let currencyCountry = countryCode(forCurrency: currency.code),
              currencyCountry == region else { return nil }
        return locale.localizedString(forRegionCode: region) ?? region
    }

    /// Compiled once and reused: the labelled-location pattern is constant, so recompiling it per
    /// resolve is wasted work. nil only if the constant pattern ever fails to compile.
    private static let locationRegex: NSRegularExpression? = {
        let pattern = "(?:Branch|Location|Br\\.|فرع|الموقع|الفرع)\\s*[:：\\-]\\s*([^\\n.,،؛;]{2,60})"
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Conservative in-message extraction: only an explicitly LABELLED location, to avoid false positives
    /// that would corrupt data. Matches "Branch: X" / "Location: X" and Arabic "فرع: X" / "الموقع: X".
    static func extractFromMessage(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let regex = locationRegex else { return nil }
        let range = NSRange(raw.startIndex..., in: raw)
        guard let match = regex.firstMatch(in: raw, options: [], range: range),
              match.numberOfRanges >= 2,
              let captured = Range(match.range(at: 1), in: raw) else { return nil }
        let value = raw[captured].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// The single home country (ISO 3166-1 alpha-2) for a currency, or nil for multi-country currencies
    /// (e.g. EUR) where a region fill would be ambiguous. Launch + MENA + common currencies.
    static func countryCode(forCurrency code: String) -> String? {
        switch code.uppercased() {
        case "OMR": return "OM"
        case "AED": return "AE"
        case "SAR": return "SA"
        case "KWD": return "KW"
        case "BHD": return "BH"
        case "QAR": return "QA"
        case "JOD": return "JO"
        case "EGP": return "EG"
        case "USD": return "US"
        case "GBP": return "GB"
        case "JPY": return "JP"
        case "INR": return "IN"
        case "PKR": return "PK"
        case "TRY": return "TR"
        default:    return nil   // multi-country / unknown → no region fill
        }
    }
}
