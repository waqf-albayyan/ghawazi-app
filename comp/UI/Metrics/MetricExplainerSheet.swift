// [comp pilot] merge target: iOS App/Ghawazi/UI/Metrics/MetricExplainerSheet.swift — implemented
//
// Feature #7 — the "What is this?" sheet for any KPI tile. Layout deliberately mirrors
// `InsightDetailView` (UI/Home/InsightCards.swift): icon + title, the headline figure, a plain-language
// definition, a "How it's calculated" methodology block, one calm coaching note, and an optional recent
// trend line. Content comes from `MetricExplainerCatalog` so every string is bilingual (EN + MSA).
//
// The headline value is passed in ALREADY FORMATTED by the caller (Money.displayString for currency,
// a localized percent for concentration, a plain count for transactions) — this view never formats
// money itself, matching the shared money-formatting rule. Colours come only from ThemeTokens, so light
// and dark both read correctly; no hard-coded colours, no emoji (SF Symbols only).
import SwiftUI

// merge-dep: `ThemeTokens`, `MetricExplainer` / `MetricID` / `MetricExplainerCatalog`, `LocalizedText`.
// All ship in the app (ThemeTokens = design system; the catalog is the sibling file in this folder).

/// A stand-alone sheet explaining one KPI. Present it with `.sheet { MetricExplainerSheet(...) }`; it
/// carries its own `NavigationStack` + Done button so it works as a modal without ceremony. To PUSH it
/// inside an existing stack instead, use `MetricExplainerDetail` (the inner content view) directly.
public struct MetricExplainerSheet: View {
    private let explainer: MetricExplainer
    private let headlineValue: String?
    private let systemImage: String
    private let trend: [Double]?

    @Environment(\.dismiss) private var dismiss

    /// - Parameters:
    ///   - metric: which KPI this explains.
    ///   - headlineValue: the tile's current value, ALREADY formatted/localized by the caller
    ///     (e.g. `money.displayString(showCode: false)`), or nil to show the explainer without a figure.
    ///   - systemImage: override the catalog glyph; defaults to the metric's own flat SF Symbol.
    ///   - trend: optional recent series, oldest → newest, for a small sparkline. Needs ≥ 2 points.
    public init(
        metric: MetricID,
        headlineValue: String? = nil,
        systemImage: String? = nil,
        trend: [Double]? = nil
    ) {
        let explainer = MetricExplainerCatalog.explainer(for: metric)
        self.explainer = explainer
        self.headlineValue = headlineValue
        self.systemImage = systemImage ?? explainer.systemImage
        self.trend = trend
    }

    public var body: some View {
        NavigationStack {
            MetricExplainerDetail(
                explainer: explainer,
                headlineValue: headlineValue,
                systemImage: systemImage,
                trend: trend
            )
            .navigationTitle(explainer.title.resolved())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
    }
}

/// The scrolling content of the explainer, without navigation chrome — reusable when the explainer is
/// PUSHED (`NavigationLink { MetricExplainerDetail(...) }`) rather than presented as a sheet. Mirrors the
/// `InsightDetailView` body: headline figure first, then the plain-language explanation beneath.
public struct MetricExplainerDetail: View {
    let explainer: MetricExplainer
    let headlineValue: String?
    let systemImage: String
    let trend: [Double]?

