import SwiftUI

/// Opaque, adaptive colours for decorative category motifs. Money and warnings
/// always use the selected semantic palette, independently of these hues.
enum MuscatTone: CaseIterable {
    case mint, honey, sky, iris, neutral

    private typealias Swatch = (fill: UInt32, ink: UInt32, chart: UInt32)

    private var shades: (light: Swatch, dark: Swatch) {
        switch self {
        case .mint:    ((0xDDF0E9, 0x206B55, 0x47987A), (0x203F3B, 0x89DCB3, 0x71C5A3))
        case .honey:   ((0xFFEBCF, 0xA44420, 0xE19A55), (0x443127, 0xFFC087, 0xF8AF65))
        case .sky:     ((0xDFEDF9, 0x236594, 0x6C9DC5), (0x223B52, 0x9ED4FF, 0x85B7E1))
        case .iris:    ((0xEFEBFD, 0x70509A, 0x9685BF), (0x332F46, 0xCDB6FF, 0xB6A4E4))
        case .neutral: ((0xEEEEE7, 0x4C625D, 0x708A83), (0x1F3138, 0xAEC1C1, 0x94B6AD))
        }
    }

    var ink: Color { .adaptive(shades.light.ink, shades.dark.ink) }
    var fill: Color { .adaptive(shades.light.fill, shades.dark.fill) }
    var chart: Color { .adaptive(shades.light.chart, shades.dark.chart) }

    static func category(_ category: Category?) -> Self {
        guard let category else { return .neutral }
        switch category.parentId ?? category.id {
        case SampleData.catFoodId, SampleData.catElectricityId, SampleData.catMedicalId: return .honey
        case SampleData.catTransportId, SampleData.catTravelId, SampleData.catInternetId,
             SampleData.catPhoneId: return .sky
        case SampleData.catShoppingId, SampleData.catEducationId, SampleData.catEntertainmentId,
             SampleData.catLoansId: return .iris
        default: return category.direction == .transfer ? .neutral : .mint
        }
    }
}

extension Color {
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16 & 255) / 255,
                           green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
}

private struct MuscatCategoryMapKey: EnvironmentKey {
    static let defaultValue = CategoryAppearanceMap()
}

extension EnvironmentValues {
    var muscatCategories: CategoryAppearanceMap {
        get { self[MuscatCategoryMapKey.self] }
        set { self[MuscatCategoryMapKey.self] = newValue }
    }
}

struct MuscatIcon: View {
    let systemName: String
    let tone: MuscatTone
    private let categoryID: UUID?
    @Environment(\.muscatCategories) private var categories
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 42

    init(systemName: String, tone: MuscatTone) {
        self.systemName = systemName
        self.tone = tone
        categoryID = nil
    }

    init(category: Category?) {
        categoryID = category?.id
        tone = .category(category)
        switch category?.defaultIconName {
        case "cart.fill": systemName = "basket"
        case "car.fill": systemName = "car"
        case "house.fill": systemName = "house"
        case "bag.fill": systemName = "bag"
        default: systemName = category?.defaultIconName ?? "tag"
        }
    }

    var body: some View {
        let override = categoryID.flatMap { categories.appearance(for: $0) }
        let size = min(diameter, 54)
        Image(systemName: override?.symbolName ?? systemName)
            .symbolVariant(.none)
            .font(.system(size: size * 0.48, weight: .medium))
            .foregroundStyle(tone.ink)
            .frame(width: size, height: size)
            .background(tone.fill, in: Circle())
            .overlay {
                if let color = override?.color {
                    Circle().strokeBorder(color, lineWidth: 2)
                }
            }
            .accessibilityHidden(true)
    }
}

struct MuscatFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        Form(configuration)
            .formStyle(.grouped)
            .muscatPage()
    }
}

extension View {
    func muscatCard() -> some View {
        background(ThemeTokens.surface,
                   in: RoundedRectangle(cornerRadius: ThemeTokens.cornerLG, style: .continuous))
    }

    func muscatPage() -> some View {
        scrollContentBackground(.hidden)
            .background(ThemeTokens.backgroundPrimary.ignoresSafeArea())
    }
}

/// Status and recovery surfaces can appear before the tab shell has loaded.
struct MuscatStatusPage<Actions: View>: View {
    let symbol: String
    let tone: MuscatTone
    let title: LocalizedStringKey
    let detail: Text
    @ViewBuilder var actions: Actions

    var body: some View {
        ContentUnavailableView {
            VStack(spacing: ThemeTokens.spaceMD) {
                MuscatIcon(systemName: symbol, tone: tone)
                    .accessibilityHidden(true)
                Text(title)
                    .font(ThemeTokens.fontTitle2)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
        } description: {
            detail
                .font(ThemeTokens.fontBody)
                .foregroundStyle(ThemeTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } actions: {
            actions.controlSize(.large)
        }
        .muscatPage()
    }
}

/// Keep feedback legible on the illustrated header. A second line is cheaper
/// than compressing an action or truncating a translated explanation.
struct MuscatNotice: View {
    let message: String
    let symbol: String
    let tone: MuscatTone
    let button: LocalizedStringKey
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ThemeTokens.spaceSM))
            : AnyLayout(HStackLayout(spacing: ThemeTokens.spaceSM))
        layout {
            MuscatHubRow(icon: symbol, tone: tone, title: message)
            Button(action: action) {
                Text(button)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
        }
        .padding(.horizontal, ThemeTokens.spaceMD)
        .padding(.vertical, ThemeTokens.spaceXS)
        .muscatCard()
        .padding(.horizontal, ThemeTokens.spaceMD)
        .padding(.vertical, ThemeTokens.spaceXS)
        .accessibilityElement(children: .contain)
    }
}
