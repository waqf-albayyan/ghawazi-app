// [comp pilot] merge target: iOS App/Ghawazi/UI/Metrics/MetricTile.swift — implemented
//
// Part C — the "easy-to-read info tile". Ghawazi's dashboard today speaks in sentence-style insight
// rows (see UI/Home/InsightCards.swift). Those read well but scan slowly. A MetricTile instead leads
// with the number: a quiet caption on top, one big value, a symbol shared with its explainer,
// and an optional signed trend line.
import SwiftUI

// MARK: - Model

/// The direction of a period-over-period change. Carries only what a tile needs to render a trend:
/// a magnitude (`deltaPercent`, already rounded by the caller) and which way it moved.
struct MetricTrend: Equatable {
    enum Direction: Equatable {
        case up      // value rose vs last period
        case down    // value fell vs last period
        case flat    // effectively unchanged ("about the same")
    }

    /// Rounded percentage magnitude, e.g. `12` for a 12% move. Sign is carried by `direction`, so this is
    /// read as an absolute magnitude; a negative is tolerated and shown as its absolute value.
    let deltaPercent: Int
    let direction: Direction
    /// Whether a *rise* is the good outcome. Default `false` = spend-oriented (a fall is favorable), so
    /// existing call sites keep compiling. Set `true` for income / "left to spend" tiles where up is good.
    var higherIsBetter: Bool = false

    init(deltaPercent: Int, direction: Direction, higherIsBetter: Bool = false) {
        self.deltaPercent = deltaPercent
        self.direction = direction
        self.higherIsBetter = higherIsBetter
    }

    /// B2 — builds a period-over-period trend from a current and prior figure (any Int64 magnitude:
    /// minor units, a plain count, or a percentage scaled to preserve precision). `prior` is the baseline
    /// the % move is measured against.
    ///
    /// Returns `nil` when there's nothing honest to compare: a non-positive prior baseline makes the
    /// percentage undefined (and would divide by zero), so the caller renders no trend line rather than
    /// a fabricated one — callers should treat `nil` exactly like "no trend" (matches `MetricTileModel`'s
    /// own `trend: nil` default).
    ///
    /// A move within `flatThresholdPercent` (default 1) rounds to `.flat` ("about the same") instead of a
    /// misleading "Up 0%"/"Down 1%" on essentially unchanged figures.
    static func periodOverPeriod(
        current: Int64,
        prior: Int64,
        higherIsBetter: Bool = false,
        flatThresholdPercent: Int = 1
    ) -> MetricTrend? {
        guard prior > 0 else { return nil }
        let rawPercent = Double(current - prior) / Double(prior) * 100
        // C-02: `Int(rawPercent.rounded())` traps if the magnitude exceeds Int's range — reachable on
        // corrupt/pathological data (e.g. a near-zero `prior`). Clamp to a display-sane ±999% first (and
        // guard non-finite) so a wild ratio renders as a capped "Up 999%" instead of crashing.
        guard rawPercent.isFinite else {
            return MetricTrend(deltaPercent: 999, direction: rawPercent > 0 ? .up : .down, higherIsBetter: higherIsBetter)
        }
        let deltaPercent = Int(max(-999, min(999, rawPercent)).rounded())
        guard abs(deltaPercent) > flatThresholdPercent else {
            return MetricTrend(deltaPercent: 0, direction: .flat, higherIsBetter: higherIsBetter)
        }
        return MetricTrend(
            deltaPercent: abs(deltaPercent),
            direction: deltaPercent > 0 ? .up : .down,
            higherIsBetter: higherIsBetter
        )
    }
}

/// One scannable metric. `value` is a pre-formatted display string — for money the caller builds it with
/// `Money.displayString(showCode:)` so OMR's 3 decimals and the currency mark are always correct (a tile
/// never formats money itself). `id` is a stable, caller-supplied key (e.g. "spentThisMonth") so SwiftUI
/// diffing stays calm across reloads; it defaults to a fresh UUID for throwaway/preview use.
struct MetricTileModel: Identifiable, Equatable {
    let id: String
    let iconSystemName: String   // SF Symbol only (brand rule: no emoji as UI)
    let label: String            // short caption, e.g. "Spent this month"
    let value: String            // big value, e.g. Money.displayString(showCode: false)
    let trend: MetricTrend?

