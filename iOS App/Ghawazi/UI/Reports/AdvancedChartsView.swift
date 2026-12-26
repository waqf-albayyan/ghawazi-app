// Deeper charts (native Swift Charts) shown only when advanced mode is enabled.
import SwiftUI
import Charts

/// What the advanced section should render. Decided purely from the flag + data so the gate is
/// unit-testable, and so beginners (advanced mode off) see *nothing* — not even an empty placeholder.
enum AdvancedChartsState: Equatable {
    case hidden   // advanced mode off → render nothing at all
    case empty    // advanced mode on, but there is no spending to chart
    case ready    // advanced mode on, with data to chart
}

/// Power-user charts that extend the beginner-friendly base reports: a spending trend and a
/// by-category comparison, rendered natively with Swift Charts. Gated behind advanced mode (product
/// rule: beginner-first defaults, power features behind a toggle).
///
/// `advancedMode` is passed in explicitly rather than read from the environment so the gate is a pure
/// input — easy to preview both states and to unit-test via `state(...)`. The data is the same
/// `TimeReport` / `CategorySpend` the `ReportsView` already computed; this view only visualizes it.
struct AdvancedChartsView: View {
    let advancedMode: Bool
    let report: TimeReport?
    let breakdown: [CategorySpend]
    /// Resolves a category id (or `nil`) to a display name, supplied by the host screen.
    let categoryName: (UUID?) -> String
    /// FB2-41 — optional pay-cycle trend (shown only when the user set a payday). The calendar-month
    /// trend above stays the default; this is the optional salary-cycle view.
    var payCycleReport: TimeReport? = nil
    /// FB2-43 — optional weekend-vs-weekday split (configurable weekend days).
    var weekendSplit: ReportingService.WeekendSplit? = nil
    /// Task 53 — merchant spend-nudge cards (gate read from the verified entitlement authority by the host).
    var spendNudges: [MerchantInsights.SpendNudge] = []
    var spendNudgesEntitled: Bool = false

    /// The done-when, as a pure function: advanced charts appear only when advanced mode is on.
    static func state(advancedMode: Bool, report: TimeReport?, breakdown: [CategorySpend]) -> AdvancedChartsState {
        guard advancedMode else { return .hidden }
        let hasTrend = report?.isEmpty == false
        let hasCategories = !breakdown.isEmpty
        return (hasTrend || hasCategories) ? .ready : .empty
    }

    private var state: AdvancedChartsState {
        Self.state(advancedMode: advancedMode, report: report, breakdown: breakdown)
    }

    var body: some View {
        switch state {
        case .hidden:
            EmptyView()
        case .empty:
            ChartCard(title: String(localized: "Advanced charts")) {
                Text("No spending to chart yet.")
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        case .ready:
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
                Label("Advanced charts", systemImage: "chart.xyaxis.line")
                    .font(ThemeTokens.fontSubheadline.weight(.semibold))
                    .foregroundStyle(ThemeTokens.textSecondary)

                if let report, !report.isEmpty {
                    ChartCard(title: String(localized: "Spending trend")) { trendChart(report) }
                }
                if let payCycleReport, !payCycleReport.isEmpty {
                    ChartCard(title: String(localized: "By pay cycle")) { trendChart(payCycleReport) }
                }
                if let weekendSplit, !weekendSplit.isEmpty {
                    ChartCard(title: String(localized: "Weekend vs weekday")) { weekendSplitView(weekendSplit) }
                }
                MerchantSpendNudgeView(advancedMode: advancedMode, isEntitled: spendNudgesEntitled, nudges: spendNudges)
                if !breakdown.isEmpty {
                    ChartCard(title: String(localized: "Spending by category")) { categoryChart() }
                }
            }
        }
    }

