// NF-072: per-category trend detail. The category drilldown already lists raw transactions; tapping a
// category can now open *its own* monthly trend — a sparkline plus headline stats over the last N
// months. The arithmetic lives in `InsightsService.categoryTrendStats` (pure, integer minor units,
// report-calendar bucketed); this screen is purely presentational and re-uses the existing `Sparkline`,
// `CurrencyAmount` and `ThemeTokens` so it stays on the flat deep-Omani-green brand (no gradients/glows).
//
// The view takes a fully-derived `InsightsService.CategoryTrendStats` so it never re-walks transactions
// on appear — the caller (a drilldown) computes the stats once and hands them over. A nil stats value
// renders a calm empty state rather than a flat zero trend.
import SwiftUI

/// Detail screen for a single category's spend trend (NF-072). Driven entirely by precomputed
/// `InsightsService.CategoryTrendStats`; no fetching or recomputation happens here.
struct CategoryTrendDetailView: View {
    /// Display name for the category (the caller resolves id → localized name).
    let categoryName: String
    /// Derived trend stats, or `nil` when the category had no spend in the window.
    let stats: InsightsService.CategoryTrendStats?
    /// How many months the trend window spans — shown in the subtitle ("last N months").
    let months: Int

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
                header
                if let stats {
                    sparklineCard(stats)
                    statsGrid(stats)
                } else {
                    emptyState
                }
            }
            .padding(ThemeTokens.spaceMD)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .muscatPage()
        .background(ThemeTokens.backgroundPrimary)
        .navigationTitle(categoryName)
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            Text(categoryName)
                .font(ThemeTokens.fontTitle3)
                .foregroundStyle(ThemeTokens.textPrimary)
            Text(String(localized: "Trend over the last \(months) months"))
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sparklineCard(_ stats: InsightsService.CategoryTrendStats) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
            ReportAmountLine(money: stats.latest) { Text("Latest month") }
            Sparkline(points: stats.points)
                .frame(height: 56)
                .frame(maxWidth: .infinity)
            momentumRow(stats)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
    }

    @ViewBuilder
    private func momentumRow(_ stats: InsightsService.CategoryTrendStats) -> some View {
        if let momentum = stats.momentum, momentum.amountMinor != 0 {
            let up = stats.isRising
            ReportAmountLine(money: up ? momentum : momentum.negated,
                             color: up ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit,
                             prefix: up ? "+" : "−") {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(up ? String(localized: "Up vs last month") : String(localized: "Down vs last month"))
                    if let frac = stats.momentumFraction {
                        Text((up ? "+" : "") + frac.formatted(.percent.precision(.fractionLength(0))))
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    private func statsGrid(_ stats: InsightsService.CategoryTrendStats) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
            statRow(String(localized: "Total"), stats.total)
            statRow(String(localized: "Monthly average"), stats.monthlyAverage)
            statRow(String(localized: "Peak month"), stats.peak)
            statRow(String(localized: "Quietest month"), stats.trough)
            HStack {
                Text(String(localized: "Active months"))
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Spacer()
                Text("\(stats.activeMonths)")
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
    }

    private func statRow(_ label: String, _ amount: Money) -> some View {
        ReportAmountLine(money: amount) { Text(label) }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            Text(String(localized: "No spending in this category yet"))
                .font(ThemeTokens.fontCallout)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
    }
}
