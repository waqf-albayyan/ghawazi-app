// [comp pilot] merge target: iOS App/Ghawazi/UI/Subscriptions/SubscriptionsView.swift — implemented
//
// Feature #9 — Subscriptions surface (free). Read-only screen driven purely by an injected
// `[RecurringItem]` (reuses the existing recurring model; no new store). Three summary figures from the
// pure `SubscriptionSummaryService`, an All/Active/Inactive filter, and a calm single-accent list with a
// due badge computed from `daysUntilDue`. All money formatting goes through `Money.displayString`; all
// icons are SF Symbols; light and dark both driven by `ThemeTokens`.
import SwiftUI

/// The Subscriptions screen. Injected items only — the store wiring is a merge step (the recurring
/// store already backs `RecurringListView`; this surface just reads the same items).
struct SubscriptionsView: View {
    private let items: [RecurringItem]
    private let now: Date
    private let calendar: Calendar
    private let summary: SubscriptionSummary

    @State private var filter: SubscriptionFilter = .active
    @Environment(\.dynamicTypeSize) private var typeSize

    /// - Parameters:
    ///   - items: the recurring set (subscriptions are the active `.debit` members; others still list).
    ///   - now: reference date for "due" math and the summary (injectable for tests/previews).
    init(
        items: [RecurringItem],
        now: Date = Date(),
        // merge-dep: ReportingService.reportCalendar (app Service) — Gulf-pinned so due status matches Home.
        calendar: Calendar = ReportingService.reportCalendar
    ) {
        self.items = items
        self.now = now
        self.calendar = calendar
        self.summary = SubscriptionSummaryService().summarize(items, now: now, calendar: calendar)
    }

    /// Items shown under the current segment, soonest-due first then name.
    private var filteredItems: [RecurringItem] {
        let scoped: [RecurringItem]
        switch filter {
        case .all:      scoped = items
        case .active:   scoped = items.filter(\.isActive)
        case .inactive: scoped = items.filter { !$0.isActive }
        }
        return scoped.sorted { ($0.nextDueDate, $0.name) < ($1.nextDueDate, $1.name) }
    }

    var body: some View {
        // Pushed via a NavigationLink from ToolsHubView, so it inherits the host NavigationStack —
        // no inner stack (that would double the nav bar). Mirrors ExportOptionsView.
        content
            .navigationTitle(String(localized: "Subscriptions"))
    }

    @ViewBuilder
    private var content: some View {
        if items.isEmpty {
            ContentUnavailableView {
                Label(String(localized: "No subscriptions"), systemImage: "creditcard")
            } description: {
                Text("Subscriptions and recurring bills you track will appear here.")
            }
        } else {
            List {
                Section {
                    SubscriptionSummaryHeader(summary: summary)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                Section {
                    if typeSize.isAccessibilitySize {
                        filterPicker.pickerStyle(.menu)
                    } else {
                        filterPicker
                            .pickerStyle(.segmented)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(
                                top: 0, leading: ThemeTokens.spaceMD,
                                bottom: ThemeTokens.spaceSM, trailing: ThemeTokens.spaceMD
                            ))
                    }
                }

                if filteredItems.isEmpty {
                    Section {
                        Text(filter.emptyMessage)
                            .font(ThemeTokens.fontSubheadline)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                } else {
                    Section {
                        ForEach(filteredItems) { item in
                            SubscriptionRow(item: item, calendar: calendar, now: now)
                        }
                    }
                }
            }
            .muscatPage()
            .listStyle(.insetGrouped)
        }
    }

    private var filterPicker: some View {
        Picker(String(localized: "Filter"), selection: $filter) {
            ForEach(SubscriptionFilter.allCases, id: \.self) { f in
                Text(f.title).tag(f)
            }
        }
    }
}

// MARK: - Filter

/// The All / Active / Inactive segment.
enum SubscriptionFilter: String, CaseIterable, Hashable {
    case all, active, inactive

    var title: String {
        switch self {
        case .all:      return String(localized: "All")
        case .active:   return String(localized: "Active")
        case .inactive: return String(localized: "Inactive")
        }
    }

    var emptyMessage: String {
        switch self {
        case .all:      return String(localized: "No recurring items yet.")
        case .active:   return String(localized: "No active subscriptions.")
        case .inactive: return String(localized: "No paused subscriptions.")
        }
    }
}

// MARK: - Summary header (three MetricTile-style figures)

/// The three headline figures. Kept in one currency (no FX); a footnote discloses any skipped currencies.
struct SubscriptionSummaryHeader: View {
    let summary: SubscriptionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            VStack(spacing: ThemeTokens.spaceSM) {
                SubscriptionMetricTile(
                    title: String(localized: "Monthly avg"),
                    systemImage: "calendar", tone: .sky,
                    amount: summary.monthlyAverage
                )
                Divider()
                SubscriptionMetricTile(
                    title: String(localized: "Due this month"),
                    systemImage: "calendar.badge.clock", tone: .honey,
                    amount: summary.dueThisMonth
                )
                Divider()
                SubscriptionMetricTile(
                    title: String(localized: "This year"),
                    systemImage: "chart.line.uptrend.xyaxis", tone: .mint,
                    amount: summary.totalThisYear
                )
            }
            .padding(ThemeTokens.spaceMD)
            .muscatCard()

            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(activeCountText)
                if summary.hasSkippedCurrencies { Text(skippedText) }
            }
            .font(ThemeTokens.fontFootnote)
            .foregroundStyle(ThemeTokens.textSecondary)
            .padding(.horizontal, ThemeTokens.spaceMD)
        }
    }

    private var activeCountText: String {
        String(localized: "\(summary.activeCount) active in \(summary.currency.code)")
    }

    private var skippedText: String {
        String(localized: "\(summary.skippedCurrencies.count) other currencies not shown")
    }
}

