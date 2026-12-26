// Centralized design tokens: colors, spacing, corner radii, and typography.
// All colors adapt to light and dark automatically via UIColor adaptive init.
import SwiftUI

enum ThemeTokens {

    // MARK: - Colors — Backgrounds

    /// Page-level background.
    static let backgroundPrimary   = Color.adaptive(0xFCFBF6, 0x101D21)
    /// Section-level / grouped background.
    static let backgroundSecondary = Color.adaptive(0xF4F3ED, 0x1F3138)
    /// Card / cell surface.
    static let surface             = Color.adaptive(0xFFFFFF, 0x1A2A30)

    // MARK: - Colors — Text

    static let textPrimary     = Color.adaptive(0x172E2B, 0xF8F6EF)
    static let textSecondary   = Color.adaptive(0x526963, 0xAEC1C1)
    static let textTertiary    = Color(UIColor.tertiaryLabel)
    static let textPlaceholder = Color(UIColor.placeholderText)

    // MARK: - Colors — Semantic

    /// Credit / income (muted Omani green).
    static let semanticCredit = Color.adaptive(0x1E6F4C, 0x81DDB0)
    static let semanticDebit = Color.adaptive(0x9B2D2E, 0xFF9991)

    /// Low-confidence badge / warning. Reserved for ICONS and background washes/borders (>=3:1 need)
    /// — `UIColor.systemOrange` measures only ~2.20:1 against `backgroundPrimary`/`surface` in light
    /// mode (2026-07-20 contrast audit), well under WCAG AA's 4.5:1 text bar. Any TEXT render (labels,
    /// captions, amounts, badge text) must use `warningText` below instead.
    static let semanticWarning = Color(UIColor.systemOrange)

    /// Accessible warning TEXT color — the counterpart to `semanticWarning` for labels, captions,
    /// amounts, and badge/error text, where `semanticWarning` itself fails WCAG AA (~2.20:1 in light
    /// mode). Computed via `ThemeContrastTests`' own relative-luminance math:
    ///   - light `#8A5A12` >= 5.30:1 on `backgroundSecondary`, >= 5.91:1 on `backgroundPrimary`/`surface`
    ///   - dark `#E0A53E` (matches Android's `WarningDark`, cross-platform parity) >= 6.39:1 on `surface`,
    ///     >= 7.80:1 on `backgroundSecondary`, >= 9.63:1 on `backgroundPrimary`
    /// all comfortably above the 4.5:1 bar in both themes. `semanticWarning` stays reserved for icons /
    /// washes / borders (2026-07-20 warning-text contrast pass — see `scripts/check-warning-text.sh`).
    static let warningText = Color(UIColor { tc in
        tc.userInterfaceStyle == .dark
            ? UIColor(red: 0.878, green: 0.647, blue: 0.243, alpha: 1)   // #E0A53E
            : UIColor(red: 0.541, green: 0.353, blue: 0.071, alpha: 1)   // #8A5A12
    })

    // MARK: - Colors — Chrome

    static let separator       = Color(UIColor.separator)
    static let opaqueSeparator = Color(UIColor.opaqueSeparator)

    // MARK: - Spacing (4-point grid)

    static let spaceXS:  CGFloat = 4
    static let spaceSM:  CGFloat = 8
    static let spaceMD:  CGFloat = 16
    static let spaceLG:  CGFloat = 24
    static let spaceXL:  CGFloat = 32
    static let spaceXXL: CGFloat = 48

    // MARK: - Corner Radii

    static let cornerSM: CGFloat = 8
    static let cornerMD: CGFloat = 12
    static let cornerLG: CGFloat = 20

    // MARK: - Typography

    static let fontLargeTitle  = Font.largeTitle.weight(.bold)
    static let fontTitle1      = Font.title.weight(.semibold)
    static let fontTitle2      = Font.title2.weight(.semibold)
    static let fontTitle3      = Font.title3.weight(.medium)
    static let fontBody        = Font.body
    static let fontBodyMedium  = Font.body.weight(.medium)
    static let fontCallout     = Font.callout
    static let fontSubheadline = Font.subheadline
    static let fontFootnote    = Font.footnote
    static let fontCaption     = Font.caption
}

// MARK: - Preview

