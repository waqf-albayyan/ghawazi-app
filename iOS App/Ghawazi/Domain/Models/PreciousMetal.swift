// Islamic finance — precious-metal kinds, weight units, and the nisab thresholds in grams.
import Foundation

/// A precious metal the user can hold and that anchors the zakat nisab. Gold and silver are the two
/// metals classical fiqh prices the nisab in; platinum/palladium are offered only as *holdings* (a
/// store of value the user may want zakat computed on), never as a nisab anchor.
///
/// Raw values are persisted, so they are frozen.
public enum PreciousMetal: String, Codable, CaseIterable, Sendable, Identifiable {
    case gold
    case silver
    case platinum
    case palladium

    public var id: String { rawValue }

    /// Whether this metal can anchor the zakat nisab (only gold and silver, per classical fiqh).
    public var anchorsNisab: Bool { self == .gold || self == .silver }

    public var displayNameEn: String {
        switch self {
        case .gold:      return "Gold"
        case .silver:    return "Silver"
        case .platinum:  return "Platinum"
        case .palladium: return "Palladium"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .gold:      return "ذهب"
        case .silver:    return "فضة"
        case .platinum:  return "بلاتين"
        case .palladium: return "بلاديوم"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }
}

/// A unit a precious-metal weight can be expressed in. The canonical internal unit is the **gram**;
/// every other unit converts to grams via `gramsPerUnit` so all arithmetic stays in one unit.
///
/// Gram weights are stored as **integer milligrams** (`Int64`) — never `Double` — for the same reason
/// `Money` stores minor units: floating point cannot represent decimal weights exactly, and zakat is a
/// finance-grade computation. One troy ounce = 31.1034768 g, but we use the conventional 31.1035 g
/// rounded to milligram precision, which is the jeweller-standard figure.
public enum MetalWeightUnit: String, Codable, CaseIterable, Sendable, Identifiable {
    case gram
    case troyOunce
    /// 22-carat gold "tola" common in the Gulf/South-Asia jewellery trade (≈ 11.6638 g).
    case tola

    public var id: String { rawValue }

    /// Milligrams in one unit (the integer conversion factor used everywhere).
    public var milligramsPerUnit: Int64 {
        switch self {
        case .gram:      return 1_000
        case .troyOunce: return 31_103         // 31.1034768 g → 31_103.4768 mg, round-to-nearest mg (jeweller standard)
        case .tola:      return 11_664         // 11.6638 g → 11_663.8 mg, round-to-nearest mg
        }
    }

    public var displayNameEn: String {
        switch self {
        case .gram:      return "grams"
        case .troyOunce: return "troy oz"
        case .tola:      return "tola"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .gram:      return "غرام"
        case .troyOunce: return "أونصة"
        case .tola:      return "تولة"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }
}

/// Classical zakat nisab thresholds, in **integer milligrams**.
///
/// The nisab is the minimum wealth above which zakat is due. Gold nisab = 85 g (≈ 20 mithqal /
/// 7.5 tola); silver nisab = 595 g (≈ 200 dirham). These are the conventional figures used by major
/// fiqh councils; the *value* threshold is then `weight × current price`, so the user only needs to
/// supply a current metal price (manual/optional) — never a hard-coded currency amount that goes stale.
public enum NisabThreshold {
    /// Gold nisab in milligrams (85 g).
    public static let goldMilligrams: Int64 = 85_000
    /// Silver nisab in milligrams (595 g).
    public static let silverMilligrams: Int64 = 595_000

    /// The nisab weight (mg) for a metal, or `nil` for a metal that does not anchor the nisab.
    public static func milligrams(for metal: PreciousMetal) -> Int64? {
        switch metal {
        case .gold:   return goldMilligrams
        case .silver: return silverMilligrams
        default:      return nil
        }
    }
}