/// A single summary figure: label + monthly/yearly amount. Calm surface card, single accent.
struct SubscriptionMetricTile: View {
    let title: String
    let systemImage: String
    let tone: MuscatTone
    let amount: Money

    var body: some View {
        PlanningValueRow(icon: MuscatIcon(systemName: systemImage, tone: tone)) {
            Text(title)
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
        } value: {
            CurrencyAmount(amount, symbolHeight: 15 * ThemeTokens.amountSymbolScale)
                .font(ThemeTokens.amountFont(base: ThemeTokens.fontBodyMedium, stepped: ThemeTokens.fontTitle3).weight(.semibold))
                .foregroundStyle(ThemeTokens.textPrimary)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Row

/// One subscription: name, cadence · due description, a due badge, and the signed amount trailing.
struct SubscriptionRow: View {
    let item: RecurringItem
    let calendar: Calendar
    let now: Date

    var body: some View {
        let icon = item.isActive
            ? MuscatIcon(systemName: "repeat", tone: .sky)
            : MuscatIcon(systemName: "pause", tone: .neutral)
        PlanningValueRow(icon: icon) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(item.name)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(item.isActive ? ThemeTokens.textPrimary : ThemeTokens.textSecondary)
                if let badge = dueBadge {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: ThemeTokens.spaceXS) {
                            cadence
                            DueBadge(status: badge)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                            cadence
                            DueBadge(status: badge)
                        }
                    }
                } else {
                    cadence
                }
                Text(item.dueDateLabel).font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
            }
        } value: {
            // C-04: sign via the shared `CurrencyAmount` component (Money-formatted digits + a proper
            // minus glyph, matching TransactionListView's row convention) instead of hand-concatenating an
            // ASCII "+"/"-" onto `displayString` — that risked a double sign and mixed ASCII/Arabic-Indic
            // digit styles under the Arabic locale.
            CurrencyAmount(item.amount, prefix: item.direction == .credit ? "+" : "−",
                           symbolHeight: 15 * ThemeTokens.amountSymbolScale)
                .font(ThemeTokens.amountFont(base: ThemeTokens.fontBodyMedium, stepped: ThemeTokens.fontTitle3).weight(.semibold))
                .foregroundStyle(item.direction == .credit ? ThemeTokens.selectedCredit : ThemeTokens.selectedDebit)
        }
        .listRowDensity()
        .accessibilityElement(children: .combine)
    }

    private var cadence: some View {
        Text(item.cadenceLabel)
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(ThemeTokens.textSecondary)
    }

    /// Only active items carry a due badge; paused items are not "due".
    private var dueBadge: DueStatus? {
        guard item.isActive else { return nil }
        let days = item.daysUntilDue(from: now, calendar: calendar)
        switch days {
        case ..<0:  return .overdue
        case 0:     return .today
        case 1...7: return .soon(days)
        default:    return nil
        }
    }
}

/// The due state a row can advertise.
enum DueStatus: Hashable {
    case overdue
    case today
    case soon(Int)
}

/// A due badge with room for a wrapping label at accessibility sizes.
struct DueBadge: View {
    let status: DueStatus

    var body: some View {
        HStack(spacing: ThemeTokens.spaceXS) {
            Image(systemName: symbol)
                .accessibilityHidden(true)
            Text(label)
        }
        .font(ThemeTokens.fontCaption)
        .foregroundStyle(tint)
        .padding(.horizontal, ThemeTokens.spaceXS)
        .padding(.vertical, ThemeTokens.spaceXS)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: ThemeTokens.cornerSM, style: .continuous))
    }

    private var symbol: String {
        switch status {
        case .overdue: return "exclamationmark.circle"
        case .today:   return "clock"
        case .soon:    return "clock"
        }
    }

    private var label: String {
        switch status {
        case .overdue:        return String(localized: "Overdue")
        case .today:          return String(localized: "Due today")
        case .soon(let days):
            // Exactly one day reads "Due tomorrow" (existing key); >1 keeps the plural path.
            return days == 1
                ? String(localized: "Due tomorrow")
                : String(localized: "Due in \(days) days")
        }
    }

    private var tint: Color {
        switch status {
        case .overdue: return ThemeTokens.warningText
        case .today:   return ThemeTokens.brand
        case .soon:    return ThemeTokens.brand
        }
    }
}

// MARK: - Previews

#Preview("Light") {
    NavigationStack { SubscriptionsView(items: SampleData.recurringItems) }
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    NavigationStack { SubscriptionsView(items: SampleData.recurringItems) }
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    NavigationStack { SubscriptionsView(items: []) }
}
