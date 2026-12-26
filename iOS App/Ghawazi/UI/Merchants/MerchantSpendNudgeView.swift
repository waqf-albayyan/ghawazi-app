// Task 53 UI — the merchant spend nudge card (Advanced). Renders only when advanced mode is ON and the
// advanced-reports entitlement is granted; the host gates it (the math itself is free/offline). Mirrors
// `AdvancedChartsView`'s pure-input/pure-state pattern so the gate is unit-testable.
import SwiftUI

struct MerchantSpendNudgeView: View {
    /// Gate inputs passed explicitly (never read from a spoofable flag here — the host passes the verified
    /// entitlement result).
    let advancedMode: Bool
    let isEntitled: Bool
    let nudges: [MerchantInsights.SpendNudge]

    /// Pure gate decision: show the nudges only when advanced mode is on AND the user is entitled AND there
    /// is at least one nudge. Returns the (possibly capped) list to render, else nil = render nothing.
    static func visibleNudges(advancedMode: Bool, isEntitled: Bool,
                              nudges: [MerchantInsights.SpendNudge], limit: Int = 3) -> [MerchantInsights.SpendNudge]? {
        guard advancedMode, isEntitled, !nudges.isEmpty else { return nil }
        return Array(nudges.prefix(max(0, limit)))
    }

    var body: some View {
        if let visible = Self.visibleNudges(advancedMode: advancedMode, isEntitled: isEntitled, nudges: nudges) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                Label(String(localized: "Spending up at these merchants"), systemImage: "chart.line.uptrend.xyaxis")
                    .font(ThemeTokens.fontSubheadline.weight(.semibold))
                    .foregroundStyle(ThemeTokens.textSecondary)
                ForEach(visible) { nudge in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(nudge.merchant)
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.textPrimary)
                            Text(String(format: String(localized: "%d%% above your usual"), max(1, Int((((nudge.ratio - 1) * 100)).rounded()))))
                                .font(ThemeTokens.fontCaption)
                                .foregroundStyle(ThemeTokens.warningText)
                        }
                        Spacer()
                        CurrencyAmount(nudge.recentTotal, symbolHeight: 14)
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.selectedDebit)
                    }
                    .padding(ThemeTokens.spaceSM)
                    .background(ThemeTokens.surface)
                    .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.cornerMD, style: .continuous))
                }
            }
        } else {
            EmptyView()
        }
    }
}
