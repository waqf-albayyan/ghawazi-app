// S17 — Personalization & accessibility model (tasks 92, 94, 95, 96, 98, 99).
//
// Pure, Apple-free value types describing the user's personalization choices: the in-brand accent
// color, the configurable Home hero metric, the high-contrast / large-number accessibility mode, the
// color-blind-safe semantic palette, the list density, and the haptics toggle. Every option is a
// closed enum with a `String` rawValue so it persists cleanly in UserDefaults and reconciles to a safe
// default on an unknown/corrupt value (forward-compatible, mirrors `DashboardLayout`/`CalendarPreference`).
//
// None of this is gated: personalization & accessibility are on-device, recurring-cost-free, and the
// Product rules treat Arabic + accessibility as core features, not premium. The brand rule
// (flat deep Omani green, no gradients) is enforced by the accent palette being greens-only.
import Foundation

// MARK: - 92 Accent color (in-brand greens only)

/// The single brand accent the app tints navigation, controls, and the active tab with. Constrained to
/// in-brand Omani greens — NO off-brand teal/blue/AI-fintech hues — so the picker can never push the app
/// off its flat deep-green identity. Each case carries a light + dark hex; the `Color` lives in the UI
/// layer (`ThemeTokens.accent(for:)`) so this stays Apple-free and unit-testable.
public enum AccentColor: String, Codable, CaseIterable, Sendable {
    /// The default Omani-flag green (matches the landing site / existing `ThemeTokens.brand`).
    case omaniGreen
    /// A deeper, more saturated forest green.
    case forest
    /// A muted sage/olive green.
    case sage
    /// A bright emerald (still firmly green, never teal).
    case emerald
    /// A dark pine, the most subdued option.
    case pine

    /// Light-mode hex (sRGB, no alpha). Read by `ThemeTokens.accent(for:)`.
    public var lightHex: UInt32 {
        switch self {
        case .omaniGreen: return 0x1E6F4C   // existing brand light
        case .forest:     return 0x14573B
        case .sage:       return 0x4A7C59
        case .emerald:    return 0x1B8A5A
        case .pine:       return 0x0F4733
        }
    }

    /// Dark-mode hex (sRGB, no alpha).
    public var darkHex: UInt32 {
        switch self {
        case .omaniGreen: return 0x3FA577   // existing brand dark
        case .forest:     return 0x35976A
        case .sage:       return 0x6FAE82
        case .emerald:    return 0x39C588
        case .pine:       return 0x2E8761
        }
    }

    public var nameEn: String {
        switch self {
        case .omaniGreen: return "Omani green"
        case .forest:     return "Forest"
        case .sage:       return "Sage"
        case .emerald:    return "Emerald"
        case .pine:       return "Pine"
        }
    }

    public var nameAr: String {
        switch self {
        case .omaniGreen: return "أخضر عُماني"
        case .forest:     return "غابة"
        case .sage:       return "مريمية"
        case .emerald:    return "زمرّد"
        case .pine:       return "صنوبر"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? nameAr : nameEn
    }
}

// MARK: - 94 Configurable Home hero metric

/// Which figure headlines the Home dashboard hero card. The default keeps today's behavior (balance);
/// the other options let a tracking-first user foreground what matters to them. Pure label/identity here;
/// the value computation lives in the existing Home view model (it already derives balance + today spend).
public enum HeroMetric: String, Codable, CaseIterable, Sendable {
    /// The selected balance scope (current default hero).
    case balance
    /// Total spent so far today.
    case spentToday
    /// Total spent so far this month.
    case spentThisMonth
    /// Net flow this month (income − expense).
    case netThisMonth

    public var nameEn: String {
        switch self {
        case .balance:        return "Balance"
        case .spentToday:     return "Spent today"
        case .spentThisMonth: return "Spent this month"
        case .netThisMonth:   return "Net this month"
        }
    }

    public var nameAr: String {
        switch self {
        case .balance:        return "الرصيد"
        case .spentToday:     return "صُرف اليوم"
        case .spentThisMonth: return "صُرف هذا الشهر"
        case .netThisMonth:   return "صافي هذا الشهر"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? nameAr : nameEn
    }
}

// MARK: - 98 List density

/// How tightly transaction/list rows pack. `comfortable` is the default; `compact` reduces vertical
/// padding for users who want to see more at once. Drives a row-padding token, never font size (font
/// size is governed by Dynamic Type, task 100).
public enum ListDensity: String, Codable, CaseIterable, Sendable {
    case comfortable
    case compact

    /// Vertical padding applied to a list row, in points. Read by `ThemeTokens.rowVerticalPadding(_:)`.
    public var rowVerticalPadding: Double {
        switch self {
        case .comfortable: return 10
        case .compact:     return 4
        }
    }

    public var nameEn: String {
        switch self {
        case .comfortable: return "Comfortable"
        case .compact:     return "Compact"
        }
    }

    public var nameAr: String {
        switch self {
        case .comfortable: return "مريح"
        case .compact:     return "مضغوط"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? nameAr : nameEn
    }
}

// MARK: - 96 Color-blind-safe palette

/// The semantic credit/debit color scheme. The default uses the brand green (credit) + Omani red
/// (debit), which is hard to distinguish for red-green color vision deficiency. The color-blind-safe
/// option swaps to a blue (credit) / orange (debit) pair — distinguishable across deuteranopia and
/// protanopia — and the app additionally always carries the +/− sign so meaning never relies on hue
/// alone (WCAG 1.4.1). Hex pairs live here; `ThemeTokens` resolves them to adaptive `Color`s.
public enum SemanticPalette: String, Codable, CaseIterable, Sendable {
    /// Brand green / Omani red (default).
    case standard
    /// Color-blind-safe blue / orange.
    case colorBlindSafe

    public var nameEn: String {
        switch self {
        case .standard:       return "Standard"
        case .colorBlindSafe: return "Color-blind friendly"
        }
    }

    public var nameAr: String {
        switch self {
        case .standard:       return "قياسي"
        case .colorBlindSafe: return "مناسب لعمى الألوان"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? nameAr : nameEn
    }

    /// Credit (income) hex pair (light, dark).
    public var creditHex: (light: UInt32, dark: UInt32) {
        switch self {
        case .standard:       return (0x228750, 0x3DB573)   // brand-aligned greens
        case .colorBlindSafe: return (0x0072B2, 0x56B4E9)   // Okabe-Ito blue
        }
    }

    /// Debit (expense) hex pair (light, dark).
    public var debitHex: (light: UInt32, dark: UInt32) {
        switch self {
        case .standard:       return (0x9B2D2E, 0xE0625F)   // existing Omani red
        case .colorBlindSafe: return (0xD55E00, 0xE69F00)   // Okabe-Ito vermillion/orange
        }
    }
}