    init(
        id: String = UUID().uuidString,
        iconSystemName: String,
        label: String,
        value: String,
        trend: MetricTrend? = nil
    ) {
        self.id = id
        self.iconSystemName = iconSystemName
        self.label = label
        self.value = value
        self.trend = trend
    }
}

// MARK: - Trend presentation

/// Pure mapping from a trend to its glyph / phrase / color. Kept as a small type so both `MetricTile`
/// (visible + a11y) and any future site render a trend identically.
///
/// Color convention is spend-oriented — the dominant tile is a spending figure, where a rise is a debit
/// (semanticDebit red) and a fall is a saving (semanticCredit green); "about the same" is neutral
/// (textSecondary). The +/− direction is always carried by the arrow glyph and the "Up/Down" word, so hue
/// is never the only cue (keeps color-blind users covered, matching the app's semantic-palette rule).
private enum TrendPresentation {
    static func symbol(_ t: MetricTrend) -> String {
        switch t.direction {
        case .up:   return "arrow.up.right"
        case .down: return "arrow.down.right"
        case .flat: return "equal"
        }
    }

    static func color(_ t: MetricTrend) -> Color {
        // Favorable = down for a spend metric, or up for a "higher is better" metric (income / left to
        // spend). The arrow glyph still shows the true direction, so hue is never the only cue.
        switch t.direction {
        case .flat:
            return ThemeTokens.textSecondary
        case .up, .down:
            let favorable = (t.direction == .down && !t.higherIsBetter)
                || (t.direction == .up && t.higherIsBetter)
            return favorable ? ThemeTokens.selectedCredit : ThemeTokens.selectedDebit
        }
    }

    /// Localized, already-resolved phrase (MSA-aware). `%@` carries the pre-formatted percent so the
    /// template has no bare `%` literal to escape and Arabic word order stays intact.
    static func phrase(_ t: MetricTrend) -> String {
        let pct = metricFormattedPercent(abs(t.deltaPercent))
        switch t.direction {
        case .up:   return String(localized: "Up \(pct) vs last period")
        case .down: return String(localized: "Down \(pct) vs last period")
        case .flat: return String(localized: "About the same")
        }
    }
}

/// C-05: a locale-aware percent string (Arabic gets ٪ + Arabic-Indic digits under the `ar` locale) via
/// `NumberFormatter(.percent)` instead of a hardcoded ASCII "%" + Western digits. Module-internal (not
/// nested in the private `TrendPresentation`) so `MetricGrid.swift`'s `MetricCategoryRow` can share it.
func metricFormattedPercent(_ magnitude: Int) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .percent
    formatter.maximumFractionDigits = 0
    formatter.locale = .current
    return formatter.string(from: NSNumber(value: Double(magnitude) / 100)) ?? "\(magnitude)%"
}

// MARK: - View

extension MetricID {
    static func iconTone(for id: String) -> MuscatTone {
        switch MetricID(rawValue: id) {
        case .totalSpend, .largestExpense: return .iris
        case .dailyAverage, .eomProjection: return .sky
        case .spendConcentration, .budgetRunway: return .honey
        case .safeToSpend, .whatsLeft: return .mint
        case .transactionCount, nil: return .neutral
        }
    }
}

/// A rounded card that leads with its value. Tap opens an explainer when `action` is supplied.
struct MetricTile: View {
    let model: MetricTileModel
    /// Optional tap handler (e.g. push a "how this is calculated" page). When nil the tile is inert.
    var action: (() -> Void)? = nil

