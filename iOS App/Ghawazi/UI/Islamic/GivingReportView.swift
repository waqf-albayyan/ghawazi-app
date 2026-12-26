// NF-079 — Charity / sadaqah giving report.
//
// Trends annual giving, splits obligatory zakat vs voluntary sadaqah/jariyah, surfaces the top recipients,
// and (when an income base is supplied) shows giving-as-%-of-income. Every figure comes from the pure,
// deterministic `SadaqahService.givingReport` over `IslamicFinanceStore.sadaqah` — money stays integer
// minor units, one currency per total, no implicit FX, no AI, no network. **Free feature** — no entitlement
// gate (mirrors `ZakatView`). Brand is flat deep Omani green; no gradients.
import SwiftUI

struct GivingReportView: View {
    @ObservedObject var store: IslamicFinanceStore
    /// The currency to report in (the user's primary). Defaults to OMR.
    var currency: Currency = .omr
    /// Optional income base (same currency) for the %-of-income figure. nil omits that row. Supplied by the
    /// hosting tab shell, which knows the period's income — this view never invents one.
    var incomeBase: Money? = nil

    @Environment(\.locale) private var locale

    private let service = SadaqahService()

    // PE-style: compute the report once per relevant change rather than on every body pass (`store` is
    // `@ObservedObject`, so an unrelated mutation would otherwise re-aggregate the whole log).
    @State private var report: GivingReport?

    private var resolvedReport: GivingReport {
        report ?? service.givingReport(entries: store.sadaqah, currency: currency, income: incomeBase)
    }

    var body: some View {
        List {
            if resolvedReport.count == 0 {
                emptyState
            } else {
                summarySection
                if let _ = resolvedReport.givingShareBasisPoints { incomeShareSection }
                kindSplitSection
                trendSection
                recipientsSection
            }
        }
        .muscatPage()
        .navigationTitle(Text(String(localized: "giving.report.title")))
        .onAppear(perform: recompute)
        .onChange(of: store.sadaqah) { _, _ in recompute() }
        .onChange(of: currency) { _, _ in recompute() }
    }

    private func recompute() {
        report = service.givingReport(entries: store.sadaqah, currency: currency, income: incomeBase)
    }

    // MARK: - Empty state

    private var emptyState: some View {
        Section {
            VStack(alignment: .center, spacing: ThemeTokens.spaceSM) {
                Text(String(localized: "giving.report.empty.title"))
                    .font(ThemeTokens.fontBodyMedium)
                Text(String(localized: "giving.report.empty.subtitle"))
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, ThemeTokens.spaceMD)
        }
    }

    // MARK: - Total

    private var summarySection: some View {
        Section {
            PlanningValueRow(icon: MuscatIcon(systemName: "heart", tone: .mint)) {
                Text(String(localized: "giving.report.total"))
                    .font(ThemeTokens.fontBodyMedium)
            } value: {
                Text(resolvedReport.total.displayString(locale: locale))
                    .environment(\.layoutDirection, .leftToRight)
                    .font(ThemeTokens.fontTitle3.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(ThemeTokens.brand)
            }
            LabeledContent {
                Text(resolvedReport.obligatoryTotal.displayString(locale: locale))
                    .foregroundStyle(ThemeTokens.textSecondary)
            } label: {
                Text(String(localized: "giving.report.obligatory"))
            }
            LabeledContent {
                Text(resolvedReport.voluntaryTotal.displayString(locale: locale))
                    .foregroundStyle(ThemeTokens.textSecondary)
            } label: {
                Text(String(localized: "giving.report.voluntary"))
            }
        } header: {
            Text(String(localized: "giving.report.section.summary"))
        }
    }

    // MARK: - %-of-income

    private var incomeShareSection: some View {
        Section {
            if let pct = resolvedReport.givingSharePercentString() {
                PlanningValueRow(icon: MuscatIcon(systemName: "chart.pie", tone: .sky)) {
                    Text(String(localized: "giving.report.shareOfIncome"))
                        .font(ThemeTokens.fontBodyMedium)
                } value: {
                    Text(pct)
                        .font(ThemeTokens.fontTitle3.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(ThemeTokens.brand)
                }
                .accessibilityElement(children: .combine)
            }
            if let base = resolvedReport.incomeBase {
                Text(String(format: String(localized: "giving.report.shareOfIncome.basis"),
                            base.displayString(locale: locale)))
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        } header: {
            Text(String(localized: "giving.report.section.income"))
        }
    }

    // MARK: - Kind split (zakat vs sadaqah vs jariyah)

    private var kindSplitSection: some View {
        Section {
            ForEach(resolvedReport.kindSplit) { row in
                LabeledContent {
                    Text(row.total.displayString(locale: locale))
                        .foregroundStyle(ThemeTokens.textSecondary)
                } label: {
                    Text(row.kind.displayName(locale: locale))
                }
            }
        } header: {
            Text(String(localized: "giving.report.section.kinds"))
        }
    }

    // MARK: - Annual trend

    private var trendSection: some View {
        Section {
            ForEach(resolvedReport.years) { year in
                LabeledContent {
                    Text(year.total.displayString(locale: locale))
                        .foregroundStyle(ThemeTokens.brand)
                } label: {
                    Text(verbatim: String(year.year))
                        .font(ThemeTokens.fontBodyMedium)
                }
            }
        } header: {
            Text(String(localized: "giving.report.section.trend"))
        }
    }

    // MARK: - Top recipients

    private var recipientsSection: some View {
        Section {
            ForEach(resolvedReport.topRecipients) { rec in
                LabeledContent {
                    Text(rec.total.displayString(locale: locale))
                        .foregroundStyle(ThemeTokens.textSecondary)
                } label: {
                    Text(rec.recipient ?? String(localized: "giving.report.recipient.unspecified"))
                }
            }
        } header: {
            Text(String(localized: "giving.report.section.recipients"))
        }
    }
}

// Local convenience so the view reads the obligatory/voluntary totals straight off the report.
private extension GivingReport {
    var obligatoryTotal: Money {
        let minor = kindSplit
            .filter { $0.kind.isZakat }
            .reduce(Int64(0)) { $0 + $1.total.amountMinor }
        return Money(amountMinor: minor, currency: currency)
    }
    var voluntaryTotal: Money {
        let minor = kindSplit
            .filter { !$0.kind.isZakat }
            .reduce(Int64(0)) { $0 + $1.total.amountMinor }
        return Money(amountMinor: minor, currency: currency)
    }
}