    /// FB2-43 — a calm two-row comparison of average spend per weekend day vs per weekday.
    private func weekendSplitView(_ split: ReportingService.WeekendSplit) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            splitRow(label: String(localized: "Weekend"), average: split.weekendDailyAverage, count: split.weekendCount)
            Divider()
            splitRow(label: String(localized: "Weekday"), average: split.weekdayDailyAverage, count: split.weekdayCount)
        }
    }

    private func splitRow(label: String, average: Money, count: Int) -> some View {
        HStack {
            Text(label).font(ThemeTokens.fontCallout).foregroundStyle(ThemeTokens.textSecondary)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                // UI2-02: a side with no spend must read as "no spend", not a real 0.000 average. A zero
                // average with a transaction count looks like measured data; when count == 0 show a plain
                // "No spend" label instead of printing a misleading zero figure.
                if count == 0 {
                    Text("No spend").font(ThemeTokens.fontBodyMedium).foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    // F13: use the glyph-based CurrencyAmount (matches Home/list) instead of the ISO-code
                    // displayString, which rendered "OMR 14.216" while the rest of the app shows the symbol.
                    CurrencyAmount(average, symbolHeight: 13).font(ThemeTokens.fontBodyMedium).foregroundStyle(ThemeTokens.textPrimary).monospacedDigit()
                    Text("\(count) transactions").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                }
            }
        }
    }

    // MARK: - Charts

    /// One precomputed bar: its categorical label and its plotted major-unit value (PERF-21). Building
    /// these once means `periodLabel`/`categoryName` and the minor→major conversion run a single time
    /// per bar — not once for the mark and again for the scale domain on every chart re-evaluation.
    private struct ChartPoint: Identifiable {
        let id: String      // stable: the label (period labels and category names are unique here)
        let label: String
        let value: Double
    }

    /// Spend per period as vertical bars, oldest → newest. A real chart (vs. the base report's simple
    /// inline bars) is the "deeper" view advanced mode unlocks.
    private func trendChart(_ report: TimeReport) -> some View {
        // PERF-21: resolve (label, value) once, then drive both the marks and the x scale domain.
        let window = report.buckets.suffix(120)
        let points = window.map { bucket -> ChartPoint in
            let label = periodLabel(bucket.start, report.period)
            return ChartPoint(id: label, label: label, value: majorValue(bucket.total))
        }
        return Chart {
            ForEach(points) { point in
                BarMark(
                    x: .value("Period", point.label),
                    y: .value("Spent", point.value)
                )
                // C7/UX#18-20: flat brand fill — no `.gradient`. Ghawazi is flat deep-green, no gradients.
                .foregroundStyle(ThemeTokens.selectedDebit)
            }
        }
        // Preserve chronological order on the categorical x axis (same precomputed labels).
        .chartXScale(domain: points.map(\.label))
        .frame(height: 200)
        // A-1 — a chart-level spoken headline. Children are kept (`.contain`) rather than ignored so a
        // VoiceOver user can still swipe into the individual bars for period-by-period detail; the
        // summary just means they no longer have to in order to learn what the chart says.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Spending trend",
                                   comment: "VoiceOver label for the advanced spending-trend chart"))
        .accessibilityValue(seriesSummary(
            count: window.count,
            largest: window.max(by: { $0.total < $1.total })
                .map { (periodLabel($0.start, report.period), $0.total) },
            total: window.first.map { first in
                window.dropFirst().reduce(first.total) { acc, b in (try? acc.adding(b.total)) ?? acc }
            }
        ))
    }

    /// Spend per category as horizontal bars, largest at the top.
    private func categoryChart() -> some View {
        // PERF-21: resolve category names + values once for both the marks and the y scale domain.
        let points = breakdown.map { item in
            ChartPoint(id: item.id,
                       label: categoryName(item.categoryId),
                       value: majorValue(item.total))
        }
        // UI2-01: key the categorical y axis on the unique category id, not the display name. Distinct
        // categories can resolve to the same name (e.g. two "Uncategorized"/"Unknown category" ids),
        // which would collapse the domain to fewer entries than bars and hide overlapping bars.
        let labelForID = Dictionary(points.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        return Chart {
            ForEach(points) { point in
                BarMark(
                    x: .value("Spent", point.value),
                    y: .value("Category", point.id)
                )
                // C7/UX#18-20: flat brand fill — no `.gradient`. Ghawazi is flat deep-green, no gradients.
                .foregroundStyle(ThemeTokens.selectedDebit)
                // A-1 (audit 2026-08-05) — THE fix for the one real chart-accessibility bug. The y value
                // is deliberately `point.id` (a category UUID string) so two categories that render the
                // same display name don't collapse the axis domain and hide a bar — see the UI2-01 note
                // above. But Swift Charts derives each bar's DEFAULT accessibility element from the plotted
                // values, so VoiceOver on the premium "Spending by category" chart announced a raw UUID
                // for every bar. The visual axis was already fixed via `AxisValueLabel(labelForID[...])`;
                // the spoken one was not. These two modifiers give the mark an explicit spoken identity
                // (the human name) and value (money, currency-correct and OMR-3-decimal via
                // `displayString`) without touching the plotted values the layout depends on.
                .accessibilityLabel(point.label)
                .accessibilityValue(accessibleAmount(for: point.id))
            }
        }
        // `breakdown` is sorted largest-first; reversing the domain puts the largest bar at the top.
        .chartYScale(domain: Array(points.map(\.id).reversed()))
        // Render the human-readable category name for each id-keyed tick.
        .chartYAxis {
            AxisMarks { value in
                if let id = value.as(String.self) {
                    AxisValueLabel(labelForID[id] ?? id)
                }
            }
        }
        .frame(height: CGFloat(points.count * 36 + 24))
        // A-1 — chart-level headline; children kept so per-bar navigation (now correctly named above)
        // still works.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Spending by category",
                                   comment: "VoiceOver label for the advanced by-category chart"))
        .accessibilityValue(seriesSummary(
            count: breakdown.count,
            // `breakdown` is sorted largest-first, so the first entry is the largest.
            largest: breakdown.first.map { (categoryName($0.categoryId), $0.total) },
            total: breakdown.first.map { first in
                breakdown.dropFirst().reduce(first.total) { acc, item in (try? acc.adding(item.total)) ?? acc }
            }
        ))
    }

    // MARK: - Helpers

    /// Major-unit value for charting (e.g. OMR 50.000 → 50.0). Floating point is fine here — this is
    /// display only; stored money stays integer minor units.
    private func majorValue(_ money: Money) -> Double {
        Double(money.amountMinor) / Double(money.currency.minorUnitsPerMajor)
    }

    /// A-1 — the spoken amount for one category bar, looked up by the same id the mark is keyed on.
    /// Formats through `Money.displayString`, so it is locale-aware and keeps OMR's three baisa digits,
    /// rather than the bare `Double` the default accessibility element would have read out.
    private func accessibleAmount(for id: String) -> String {
        guard let item = breakdown.first(where: { $0.id == id }) else { return "" }
        return item.total.displayString()
    }

    /// A-1 — one spoken sentence summarising a whole chart, used as the chart-level
    /// `accessibilityValue`. VoiceOver users get the headline (how many bars, the largest, the total)
    /// before deciding whether to navigate the individual marks, which is the affordance the three
    /// previously-unannotated charts lacked entirely.
    private func seriesSummary(count: Int, largest: (label: String, money: Money)?, total: Money?) -> String {
        guard count > 0, let largest, let total else {
            return String(localized: "No data to chart.",
                          comment: "Spoken summary for an advanced chart with no plottable data")
        }
        return String(
            localized: "\(count) entries, totalling \(total.displayString()). Largest: \(largest.label), \(largest.money.displayString()).",
            comment: "Spoken VoiceOver summary of an advanced chart: entry count, total, and the largest entry"
        )
    }

    /// "Jun 2026" for months; "8 Jun" for weeks. Pinned to the report calendar's zone so labels match
    /// the Asia/Muscat bucketing (ACC-22).
    private func periodLabel(_ start: Date, _ period: ReportPeriod) -> String {
        var style: Date.FormatStyle
        switch period {
        case .monthly: style = .dateTime.month(.abbreviated).year()
        case .weekly:  style = .dateTime.day().month(.abbreviated)
        }
        // S14-4: keep the Asia/Muscat bucketing zone, render in the user's chosen display calendar.
        style = DisplayDate.style(style, preference: FeatureFlags.persistedCalendar(),
                                  timeZone: ReportingService.reportCalendar.timeZone)
        return start.formatted(style)
    }
}

