// B4 — the net-worth-over-time line chart. Consumes `NetWorthSeriesStore`'s persisted `NetWorthPoint`
// series (NF-040's own doc comment already called `allPoints()` "the trend the UI draws", but nothing
// consumed it until now) and renders it atop the Accounts screen — the closest existing net-worth-
// adjacent surface, since there is no dedicated "Net Worth" screen yet. Pure-presentation: all bucketing/
// downsampling happens in `NetWorthChartFormatter`; this view only lays out whatever state that produces.
// Flat brand-green, no gradients/glow (brand rule) — matches `AdvancedChartsView`/`CashFlowView`.
import SwiftUI
import Charts

/// A calm card: header, then an empty / single-point / trend-line body depending on how much history has
/// been recorded so far. Embedded as a `List` `Section` on `AccountListView` (mirrors how
/// `LiabilityStoreListView`'s `OwedTotalCard` sits in its own leading section).
struct NetWorthTrendCard: View {
    let points: [NetWorthPoint]
    /// Stealth-balance gate (S1/SH-027), mirrors `CurrencyAmount(hidden:)` elsewhere: mask the numeric
    /// readout while keeping the trend SHAPE on screen — the line alone carries no absolute figures, the
    /// same "hide the digits, not the app" posture `CurrencyAmount`/`StealthMask` use everywhere else.
    let hidden: Bool

    private var chartPoints: [NetWorthChartPoint] { NetWorthChartFormatter.chartPoints(from: points) }
    private var state: NetWorthTrendState { .state(chartPoints) }

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            HStack(spacing: ThemeTokens.spaceSM) {
                MuscatIcon(systemName: "chart.line.uptrend.xyaxis", tone: .mint)
                    .accessibilityHidden(true)
                Text("Net worth")
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }

            switch state {
            case .empty:
                Text("Your net worth trend will appear here once Ghawazi records a few snapshots.")
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textSecondary)
            case .single(let point):
                singlePointView(point)
            case .trend(let points):
                trendView(points)
            }
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }

    // MARK: - States

    private func singlePointView(_ point: NetWorthChartPoint) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            latestRow(point)
            Text("One reading so far. The trend line appears once there are at least two.")
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    private func trendView(_ points: [NetWorthChartPoint]) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            if let latest = points.last {
                latestRow(latest)
            }
            lineChart(points)
        }
    }

    private func latestRow(_ point: NetWorthChartPoint) -> some View {
        // PORTFOLIO-REVIEW-2026-07-17 Matrix #22: a negative net worth used to be red-text-only — no
        // icon, no sign, nothing a colorblind user could read besides hue. `MoneyDirectionStatus` adds
        // the icon (hidden from VoiceOver; its `label` feeds the accessibility text below instead, since
        // "down arrow" isn't itself meaningful to read aloud) so the signal survives without color.
        // Net worth is a magnitude change, not a credit/debit event, so `.gain` here only means "the
        // figure isn't negative" — positive AND exactly-zero both render as the plain/no-icon state, only
        // negative gets the loss treatment, matching the color-only behavior this replaces exactly.
        let status: MoneyDirectionStatus? = point.netWorthMinor < 0 ? .loss : nil
        return AccountAmountRow {
            Text("Latest net worth")
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textSecondary)
        } amount: {
            HStack(spacing: ThemeTokens.spaceXS) {
                if let status {
                    Image(systemName: status.icon)
                        .font(.caption)
                        .foregroundStyle(status.tint)
                        .accessibilityHidden(true)
                }
                // ACC-08 + UX#12: locale digits + LTR-pinned amount, matching every other money readout.
                CurrencyAmount(point.netWorth, hidden: hidden, symbolHeight: 15)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(status?.tint ?? ThemeTokens.textPrimary)
                    .monospacedDigit()
            }
        }
        // .ignore + an explicit override (matching CurrencyAmount's own pattern in ThemeTokens.swift):
        // the row already contains CurrencyAmount's own accessibility element, so this replaces the
        // whole row's spoken content rather than trying to merge two independently-built labels.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.map { "\(String(localized: "Latest net worth")), \($0.label), \(accessibilityAmount(point))" }
                             ?? "\(String(localized: "Latest net worth")), \(accessibilityAmount(point))")
    }

    /// Mirrors `CurrencyAmount`'s own accessibility-label rule (ThemeTokens.swift) since `latestRow`
    /// suppresses that child element's spoken content to build one combined row-level label instead.
    private func accessibilityAmount(_ point: NetWorthChartPoint) -> String {
        hidden ? String(localized: "Amount hidden") : point.netWorth.displayString(showCode: true)
    }

    // MARK: - Chart

    /// Flat brand-green line over a CONTINUOUS date x-axis — not categorical labels like
    /// `AdvancedChartsView`'s bar charts — so irregular/sparse gaps between readings widen that stretch
    /// of the line instead of silently compressing it. Months on the axis (per the done-when), rendered
    /// in the user's chosen display calendar (S14-4), same as every other report chart.
    private func lineChart(_ points: [NetWorthChartPoint]) -> some View {
        Chart(points) { point in
            LineMark(
                x: .value("Date", point.date),
                y: .value("Net worth", majorValue(point))
            )
            // C7/UX#18-20: flat brand fill — no `.gradient`. Ghawazi is flat deep-green, no gradients.
            .foregroundStyle(ThemeTokens.brand)
            .interpolationMethod(.linear)
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .month)) { _ in
                AxisGridLine()
                AxisValueLabel(format: monthAxisFormat)
            }
        }
        .chartYAxis {
            AxisMarks { _ in
                AxisGridLine()
                // Stealth: suppress the numeric Y-axis labels too (gridlines stay so the shape still
                // reads), not just the latest-row readout above.
                if !hidden {
                    AxisValueLabel()
                }
            }
        }
        .frame(height: 200)
        // Swift Charts would otherwise expose one accessibility element per plotted point; INF#71-style,
        // collapse the whole region into a single spoken summary instead (mirrors `CurrencyAmount`).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(NetWorthChartFormatter.accessibilitySummary(points: points, hidden: hidden)))
    }

    private var monthAxisFormat: Date.FormatStyle {
        DisplayDate.style(.dateTime.month(.abbreviated).year(.twoDigits),
                          preference: FeatureFlags.persistedCalendar())
    }

    private func majorValue(_ point: NetWorthChartPoint) -> Double {
        Double(point.netWorthMinor) / Double(point.currency.minorUnitsPerMajor)
    }
}