private struct TokenSwatchView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Text("Colors")
                    .font(ThemeTokens.fontTitle2)
                    .foregroundStyle(ThemeTokens.textPrimary)

                swatchRow("Background Primary",   ThemeTokens.backgroundPrimary)
                swatchRow("Background Secondary", ThemeTokens.backgroundSecondary)
                swatchRow("Surface",              ThemeTokens.surface)
                swatchRow("Text Primary",         ThemeTokens.textPrimary)
                swatchRow("Text Secondary",       ThemeTokens.textSecondary)
                swatchRow("Semantic Credit",      ThemeTokens.semanticCredit)
                swatchRow("Semantic Debit",       ThemeTokens.semanticDebit)
                swatchRow("Semantic Warning",     ThemeTokens.semanticWarning)
                swatchRow("Warning Text",         ThemeTokens.warningText)
                swatchRow("Separator",            ThemeTokens.separator)

                Text("Spacing")
                    .font(ThemeTokens.fontTitle2)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .padding(.top, ThemeTokens.spaceSM)

                let steps: [(String, CGFloat)] = [
                    ("XS (4)",  ThemeTokens.spaceXS),
                    ("SM (8)",  ThemeTokens.spaceSM),
                    ("MD (16)", ThemeTokens.spaceMD),
                    ("LG (24)", ThemeTokens.spaceLG),
                    ("XL (32)", ThemeTokens.spaceXL),
                    ("XXL (48)", ThemeTokens.spaceXXL),
                ]
                ForEach(steps, id: \.0) { label, value in
                    HStack(spacing: ThemeTokens.spaceSM) {
                        Text(label)
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textSecondary)
                            .frame(width: 72, alignment: .leading)
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: value, height: 4)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                }
            }
            .padding(ThemeTokens.spaceMD)
        }
        .background(ThemeTokens.backgroundPrimary)
    }

    private func swatchRow(_ name: String, _ color: Color) -> some View {
        HStack(spacing: ThemeTokens.spaceSM) {
            RoundedRectangle(cornerRadius: ThemeTokens.cornerSM)
                .fill(color)
                .frame(width: 44, height: 44)
                .overlay(
                    RoundedRectangle(cornerRadius: ThemeTokens.cornerSM)
                        .stroke(ThemeTokens.separator, lineWidth: 0.5)
                )
            Text(name)
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textPrimary)
        }
    }
}

#Preview("Light") {
    TokenSwatchView()
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    TokenSwatchView()
        .preferredColorScheme(.dark)
}

// Native navigation and toolbars supply their own material. Content remains opaque.
extension ThemeTokens {
    static var brand: Color { selectedAccent }
}

// MARK: - Inline currency amounts

/// A localized amount with an ISO currency code and a layout for narrow widths.
struct CurrencyAmount: View {
    let money: Money
    var prefix: String = ""
    var hidden: Bool = false
    /// Currency code text size at the system text size.
    @ScaledMetric private var currencyCodeSize: CGFloat

    init(_ money: Money, prefix: String = "", hidden: Bool = false, symbolHeight: CGFloat) {
        self.money = money
        self.prefix = prefix
        self.hidden = hidden
        self._currencyCodeSize = ScaledMetric(wrappedValue: symbolHeight)
    }

    private var currencyCode: some View {
        Text(verbatim: money.currency.code)
            .font(.system(size: currencyCodeSize))
    }

    var body: some View {
        let number = hidden ? StealthMask.placeholder : money.displayString(showCode: false)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: currencyCodeSize * 0.18) {
                if !prefix.isEmpty { Text(prefix) }
                currencyCode
                Text(number).monospacedDigit()
            }
            .fixedSize(horizontal: true, vertical: false)
            // If the currency code and amount cannot share a line, give all
            // available width to the signed figure. Never drop fractional digits.
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                currencyCode
                Text(verbatim: prefix + number)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.25)
            }
        }
        // UX#12 (RTL): a monetary amount reads left-to-right in Arabic too. Pin the sign · code ·
        // digits block to LTR so it never reorders under an RTL layout, while the parent's RTL alignment
        // still positions the whole block on the correct (trailing) side.
        .environment(\.layoutDirection, .leftToRight)
        // INF#71: VoiceOver reads the amount as one spoken phrase ("minus OMR 1.250") instead of the
        // currency code and digits as disconnected fragments. Locale-aware so it speaks in Arabic too.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        if hidden { return String(localized: "Amount hidden") }
        let value = money.displayString(showCode: true)
        return prefix.isEmpty ? value : "\(prefix)\(value)"
    }
}
