// Lightweight, accurate insight cards on the dashboard, shown only after base reporting is stable.
import SwiftUI

/// One light, readable insight derived from the user's own data. Deliberately plain text + an icon —
/// no predictions or "AI magic", just an accurate observation the deterministic data supports.
struct Insight: Identifiable, Equatable {
    let id: String      // stable per insight kind, so SwiftUI diffing is calm
    let icon: String    // SF Symbol
    let title: String
    let detail: String
}

/// Computes dashboard insights from transactions. Pure and stateless (mirrors `BalanceService` /
/// `ReportingService`) so it is trivially testable; `now`/`calendar` are injected so "this month" is
/// deterministic. Insights are spending-based: debits only, in the dominant spending currency (no
/// implicit FX), and each is emitted only when it is actually supported by data — so a card never
/// lies or shows a placeholder.
enum InsightGenerator {

    static func insights(
        transactions: [Transaction],
        categoryName: (UUID?) -> String,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,   // ACC-22: pinned zone, not .current
        transferCategoryIds: Set<UUID> = []
    ) -> [Insight] {
        // PERF-19: one shared ReportingService + a single debit-in-currency subset feeding every
        // insight, instead of re-instantiating the service and re-filtering the array per insight.
        let service = ReportingService()
        // J2-01: one currency only, chosen by actual spend volume (dominant currency) — NOT the
        // alphabetically-first `spendingCurrencies(in:).first` this used to read (the comment above
        // used to (incorrectly) call that "OMR-first"). A single stray foreign-currency debit could
        // make every insight compute in that currency while real OMR spending silently vanished.
        let settledHistory = transactions.filter { $0.status.affectsBalance && $0.date <= now }
        guard let currency = service.dominantSpendingCurrency(in: settledHistory, transferCategoryIds: transferCategoryIds),
              let thisMonth = calendar.dateInterval(of: .month, for: now) else {
            return []
        }

        // The dominant-currency debit subset, computed once. F4: transfer-category debits (ATM/CDM/moves)
        // are excluded so "top category" and "largest purchase" reflect real spending, not cash moves.
        let debits = settledHistory.filter {
            $0.direction == .debit && $0.amount.currency == currency
                && !$0.excludedFromReports
                && !ReportingService.isTransfer($0, transferCategoryIds)
        }

        // PERF-19: a single pass partitions debits into this-month / last-month and groups this
        // month by category — instead of separate filters + a categoryBreakdown re-scan.
        let lastMonth: DateInterval? = calendar.date(byAdding: .month, value: -1, to: now)
            .flatMap { calendar.dateInterval(of: .month, for: $0) }
        let priorCutoff = calendar.date(byAdding: .month, value: -1, to: now)

        var thisMonthDebits: [Transaction] = []
        var lastTotalMinor: Int64 = 0
        var thisByCategory: [UUID?: Int64] = [:]
        for tx in debits {
            if tx.date >= thisMonth.start && tx.date < thisMonth.end {
                thisMonthDebits.append(tx)
                thisByCategory[tx.categoryId, default: 0] += tx.amount.amountMinor
            } else if let lastMonth, let priorCutoff,
                      tx.date >= lastMonth.start && tx.date < lastMonth.end && tx.date <= priorCutoff {
                lastTotalMinor += tx.amount.amountMinor
            }
        }
        guard !thisMonthDebits.isEmpty else { return [] }

        var result: [Insight] = []

        // 1) Top spending category this month (largest total; deterministic id tie-break, matching
        //     categoryBreakdown so two equal categories don't flip between loads).
        if let top = thisByCategory.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return categoryKey(lhs.key) > categoryKey(rhs.key)
        }) {
            let money = Money(amountMinor: top.value, currency: currency)
            result.append(Insight(
                id: "topCategory",
                icon: "chart.pie.fill",
                title: "Top category this month",
                detail: "\(categoryName(top.key)) · \(money.displayString(showCode: false))"   // ACC-08 (category · amount — no translatable words; symbol shown on primary amounts; sentences drop the code)
            ))
        }

        // 2) This month vs last month — only when last month had spend, so the % is meaningful.
        if lastTotalMinor > 0 {
            let thisTotal = total(of: thisMonthDebits, in: currency)
            let lastTotal = Money(amountMinor: lastTotalMinor, currency: currency)
            result.append(monthOverMonth(thisTotal: thisTotal, lastTotal: lastTotal))
        }

        // 3) Largest single purchase this month, with the deterministic tie-break (ACC-30).
        if let largest = service.largestDebit(currency: currency, transactions: thisMonthDebits) {
            result.append(Insight(
                id: "largestPurchase",
                icon: "creditcard.fill",
                title: "Largest purchase this month",
                detail: "\(label(for: largest, categoryName: categoryName)) · \(largest.amount.displayString(showCode: false))"   // ACC-08
            ))
        }

        return result
    }

    /// Stable sort key for a category id (matches `CategorySpend.id`: uuid string or a fixed token).
    private static func categoryKey(_ id: UUID?) -> String {
        id?.uuidString ?? "uncategorized"
    }

    // MARK: - Private

    private static func total(of debits: [Transaction], in currency: Currency) -> Money {
        Money(amountMinor: debits.reduce(Int64(0)) { $0 + $1.amount.amountMinor }, currency: currency)
    }

    private static func monthOverMonth(thisTotal: Money, lastTotal: Money) -> Insight {
        let diff = thisTotal.amountMinor - lastTotal.amountMinor
        let percent = Int((Double(abs(diff)) / Double(lastTotal.amountMinor) * 100).rounded())
        let thisDisplay = thisTotal.displayString(showCode: false)   // ACC-08
        let icon: String
        let detail: String
        // ACC-29: a non-zero change under 0.5% rounds to 0% — emit "about the same" rather than the
        // nonsensical "0% more/less than last month". Only render the directional copy when the
        // rounded percentage is actually ≥ 1.
        if percent == 0 {
            icon = "equal"
            detail = String(localized: "You've spent \(thisDisplay) this month — about the same as last month.")
        } else if diff > 0 {
            icon = "arrow.up.right"
            detail = String(localized: "You've spent \(thisDisplay) this month — \(percent)% more than last month.")
        } else {
            icon = "arrow.down.right"
            detail = String(localized: "You've spent \(thisDisplay) this month — \(percent)% less than last month.")
        }
        return Insight(id: "monthOverMonth", icon: icon, title: "This month vs last", detail: detail)
    }

    /// R1 — display label for the largest-purchase card: the merchant when known, else the transaction's
    /// category name (a parsed purchase often carries a category but no merchant), else the localized
    /// "Unknown merchant". The category fallback only applies when a category is actually assigned, so a
    /// truly uncategorized purchase still reads "Unknown merchant" rather than the unhelpful "Uncategorized".
    private static func label(for tx: Transaction, categoryName: (UUID?) -> String) -> String {
        let trimmed = tx.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty { return trimmed }
        if tx.categoryId != nil { return categoryName(tx.categoryId) }
        return String(localized: "Unknown merchant")
    }
}

