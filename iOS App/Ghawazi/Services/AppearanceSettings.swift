// S17 — Personalization & accessibility preferences store (tasks 92, 94, 95, 96, 98, 99).
//
// Mirrors `FeatureFlags`: a @MainActor ObservableObject whose properties persist to UserDefaults via
// @AppStorage, with `nonisolated static` persisted accessors so off-main-actor / nonisolated read paths
// (e.g. row builders) can read a value without a live instance. All defaults preserve today's look, so
// an existing user sees no change until they opt in. None of these are premium-gated — personalization
// and accessibility are core, on-device, recurring-cost-free.
import SwiftUI

@MainActor
public final class AppearanceSettings: ObservableObject {

    // MARK: - 92 Accent color (in-brand greens only)

    @AppStorage("ghawazi.accentColor") private var rawAccent: String = AccentColor.omaniGreen.rawValue

    public var accent: AccentColor {
        get { AccentColor(rawValue: rawAccent) ?? .omaniGreen }
        set { rawAccent = newValue.rawValue }
    }

    nonisolated static let accentKey = "ghawazi.accentColor"

    /// Read the accent without a live instance (the global tint is applied very early). Defaults to the
    /// brand Omani green on missing/unknown.
    nonisolated public static func persistedAccent(defaults: UserDefaults = .standard) -> AccentColor {
        AccentColor(rawValue: defaults.string(forKey: accentKey) ?? "") ?? .omaniGreen
    }

    // MARK: - 94 Configurable Home hero metric

    @AppStorage("ghawazi.heroMetric") private var rawHeroMetric: String = HeroMetric.balance.rawValue

    public var heroMetric: HeroMetric {
        get { HeroMetric(rawValue: rawHeroMetric) ?? .balance }
        set { rawHeroMetric = newValue.rawValue }
    }

    nonisolated static let heroMetricKey = "ghawazi.heroMetric"

    nonisolated public static func persistedHeroMetric(defaults: UserDefaults = .standard) -> HeroMetric {
        HeroMetric(rawValue: defaults.string(forKey: heroMetricKey) ?? "") ?? .balance
    }

    // MARK: - 95 Large-number / high-contrast mode

    /// When on, the app forces a higher-contrast rendering (semantic colors deepen, separators darken)
    /// and bumps the hero/amount type up a notch for users who need larger numbers, independent of the
    /// system Dynamic Type setting. Default OFF (today's look). Honors — and is additive to — the system
    /// Increase Contrast and Dynamic Type settings rather than replacing them.
    @AppStorage("ghawazi.highContrast") public var highContrast: Bool = false

    /// Bump amounts/hero numerals up one step for legibility. Default OFF.
    @AppStorage("ghawazi.largeNumbers") public var largeNumbers: Bool = false

    nonisolated static let highContrastKey = "ghawazi.highContrast"
    nonisolated static let largeNumbersKey = "ghawazi.largeNumbers"

    nonisolated public static func persistedHighContrast(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: highContrastKey)   // default false
    }

    nonisolated public static func persistedLargeNumbers(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: largeNumbersKey)   // default false
    }

    // MARK: - 96 Color-blind-safe palette

    @AppStorage("ghawazi.semanticPalette") private var rawPalette: String = SemanticPalette.standard.rawValue

    public var semanticPalette: SemanticPalette {
        get { SemanticPalette(rawValue: rawPalette) ?? .standard }
        set { rawPalette = newValue.rawValue }
    }

    nonisolated static let semanticPaletteKey = "ghawazi.semanticPalette"

    nonisolated public static func persistedSemanticPalette(defaults: UserDefaults = .standard) -> SemanticPalette {
        SemanticPalette(rawValue: defaults.string(forKey: semanticPaletteKey) ?? "") ?? .standard
    }

    // MARK: - 98 List density

    @AppStorage("ghawazi.listDensity") private var rawDensity: String = ListDensity.comfortable.rawValue

    public var listDensity: ListDensity {
        get { ListDensity(rawValue: rawDensity) ?? .comfortable }
        set { rawDensity = newValue.rawValue }
    }

    nonisolated static let listDensityKey = "ghawazi.listDensity"

    nonisolated public static func persistedListDensity(defaults: UserDefaults = .standard) -> ListDensity {
        ListDensity(rawValue: defaults.string(forKey: listDensityKey) ?? "") ?? .comfortable
    }

    // MARK: - 99 Haptic feedback

    /// Master switch for in-app haptic feedback. Default ON (matches iOS norm). Read by `HapticFeedback`
    /// before every play, so turning it off silences every haptic the app produces (it never overrides
    /// the OS-level system-haptics setting, which still wins).
    @AppStorage("ghawazi.hapticsEnabled") public var hapticsEnabled: Bool = true

    nonisolated static let hapticsEnabledKey = "ghawazi.hapticsEnabled"

    /// Read the haptics preference without a live instance — `HapticFeedback` plays from non-View call
    /// sites. Defaults to ON when never set (matches the @AppStorage default).
    nonisolated public static func persistedHapticsEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: hapticsEnabledKey) == nil ? true : defaults.bool(forKey: hapticsEnabledKey)
    }

    public init() {}
}