    var body: some View {
        if let action {
            Button(action: action) { card }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Shows how this is calculated"))
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            header
            // Push the value block to the bottom so tiles in a row align on their big numbers even when
            // one has a trend line and the other doesn't.
            Spacer(minLength: ThemeTokens.spaceSM)
            valueText
            if let trend = model.trend {
                trendLine(trend)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
        // One spoken phrase: label, value, then the trend, instead of three disconnected fragments.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityLabel))
    }

    private var header: some View {
        let icon = MuscatIcon(systemName: model.iconSystemName, tone: MetricID.iconTone(for: model.id))
            .accessibilityHidden(true)
        let title = Text(model.label)
            .font(ThemeTokens.fontFootnote.weight(.medium))
            .foregroundStyle(ThemeTokens.textSecondary)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: ThemeTokens.spaceSM) {
                icon
                title
            }
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                icon
                title.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var valueText: some View {
        Text(model.value)
            .font(ThemeTokens.fontTitle1)
            .foregroundStyle(ThemeTokens.textPrimary)
            .monospacedDigit()
            .fontDesign(.rounded)
            .minimumScaleFactor(0.75)
            .fixedSize(horizontal: false, vertical: true)
            // Keep a monetary value in LTR so digits/currency mark never reorder under Arabic (matches
            // the app's CurrencyAmount pattern).
            .environment(\.layoutDirection, .leftToRight)
    }

    private func trendLine(_ trend: MetricTrend) -> some View {
        HStack(spacing: ThemeTokens.spaceXS) {
            Image(systemName: TrendPresentation.symbol(trend))
                .font(ThemeTokens.fontCaption)
            Text(TrendPresentation.phrase(trend))
                .font(ThemeTokens.fontFootnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(TrendPresentation.color(trend))
        .accessibilityHidden(true)   // folded into the tile's combined label
    }

    private var accessibilityLabel: String {
        var parts = [model.label, model.value]
        if let trend = model.trend { parts.append(TrendPresentation.phrase(trend)) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Previews

// merge-dep: Money / Currency (domain types) — used only to build sample display strings in previews.
private extension MetricTileModel {
    static var samples: [MetricTileModel] {
        [
            MetricTileModel(
                id: "spentThisMonth",
                iconSystemName: "creditcard.fill",
                label: "Spent this month",
                value: Money(amountMinor: 397_950, currency: .omr).displayString(showCode: false),
                trend: MetricTrend(deltaPercent: 12, direction: .up)
            ),
            MetricTileModel(
                id: "income",
                iconSystemName: "arrow.down.circle.fill",
                label: "Income this month",
                value: Money(amountMinor: 1_250_000, currency: .omr).displayString(showCode: false),
                trend: MetricTrend(deltaPercent: 8, direction: .down, higherIsBetter: true)
            ),
            MetricTileModel(
                id: "largest",
                iconSystemName: "bag.fill",
                label: "Largest purchase",
                value: Money(amountMinor: 84_500, currency: .omr).displayString(showCode: false),
                trend: MetricTrend(deltaPercent: 0, direction: .flat)
            ),
            MetricTileModel(
                id: "avgDaily",
                iconSystemName: "calendar",
                label: "Average per day",
                value: Money(amountMinor: 13_265, currency: .omr).displayString(showCode: false),
                trend: nil
            ),
        ]
    }
}

private struct MetricTilePreviewGrid: View {
    var body: some View {
        let columns = [
            GridItem(.flexible(), spacing: ThemeTokens.spaceMD),
            GridItem(.flexible(), spacing: ThemeTokens.spaceMD),
        ]
        ScrollView {
            LazyVGrid(columns: columns, spacing: ThemeTokens.spaceMD) {
                ForEach(MetricTileModel.samples) { model in
                    MetricTile(model: model) { }
                }
            }
            .padding(ThemeTokens.spaceMD)
        }
        .muscatPage()
        .background(ThemeTokens.backgroundPrimary)
    }
}

#Preview("Light") {
    MetricTilePreviewGrid()
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    MetricTilePreviewGrid()
        .preferredColorScheme(.dark)
}
