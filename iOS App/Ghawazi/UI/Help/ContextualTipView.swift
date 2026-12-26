import SwiftUI

struct ContextualTipView: View {
    let tip: ContextualTip
    @ObservedObject var store: SeenTipsStore
    /// Honor Reduce Motion: the tip still dismisses, just without the collapse animation.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var expanded = false

    var body: some View {
        if store.shouldShow(tip) {
            Group {
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                        HStack {
                            symbol
                            Spacer()
                            close
                        }
                        DisclosureGroup(isExpanded: $expanded) {
                            message
                        } label: {
                            title
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: ThemeTokens.spaceSM) {
                        symbol
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                            title
                            message
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        close
                    }
                }
            }
            .padding(ThemeTokens.spaceMD)
            .muscatCard()
            .accessibilityElement(children: .contain)
        }
    }

    private var symbol: some View {
        MuscatIcon(systemName: tip.systemImage, tone: .mint).accessibilityHidden(true)
    }

    private var title: some View {
        Text(localized(tip.title))
            .font(ThemeTokens.fontBodyMedium)
            .foregroundStyle(ThemeTokens.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var message: some View {
        Text(localized(tip.message))
            .font(ThemeTokens.fontFootnote)
            .foregroundStyle(ThemeTokens.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var close: some View {
        Button {
            withMotion(reduceMotion: reduceMotion, .default) { store.dismiss(tip) }
        } label: {
            Image(systemName: "xmark")
                .font(ThemeTokens.fontSubheadline.weight(.medium))
                .foregroundStyle(ThemeTokens.textSecondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Dismiss tip"))
    }

    /// Resolve the bilingual text by the active SwiftUI locale (so it follows the in-app language).
    private func localized(_ text: LocalizedText) -> String {
        text.resolved(Locale.current)
    }
}

#Preview {
    let store = SeenTipsStore(defaults: UserDefaults(suiteName: "preview.tips")!)
    return VStack(spacing: ThemeTokens.spaceMD) {
        ContextualTipView(tip: ContextualTips.reviewQueue, store: store)
        ContextualTipView(tip: ContextualTips.manualEntry, store: store)
    }
    .padding()
}