/// A calm, rounded card wrapping one chart with a section title.
private struct ChartCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            Text(title)
                .font(ThemeTokens.fontTitle3)
                .foregroundStyle(ThemeTokens.textPrimary)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
    }
}

// MARK: - Previews

private func previewReport() -> TimeReport {
    ReportingService().report(period: .monthly, currency: .omr, transactions: SampleData.transactions)
}

private func previewBreakdown() -> [CategorySpend] {
    ReportingService().categoryBreakdown(currency: .omr, transactions: SampleData.transactions)
}

private func previewCategoryName(_ id: UUID?) -> String {
    guard let id else { return "Uncategorized" }
    return SampleData.categories.first { $0.id == id }?.localizedName() ?? "Unknown category"
}

#Preview("Advanced on — Light") {
    ScrollView {
        AdvancedChartsView(advancedMode: true, report: previewReport(), breakdown: previewBreakdown(), categoryName: previewCategoryName)
            .padding(ThemeTokens.spaceMD)
    }
    .preferredColorScheme(.light)
}

#Preview("Advanced on — Dark") {
    ScrollView {
        AdvancedChartsView(advancedMode: true, report: previewReport(), breakdown: previewBreakdown(), categoryName: previewCategoryName)
            .padding(ThemeTokens.spaceMD)
    }
    .preferredColorScheme(.dark)
}

#Preview("Advanced off — renders nothing") {
    VStack(alignment: .leading) {
        Text("advancedMode = false → nothing below this line")
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(ThemeTokens.textSecondary)
        Divider()
        AdvancedChartsView(advancedMode: false, report: previewReport(), breakdown: previewBreakdown(), categoryName: previewCategoryName)
    }
    .padding(ThemeTokens.spaceMD)
}