    public init(
        explainer: MetricExplainer,
        headlineValue: String? = nil,
        systemImage: String? = nil,
        trend: [Double]? = nil
    ) {
        self.explainer = explainer
        self.headlineValue = headlineValue
        self.systemImage = systemImage ?? explainer.systemImage
        self.trend = trend
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {

                // Title row — icon + metric name (mirrors InsightDetailView's header).
                HStack(spacing: ThemeTokens.spaceMD) {
                    MuscatIcon(systemName: systemImage, tone: MetricID.iconTone(for: explainer.id))
                        .accessibilityHidden(true)
                    Text(explainer.title.resolved())
                        .font(ThemeTokens.fontTitle2)
                        .foregroundStyle(ThemeTokens.textPrimary)
                }

                // The headline figure, shown large when the caller supplies one. Rendered inertly via
                // Text(_ String) — it is already formatted/localized, never re-interpreted as markdown.
                if let headlineValue, !headlineValue.isEmpty {
                    Text(headlineValue)
                        .font(ThemeTokens.fontLargeTitle)
                        .fontDesign(.rounded)
                        .monospacedDigit()
                        .environment(\.layoutDirection, .leftToRight)
                        .foregroundStyle(ThemeTokens.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // What it is.
                Text(explainer.definition.resolved())
                    .font(ThemeTokens.fontTitle3)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                // Optional recent trend line.
                if let trend, trend.count >= 2 {
                    section(header: String(localized: "Recent trend")) {
                        MetricTrendLine(values: trend)
                            .frame(height: 56)
                            .accessibilityLabel(Text(String(localized: "Recent trend")))
                    }
                }

                // How it's calculated — the deterministic, transparent derivation.
                section(header: String(localized: "How it's calculated")) {
                    Text(explainer.methodology.resolved())
                        .font(ThemeTokens.fontCallout)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // One honest coaching sentence, set apart as a quiet note.
                noteCard

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ThemeTokens.spaceLG)
        }
        .muscatPage()
        .background(ThemeTokens.backgroundPrimary)
    }

    /// A labelled block: a small secondary caption above its content.
    @ViewBuilder
    private func section<Content: View>(
        header: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            Text(header)
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
            content()
        }
    }

    /// The coaching line in a calm, bordered card — set apart from the factual copy without shouting.
    private var noteCard: some View {
        HStack(alignment: .top, spacing: ThemeTokens.spaceSM) {
            Image(systemName: "lightbulb")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Good to know"))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
                Text(explainer.coaching.resolved())
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(ThemeTokens.spaceMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .muscatCard()
        .accessibilityElement(children: .combine)
    }
}

/// A minimal, self-contained sparkline for the recent-trend series. Deliberately plain — a single brand
/// stroke over a faint baseline, no axes/labels/fills (brand: calm, no chart-junk). Values are the metric
/// over recent periods, oldest → newest; time flows left→right (chart convention) in both LTR and RTL.
struct MetricTrendLine: View {
    /// Recent values, oldest first. A flat series draws a centred horizontal line.
    let values: [Double]

    var body: some View {
        GeometryReader { geo in
            let points = normalizedPoints(in: geo.size)
            ZStack {
                // Faint baseline at the series minimum, for a sense of ground.
                Path { p in
                    p.move(to: CGPoint(x: 0, y: geo.size.height))
                    p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height))
                }
                .stroke(ThemeTokens.separator, lineWidth: 1)

                // The trend stroke.
                Path { p in
                    guard let first = points.first else { return }
                    p.move(to: first)
                    for point in points.dropFirst() { p.addLine(to: point) }
                }
                .stroke(
                    ThemeTokens.brand,
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                )

                // Endpoint dot — a quiet emphasis on "where it is now".
                if let last = points.last {
                    Circle()
                        .fill(ThemeTokens.brand)
                        .frame(width: 5, height: 5)
                        .position(last)
                }
            }
        }
        .environment(\.layoutDirection, .leftToRight)   // time reads left→right even in an RTL layout
        .accessibilityHidden(true)                       // decorative; the numbers carry the meaning
    }

    /// Map values into view space. Top padding keeps the peak off the very edge; a flat series sits on
    /// the vertical centre instead of collapsing onto an axis.
    private func normalizedPoints(in size: CGSize) -> [CGPoint] {
        guard values.count >= 2, size.width > 0, size.height > 0 else { return [] }
        let minV = values.min() ?? 0
        let maxV = values.max() ?? 0
        let range = maxV - minV
        let topInset: CGFloat = 3
        let usableHeight = max(size.height - topInset * 2, 1)
        let stepX = size.width / CGFloat(values.count - 1)
        return values.enumerated().map { index, value in
            let x = CGFloat(index) * stepX
            let fraction = range > 0 ? CGFloat((value - minV) / range) : 0.5
            // Higher value → higher on screen (smaller y).
            let y = topInset + (1 - fraction) * usableHeight
            return CGPoint(x: x, y: y)
        }
    }
}

// MARK: - Previews

#if DEBUG
private let previewTrend: [Double] = [420, 510, 480, 560, 530, 610]

#Preview("Sheet · Light") {
    MetricExplainerSheet(
        metric: .totalSpend,
        headlineValue: "1,240.500",
        trend: previewTrend
    )
    .preferredColorScheme(.light)
}

#Preview("Detail · Dark · no value") {
    NavigationStack {
        MetricExplainerDetail(explainer: MetricExplainerCatalog.explainer(for: .budgetRunway))
    }
    .preferredColorScheme(.dark)
}

#Preview("Sheet · concentration") {
    MetricExplainerSheet(metric: .spendConcentration, headlineValue: "38%")
}
#endif
