// NF-071 — Committed-vs-discretionary report.
//
// The budgeting-literacy framing of `CashFlowService.recurringSplit`: it shows fixed obligations
// ("committed": rent, subscriptions, installments) versus discretionary spend, the fixed-cost ratio,
// and a month-over-month trend so the user can see whether their fixed costs are creeping up.
//
// Deterministic and free (no AI). The view is pure-presentation over `CommittedSplit` /
// `CommittedTrendPoint` already computed by `CashFlowService`; it only visualizes them, matching the
// flat deep-green brand (no gauges/glow). All money stays in integer minor units upstream.
import SwiftUI

struct CommittedSpendReportView: View {
    /// The current-period (or whole-history) split. Computed by the host via
    /// `CashFlowService.committedSplit(...)`.
    let split: CommittedSplit
    /// Oldest → newest month points, via `CashFlowService.committedTrend(...)`. May be empty.
    var trend: [CommittedTrendPoint] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                ReportCard(title: String(localized: "Committed vs discretionary")) {
                    if split.isEmpty {
                        Text(String(localized: "No spending to break down yet"))
                            .font(ThemeTokens.fontCallout)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    } else {
                        ratioView(split)
                    }
                }

                if trend.count > 1 {
                    ReportCard(title: String(localized: "Fixed-cost trend")) {
                        trendView(trend)
                    }
                }
            }
            .padding(ThemeTokens.spaceMD)
        }
        .muscatPage()
        .background(ThemeTokens.backgroundPrimary)
        .navigationTitle(Text(String(localized: "Committed spend")))
    }

    // MARK: - Ratio

    @ViewBuilder
    private func ratioView(_ split: CommittedSplit) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            // The headline fixed-cost percentage.
            HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceXS) {
                Text(percentString(split.fixedCostRatio))
                    .font(ThemeTokens.fontTitle1)
                    .foregroundStyle(ThemeTokens.brand)
                    .monospacedDigit()
                Text(String(localized: "of spend is committed"))
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }

            ProgressView(value: clampedRatio(split.fixedCostRatio))
                .tint(ThemeTokens.brand)
                .accessibilityLabel(Text(String(localized: "Committed share")))
                .accessibilityValue(Text(percentString(split.fixedCostRatio)))

            amountRow(label: String(localized: "Committed"), amount: split.committed, color: ThemeTokens.brand)
            amountRow(label: String(localized: "Discretionary"), amount: split.discretionary, color: ThemeTokens.textSecondary)
        }
    }

    private func amountRow(label: String, amount: Money, color: Color) -> some View {
        ReportAmountLine(money: amount) {
            Text(label).foregroundStyle(color)
        }
    }

    // MARK: - Trend

    @ViewBuilder
    private func trendView(_ points: [CommittedTrendPoint]) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            ForEach(points) { point in
                HStack {
                    Text(monthLabel(point.monthStart))
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .frame(width: 64, alignment: .leading)
                    ProgressView(value: clampedRatio(point.split.fixedCostRatio))
                        .tint(ThemeTokens.brand)
                    Text(percentString(point.split.fixedCostRatio))
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(monthLabel(point.monthStart)))
                .accessibilityValue(Text(percentString(point.split.fixedCostRatio)))
            }
        }
    }

    // MARK: - Helpers

    /// Clamp a ratio into `[0, 1]` so `ProgressView(value:)` never over-/under-fills and stays
    /// consistent with the clamped headline percent.
    private func clampedRatio(_ ratio: Double) -> Double {
        Swift.min(1, Swift.max(0, ratio))
    }

    private func percentString(_ fraction: Double) -> String {
        return clampedRatio(fraction).formatted(.percent.precision(.fractionLength(0)))
    }

    private func monthLabel(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).year(.twoDigits))
    }
}

/// A calm, flat card wrapping one report section (mirrors `CashFlowView`'s card; kept local so this
/// file owns its presentation and adds no cross-file dependency).
private struct ReportCard<Content: View>: View {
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

#Preview("Committed spend") {
    let split = CashFlowService().committedSplit(currency: .omr, transactions: SampleData.transactions)
    let trend = CashFlowService().committedTrend(currency: .omr, transactions: SampleData.transactions)
    return NavigationStack {
        CommittedSpendReportView(split: split, trend: trend)
    }
}
