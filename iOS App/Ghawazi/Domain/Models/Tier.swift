import Foundation

/// Purchase identity for display and recovery. Old defaults and Codable caches
/// decode the retired value as free, so it cannot be displayed or persisted again.
public enum Tier: String, Codable, CaseIterable, Sendable {
    case free
    case premium

    public init?(rawValue: String) {
        switch rawValue {
        case "free", "lifetime": self = .free
        case "premium": self = .premium
        default: return nil
        }
    }

    /// English display name for settings.
    public var displayNameEn: String {
        switch self {
        case .free:     return "Free"
        case .premium:  return "Premium"
        }
    }

    /// Arabic display name — Arabic is a first-class language, not an afterthought.
    public var displayNameAr: String {
        switch self {
        case .free:     return "مجاني"
        case .premium:  return "مميز"
        }
    }

    /// Localized display name, mirroring `Category.localizedName(locale:)` (Arabic for `ar`, else English).
    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }

    /// One-line English tagline for existing customers.
    public var taglineEn: String {
        switch self {
        case .free:     return "All local features are free."
        case .premium:  return "Sync and optional Cloud AI through your paid term."
        }
    }

    /// Arabic tagline.
    public var taglineAr: String {
        switch self {
        case .free:     return "جميع الميزات المحلية مجانية."
        case .premium:  return "المزامنة والذكاء الاصطناعي السحابي الاختياري حتى نهاية الفترة المدفوعة."
        }
    }

    /// Localized tagline.
    public func tagline(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? taglineAr : taglineEn
    }

    /// Display only. Hosted features require separate, verified account rights.
    public var isPaid: Bool { self == .premium }
}