// MARK: - Localization helper

/// Localize a runtime insight title (the catalog has `en` + `ar` entries keyed by the English string) and
/// return a plain `String`. Call sites render it through the inert `Text(_ String)` initializer so an
/// `insight.title` can never be markdown/link-interpreted — the safe path versus `LocalizedStringKey(_:)`.
private func localizedTitle(_ title: String) -> String {
    String(localized: String.LocalizationValue(title))
}

// MARK: - Views

/// The dashboard's insights section: a small, calm stack of cards. Renders nothing when empty so the
/// home screen stays quiet until there is something accurate to say.
struct InsightCardsView: View {
    let insights: [Insight]
    /// R2 — optional caption clarifying that insights are computed across all accounts. The Home screen
    /// passes it only when the selected balance scope is a single account, so the figures aren't misread
    /// as a scope mismatch; nil (the default) shows no caption, keeping previews/all-accounts calm.
    /// UI1-18 — an already-localized `String` (resolved via `String(localized:)` at the call site) rendered
    /// through the inert `Text(_ String)` initializer, mirroring `scopeDescription`/`localizedTitle` rather
    /// than re-keying a runtime string as a `LocalizedStringKey`.
    var caption: String? = nil

    var body: some View {
        if insights.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Insights")
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                    if let caption {
                        Text(caption)
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                }
                ForEach(insights) { insight in
                    // H4: tap an insight to open its plain-language explanation.
                    NavigationLink {
                        InsightDetailView(insight: insight)
                    } label: {
                        InsightCardView(insight: insight)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// One insight card: an icon, a quiet title, and the readable detail line.
private struct InsightCardView: View {
    let insight: Insight

    var body: some View {
        HStack(spacing: ThemeTokens.spaceMD) {
            MuscatIcon(systemName: insight.icon, tone: .sky)
            VStack(alignment: .leading, spacing: 2) {
                // The title is a runtime String. Localize it explicitly (Arabic catalog lookup) and render
                // the resulting plain String inertly — NOT via `Text(LocalizedStringKey(runtimeString))`,
                // which would markdown-interpret the value if a title ever came from merchant/AI text.
                Text(localizedTitle(insight.title))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
                Text(insight.detail)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)   // allow the detail to wrap
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ThemeTokens.spaceMD)
        .background(ThemeTokens.backgroundSecondary)
        .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.cornerLG, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// H4 — a plain explanation page for a tapped insight: the headline figure plus a short, honest
/// "what this means" note. No predictions — it just clarifies how the deterministic number was derived.
struct InsightDetailView: View {
    let insight: Insight

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
                HStack(spacing: ThemeTokens.spaceMD) {
                    Image(systemName: insight.icon)
                        .font(ThemeTokens.fontTitle1)
                        .foregroundStyle(ThemeTokens.brand)
                        .accessibilityHidden(true)
                    Text(localizedTitle(insight.title))
                        .font(ThemeTokens.fontTitle2)
                        .foregroundStyle(ThemeTokens.textPrimary)
                }
                .accessibilityElement(children: .combine)
                Text(insight.detail)
                    .font(ThemeTokens.fontTitle3)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let explanation = Self.explanationKey(for: insight.id) {
                    Text(explanation)
                        .font(ThemeTokens.fontCallout)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ThemeTokens.spaceLG)
        }
        .muscatPage()
        .navigationTitle(localizedTitle(insight.title))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Per-kind plain-language explanation, keyed by the insight's stable id. Returns nil for an unknown
    /// kind so the page just shows the figure.
    private static func explanationKey(for id: String) -> LocalizedStringKey? {
        switch id {
        case "topCategory":
            return "This is the category you've spent the most on so far this month. Open Reports to see the full category breakdown."
        case "monthOverMonth":
            return "How your total spending this month compares with the same point last month. It counts purchases only — transfers and ATM withdrawals are left out."
        case "largestPurchase":
            return "Your single biggest purchase this month. Transfers and cash withdrawals are excluded, so this reflects real spending."
        default:
            return nil
        }
    }
}

// MARK: - Previews

private func previewCategoryName(_ id: UUID?) -> String {
    guard let id else { return "Uncategorized" }
    return SampleData.categories.first { $0.id == id }?.localizedName() ?? "Unknown category"
}

#Preview("Light") {
    ScrollView {
        InsightCardsView(insights: InsightGenerator.insights(transactions: SampleData.transactions, categoryName: previewCategoryName))
            .padding(ThemeTokens.spaceMD)
    }
    .preferredColorScheme(.light)
}

#Preview("Dark") {
    ScrollView {
        InsightCardsView(insights: InsightGenerator.insights(transactions: SampleData.transactions, categoryName: previewCategoryName))
            .padding(ThemeTokens.spaceMD)
    }
    .preferredColorScheme(.dark)
}
