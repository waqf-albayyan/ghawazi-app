import SwiftUI

/// Each decorative scene has day and night variants in the asset catalog.
/// Shorten the skyline first if type or additional currencies need more room.
struct HarbourHeader<Actions: View, Content: View>: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction
    var tight = false
    @ViewBuilder let actions: Actions
    @ViewBuilder let content: Content

    private let sky = Color.adaptive(0xFFEDCF, 0x11283F)
    private let ink = Color.adaptive(0x183C38, 0xFFF5E3)

    var body: some View {
        let keepStill = reduceMotion
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            let header = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: ThemeTokens.spaceXS))
                : AnyLayout(HStackLayout())
            header {
                TimelineView(.everyMinute) { context in
                    Text(Self.greeting(at: context.date))
                        .font(ThemeTokens.fontTitle3)
                        .foregroundStyle(ink)
                        .accessibilityAddTraits(.isHeader)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: ThemeTokens.spaceXS) }
                HStack { actions }
            }
            .padding(.horizontal, ThemeTokens.spaceMD)
            content.padding(.horizontal, ThemeTokens.spaceMD)

            HomeSceneImage(lock: env.appLock)
                .scaleEffect(x: direction == .rightToLeft ? -1 : 1, y: 1)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .padding(.top, typeSize.isAccessibilitySize ? 0 : (tight ? -62 : -22))
                .padding(.bottom, -32)
                .scrollTransition(.interactive, axis: .vertical) { effect, phase in
                    effect.opacity(keepStill || phase.value >= 0 ? 1 : 1 - abs(phase.value) * 0.65)
                }
        }
        .padding(.top, ThemeTokens.spaceXS)
        .background {
            sky.padding(.top, -180).ignoresSafeArea(edges: .top)
        }
    }

    static func greeting(at date: Date, calendar: Calendar = .current) -> LocalizedStringKey {
        let hour = calendar.component(.hour, from: date)
        switch hour {
        case 5..<12: return "home.greeting.morning"
        case 12..<17: return "home.greeting.afternoon"
        default: return "home.greeting.evening"
        }
    }
}

private struct HomeSceneImage: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject var lock: AppLockService

    var body: some View {
        let visible = phase == .active && !lock.isLocked
        Image(HomeScene.current.name)
            .resizable()
            .scaledToFit()
            .task(id: visible) {
                guard !Task.isCancelled else { return }
                HomeScene.current.recordAppearance(isVisible: visible)
            }
    }
}

struct HarbourToolStyle: ViewModifier {
    var prominent = false
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .labelStyle(.iconOnly)
            .font(.title3.weight(.medium))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(prominent ? (scheme == .dark ? Color.black : .white) : ThemeTokens.textPrimary)
            .frame(width: 44, height: 44)
            .background(prominent ? ThemeTokens.brand : Color.white.opacity(scheme == .dark ? 0.13 : 0.6), in: Circle())
            .contentShape(Circle())
    }
}

struct CommitmentSummary: View {
    let title: LocalizedStringKey
    let symbol: String
    let tone: MuscatTone
    let totals: [Money]
    let caption: String
    let hidden: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                Label(title, systemImage: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tone.ink)
                ForEach(totals, id: \.currency.code) { amount in
                    CurrencyAmount(amount, hidden: hidden, symbolHeight: 13 * ThemeTokens.amountSymbolScale)
                        .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle3, stepped: ThemeTokens.fontTitle2))
                }
                Text(caption)
                    .font(.footnote)
                    .foregroundStyle(ThemeTokens.amountSecondary)
            }
            .foregroundStyle(ThemeTokens.textPrimary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(ThemeTokens.spaceMD)
            .background(tone.fill, in: RoundedRectangle(cornerRadius: ThemeTokens.cornerLG, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