// MARK: - Previews

private func previewPoints(count: Int, startMinor: Int64, stepMinor: Int64) -> [NetWorthPoint] {
    let calendar = Calendar.current
    return (0..<count).map { i in
        let date = calendar.date(byAdding: .day, value: -7 * (count - i), to: Date()) ?? Date()
        let net = startMinor + stepMinor * Int64(i)
        // Split arbitrarily into assets/liabilities so `netWorth` (assets − liabilities) equals `net`.
        return NetWorthPoint(date: date, assetsMinor: max(net, 0) + 50_000, liabilitiesMinor: 50_000 - min(net, 0),
                             currencyCode: "OMR")
    }
}

#Preview("Trend — Light") {
    List {
        Section {
            NetWorthTrendCard(points: previewPoints(count: 16, startMinor: 800_000, stepMinor: 15_000), hidden: false)
        }
    }
    .listStyle(.insetGrouped)
    .preferredColorScheme(.light)
}

#Preview("Trend — Dark") {
    List {
        Section {
            NetWorthTrendCard(points: previewPoints(count: 16, startMinor: 800_000, stepMinor: 15_000), hidden: false)
        }
    }
    .listStyle(.insetGrouped)
    .preferredColorScheme(.dark)
}

#Preview("Stealth hidden") {
    List {
        Section {
            NetWorthTrendCard(points: previewPoints(count: 16, startMinor: 800_000, stepMinor: 15_000), hidden: true)
        }
    }
    .listStyle(.insetGrouped)
}

#Preview("Single point") {
    List {
        Section {
            NetWorthTrendCard(points: previewPoints(count: 1, startMinor: 800_000, stepMinor: 0), hidden: false)
        }
    }
    .listStyle(.insetGrouped)
}

#Preview("Empty") {
    List {
        Section {
            NetWorthTrendCard(points: [], hidden: false)
        }
    }
    .listStyle(.insetGrouped)
}

#Preview("Many points — monthly bucketed") {
    List {
        Section {
            NetWorthTrendCard(points: previewPoints(count: 400, startMinor: 200_000, stepMinor: 2_000), hidden: false)
        }
    }
    .listStyle(.insetGrouped)
}
