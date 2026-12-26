// [comp pilot] merge target: iOS App/Ghawazi/UI/Metrics/MetricGrid.swift — implemented
//
// Part C — layout for the info-tile system. `MetricGrid` lays MetricTiles in a calm 2-column grid;
// `MetricCategoryRow` is the "By Category" line (Surrah's idea, done quietly): category name, a thin
// single-accent share bar, the share %, and a count. Single accent, no rainbow, light + dark via
// ThemeTokens.
import SwiftUI

// MARK: - Grid

/// A two-column grid that stacks at larger text sizes. Pass `onSelect` to make every tile tappable
/// (e.g. push an explainer); omit it and the tiles are inert. Tiles in a row share height (each tile
/// stretches to the row height), so the big values line up regardless of trend lines.
struct MetricGrid: View {
    let models: [MetricTileModel]
    var onSelect: ((MetricTileModel) -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var columns: [GridItem] {
        let count = dynamicTypeSize >= .xxLarge ? 1 : 2
        return Array(repeating: GridItem(.flexible(), spacing: ThemeTokens.spaceMD), count: count)
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: ThemeTokens.spaceMD) {
            ForEach(models) { model in
                MetricTile(
                    model: model,
                    action: onSelect.map { select in { select(model) } }
                )
            }
        }
    }
}

// MARK: - Category row

/// One "By Category" row: name on the left, share % and count on the right, and a thin single-accent bar
/// underneath showing the share of total spend. `share` is a 0…1 fraction (clamped). The bar is the only
/// tinted element — a quiet accent fill on a hairline track — so a stack of these reads as one calm list,
/// not a rainbow. Count is shown as a bare number (Surrah-style) and spelled out for VoiceOver.
struct MetricCategoryRow: View {
    let name: String
    /// Share of total, 0…1. Clamped defensively so a stray value can't overflow the bar.
    let share: Double
    let count: Int
    /// Single accent for the bar fill. Defaults to the brand accent so the whole list stays one color.
    var accent: Color = ThemeTokens.brand

    // Guard NaN/±inf before clamping: a 0/0 share (total spend == 0) is reachable, and `Int(NaN.rounded())`
    // traps. Non-finite collapses to 0 so both the bar width and the percent stay safe.
    private var clampedShare: Double { share.isFinite ? min(max(share, 0), 1) : 0 }
    private var percent: Int { Int((clampedShare * 100).rounded()) }
    /// C-05: locale-aware percent text (Arabic renders ٪ + Arabic-Indic digits) instead of a hardcoded
    /// ASCII "%" + Western digits.
    private var percentText: String { metricFormattedPercent(percent) }

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            PlanningValueRow {
                Text(name)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
            } value: {
                HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceSM) {
                    Text(percentText)
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textPrimary)
                    Text("\(count)")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                .monospacedDigit()
            }
            shareBar
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
    }

    /// Hairline track + accent fill. GeometryReader turns the 0…1 share into a pixel width; a Capsule
    /// keeps both track and fill soft. Height is fixed and thin so the row stays a whisper, not a chart.
    private var shareBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(ThemeTokens.separator.opacity(0.6))
                Capsule()
                    .fill(accent)
                    .frame(width: max(0, geo.size.width * clampedShare))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }

    private var accessibilityLabel: String {
        let sharePhrase = String(localized: "\(percentText) share")
        let countPhrase = count == 1
            ? String(localized: "1 transaction")
            : String(localized: "\(count) transactions")
        return "\(name), \(sharePhrase), \(countPhrase)"
    }
}

// MARK: - Previews

// merge-dep: Money / Currency (domain types) — used only to build sample display strings in previews.
private extension MetricTileModel {
    static var previewTiles: [MetricTileModel] {
        [
            MetricTileModel(
                id: "spent",
                iconSystemName: "creditcard.fill",
                label: "Spent this month",
                value: Money(amountMinor: 397_950, currency: .omr).displayString(showCode: false),
                trend: MetricTrend(deltaPercent: 12, direction: .up)
            ),
            MetricTileModel(
                id: "saved",
                iconSystemName: "arrow.down.circle.fill",
                label: "Left to spend",
                value: Money(amountMinor: 152_050, currency: .omr).displayString(showCode: false),
                trend: MetricTrend(deltaPercent: 9, direction: .down, higherIsBetter: true)
            ),
            MetricTileModel(
                id: "largest",
                iconSystemName: "bag.fill",
                label: "Largest purchase",
                value: Money(amountMinor: 84_500, currency: .omr).displayString(showCode: false),
                trend: MetricTrend(deltaPercent: 0, direction: .flat)
            ),
            MetricTileModel(
                id: "avg",
                iconSystemName: "calendar",
                label: "Average per day",
                value: Money(amountMinor: 13_265, currency: .omr).displayString(showCode: false),
                trend: nil
            ),
        ]
    }
}

private struct MetricGridPreview: View {
    private let categories: [(String, Double, Int)] = [
        ("Groceries", 0.42, 37),
        ("Dining", 0.24, 21),
        ("Transport", 0.16, 12),
        ("Bills", 0.11, 5),
        ("Other", 0.07, 9),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
                MetricGrid(models: MetricTileModel.previewTiles) { _ in }

                VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                    Text("By category")
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                    ForEach(categories, id: \.0) { name, share, count in
                        MetricCategoryRow(name: name, share: share, count: count)
                    }
                }
                .padding(ThemeTokens.spaceMD)
                .background(ThemeTokens.backgroundSecondary)
                .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.cornerLG, style: .continuous))
            }
            .padding(ThemeTokens.spaceMD)
        }
        .background(ThemeTokens.backgroundPrimary)
    }
}

#Preview("Light") {
    MetricGridPreview()
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    MetricGridPreview()
        .preferredColorScheme(.dark)
}
