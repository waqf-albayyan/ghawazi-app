// S17 — UI-layer resolvers that turn the pure personalization/accessibility models into SwiftUI values.
//
// Kept separate from `ThemeTokens` so the change is purely additive (no edit to the shared token file is
// required for these). These read the persisted preference by default, so any view can resolve the right
// accent / semantic color / row padding without threading a store through. Colors are built from sRGB hex
// — flat, no gradients (brand rule).
import SwiftUI

extension Color {
    /// Build a flat sRGB color from a 24-bit hex (e.g. 0x1E6F4C). No alpha (always opaque).
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red:   Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue:  Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

extension ThemeTokens {

    // MARK: - 92 Accent color

    /// The accent `Color` for an `AccentColor` choice, adaptive across light/dark (flat, no gradient).
    static func accent(for choice: AccentColor) -> Color {
        Color(UIColor { tc in
            let hex = tc.userInterfaceStyle == .dark ? choice.darkHex : choice.lightHex
            return UIColor(hexRGB: hex)
        })
    }

    /// The user's currently-selected accent, read from persisted preference. Use this as `.tint(...)` at
    /// the app root in place of the fixed `brand` constant so the whole app re-tints on change.
    static var selectedAccent: Color {
        accent(for: AppearanceSettings.persistedAccent())
    }

    // MARK: - 96 Color-blind-safe semantic palette

    /// Credit (income) color for the given palette, adaptive across light/dark.
    static func credit(for palette: SemanticPalette) -> Color {
        if palette == .standard { return semanticCredit }
        return Color(UIColor { tc in
            let pair = palette.creditHex
            return UIColor(hexRGB: tc.userInterfaceStyle == .dark ? pair.dark : pair.light)
        })
    }

    /// Debit (expense) color for the given palette, adaptive across light/dark.
    static func debit(for palette: SemanticPalette) -> Color {
        if palette == .standard { return semanticDebit }
        return Color(UIColor { tc in
            let pair = palette.debitHex
            return UIColor(hexRGB: tc.userInterfaceStyle == .dark ? pair.dark : pair.light)
        })
    }

    /// The user's selected semantic credit/debit colors, read from persisted preference. Views that
    /// currently use `ThemeTokens.semanticCredit/semanticDebit` can switch to these to honor the
    /// color-blind-safe palette. The +/− sign is always carried alongside, so hue is never the sole cue.
    static var selectedCredit: Color { credit(for: AppearanceSettings.persistedSemanticPalette()) }
    static var selectedDebit: Color { debit(for: AppearanceSettings.persistedSemanticPalette()) }

    // MARK: - 98 List density

    /// Row vertical padding for the persisted (or supplied) density.
    static func rowVerticalPadding(_ density: ListDensity = AppearanceSettings.persistedListDensity()) -> CGFloat {
        CGFloat(density.rowVerticalPadding)
    }

    // MARK: - 95 Legibility (large numbers / high contrast)

    /// True when the user opted into larger numerals (persisted). Hero/amount type bumps one step.
    static var largeNumbersOn: Bool { AppearanceSettings.persistedLargeNumbers() }

    /// True when the user opted into higher contrast (persisted).
    static var highContrastOn: Bool { AppearanceSettings.persistedHighContrast() }

    /// Secondary amount lines: under high contrast they read as `.label` (full strength) instead of
    /// `.secondaryLabel`, so the muted per-currency rows stay legible. No new hue — system label only.
    static var amountSecondary: Color {
        highContrastOn ? Color(UIColor.label) : textSecondary
    }

    /// Separator color, darkened under high contrast (opaqueSeparator vs the default hairline).
    static var selectedSeparator: Color {
        highContrastOn ? opaqueSeparator : separator
    }

    /// One step up the type scale for the hero numeral when largeNumbers is on (title→largeTitle,
    /// title2→title1, title3→title2). Falls back to the supplied base when off.
    static func amountFont(base: Font, stepped: Font) -> Font { largeNumbersOn ? stepped : base }

    /// Symbol-glyph height bump factor for large-numbers mode (keeps the inline currency mark in
    /// proportion with the enlarged digits).
    static var amountSymbolScale: CGFloat { largeNumbersOn ? 1.25 : 1.0 }
}

private extension UIColor {
    /// Opaque UIColor from a 24-bit sRGB hex.
    convenience init(hexRGB: UInt32) {
        self.init(
            red:   CGFloat((hexRGB >> 16) & 0xFF) / 255,
            green: CGFloat((hexRGB >> 8) & 0xFF) / 255,
            blue:  CGFloat(hexRGB & 0xFF) / 255,
            alpha: 1
        )
    }
}

// MARK: - 97 Category appearance resolution

extension CategoryAppearance {
    /// The override's color as a SwiftUI `Color`, or `nil` if no color override.
    var color: Color? { colorHex.map { Color(hex: $0) } }
}

// MARK: - 98 List density modifier

extension View {
    /// Apply the user's list-density vertical padding to a row. Defaults to the persisted density so a
    /// call site needs no store. Use on transaction/list rows.
    func listRowDensity(_ density: ListDensity = AppearanceSettings.persistedListDensity()) -> some View {
        self.padding(.vertical, ThemeTokens.rowVerticalPadding(density))
    }
}
