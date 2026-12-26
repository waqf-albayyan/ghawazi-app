// Phase 8 "Insights & Wrapped" screen: monthly money story (62), year-in-review (63), category trend
// sparklines (64), top growing/shrinking categories (65), rest-of-month forecast (66), savings-rate
// indicator (67), personal-baseline comparison (68), a branded monthly statement PDF export (69), and a
// month stepper (B6) so the story can be reviewed for any past month with data.
//
// All analytics are pure (`InsightsService` / `ReportingService`); recomputation is in-memory so
// switching the month/currency is instant. All charts are local.
import SwiftUI

@MainActor
final class InsightsViewModel: ObservableObject {

    /// The currency the insights are shown in. `nil` before load / when there is no spending.
    @Published private(set) var currency: Currency?
    @Published private(set) var availableCurrencies: [Currency] = []
    @Published private(set) var hasLoaded = false

    @Published private(set) var story: MonthlyStory?
    @Published private(set) var forecast: MonthForecast?
    @Published private(set) var baseline: BaselineComparison?
    @Published private(set) var trends: [CategoryTrend] = []
    @Published private(set) var growing: [CategoryMovement] = []
    @Published private(set) var shrinking: [CategoryMovement] = []
    @Published private(set) var wrapped: YearWrapped?

    /// B6 — the month every derivation is anchored to. Starts at the calendar month containing `now`
    /// and steps via `stepMonth(by:)`; forward stepping is capped at that starting month (you can look
    /// back at history, never forward past "today").
    @Published private(set) var referenceMonth: Date

    /// The real "today" this instance was created with (wall clock in the app, a fixed clock in tests).
    /// Distinct from `referenceMonth`, which the user can step away from it — `now` still anchors the
    /// forward-stepping cap and decides whether the rest-of-month forecast makes sense to show.
    ///
    /// J3-08: no longer frozen for the view model's whole lifetime — `refreshClock()` re-reads the wall
    /// clock (called on scene-phase `.active`), so a forecast left open across a month boundary/overnight
    /// stops being computed against a stale "now". Tests still pin it via the `now:` init parameter.
    private(set) var now: Date

    /// J3-07 — true when the most recent `load()` failed to fetch (a store error), distinct from a
    /// successful load that simply found nothing. The view shows a "couldn't load" state with a retry
    /// action instead of misreporting a store failure as "no insights yet".
    @Published private(set) var loadFailed = false

    private let fetchTransactions: () async throws -> [Transaction]
    private let insights = InsightsService()
    private let calendar: Calendar
    private var loaded: [Transaction] = []

    /// B6 — the calendar month containing `now`, i.e. the forward-stepping ceiling.
    private var currentMonthStart: Date {
        calendar.dateInterval(of: .month, for: now)?.start ?? calendar.startOfDay(for: now)
    }

    /// B6 — true while `referenceMonth` is strictly before the current month (there is a "forward" to
    /// step to). The chevron.forward control disables once this is false.
    var canStepForward: Bool { referenceMonth < currentMonthStart }

    /// B6 — true while stepping back would still land on/after the earliest transaction on record
    /// (across all currencies). With no transactions at all, back-stepping is allowed freely since
    /// there is no data-driven floor to enforce.
    var canStepBack: Bool {
        guard let earliest = loaded.map(\.date).min() else { return true }
        let earliestMonth = calendar.dateInterval(of: .month, for: earliest)?.start ?? earliest
        return referenceMonth > earliestMonth
    }

    /// B6 — move the reference month back (`delta < 0`) or forward (`delta > 0`), clamped so it never
    /// passes the current month (`currentMonthStart`) or goes earlier than the earliest transaction on
    /// record (mirrors `canStepBack`). A no-op past either bound, regardless of how large `delta` is.
    func stepMonth(by delta: Int) {
        guard let stepped = calendar.date(byAdding: .month, value: delta, to: referenceMonth) else { return }
        var capped = min(stepped, currentMonthStart)
        if let earliest = loaded.map(\.date).min() {
            let earliestMonth = calendar.dateInterval(of: .month, for: earliest)?.start ?? earliest
            capped = max(capped, earliestMonth)
        }
        guard capped != referenceMonth else { return }
        referenceMonth = capped
        recompute()
    }

    /// The `referenceMonth`'s debits in `currency` — used to build the PDF category breakdown so the
    /// statement table reconciles with the on-screen story. Reads the in-memory loaded set (no refetch).
    func monthDebits(currency: Currency) -> [Transaction] {
        let interval = calendar.dateInterval(of: .month, for: referenceMonth)
            ?? DateInterval(start: calendar.startOfDay(for: referenceMonth), duration: 0)
        // F4: exclude transfer-category debits so the statement PDF breakdown reconciles with the
        // on-screen story totals (which also drop transfers).
        // J3-02: also exclude `!excludedFromReports` and `.declined` — the story's `monthlyStory` (via
        // `categoryBreakdown`) already drops both, so the PDF table didn't sum to its own summary rows
        // without them.
        return loaded.filter {
            $0.direction == .debit && $0.amount.currency == currency
                && !$0.excludedFromReports && $0.status.affectsBalance
                && $0.date >= interval.start && $0.date < interval.end
                && !ReportingService.isTransfer($0, transferCategoryIds)
        }
    }

    /// How many months the trend sparklines + personal baseline look back over.
    static let trendMonths = 6
    static let baselineMonths = 3

    /// F4: transfer-category ids whose transactions (ATM/CDM/account moves) are dropped from all
    /// spending insights — they are money moved, not spent or earned. Exposed read-only so the PDF
    /// export's `categoryBreakdown` drops the same transfers as the on-screen story.
    private(set) var transferCategoryIds: Set<UUID>

    init(
        fetchTransactions: @escaping () async throws -> [Transaction],
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,
        categories: [Category] = []
    ) {
        self.fetchTransactions = fetchTransactions
        self.now = now
        self.calendar = calendar
        self.referenceMonth = calendar.dateInterval(of: .month, for: now)?.start ?? calendar.startOfDay(for: now)
        self.transferCategoryIds = Set(categories.filter { $0.direction == .transfer }.map(\.id))
    }

    /// J3-07: the fetch is no longer swallowed with `try? … ?? []` — a store failure now propagates so
    /// `load()` can distinguish "the store errored" (`loadFailed`) from "there's genuinely nothing yet".
    convenience init(repository: any TransactionRepository, now: Date = Date(), categories: [Category] = []) {
        self.init(fetchTransactions: { try await repository.fetch(query: TransactionQuery()) }, now: now, categories: categories)
    }

    func load() async {
        do {
            loaded = try await fetchTransactions()
            loadFailed = false
        } catch {
            loadFailed = true
        }
        availableCurrencies = ReportingService().spendingCurrencies(in: loaded)
        if currency == nil || !(availableCurrencies.contains { $0.code == currency?.code }) {
            currency = availableCurrencies.first
        }
        // P-2: the whole-ledger aggregation runs off the main actor; the cheap callers keep `recompute()`.
        await recomputeOffActor()
        hasLoaded = true
    }

    /// J3-08 — re-read the wall clock and recompute. Called on scene-phase `.active` (mirroring
    /// `RootTabView`'s foreground-refresh convention) so a forecast/month-boundary decision that was made
    /// at construction time doesn't go stale across an overnight background or a month rollover. A no-op
    /// when the clock hasn't actually moved into a different instant worth recomputing for (cheap
    /// idempotent guard — recompute() itself is inexpensive, so this mainly avoids a redundant publish).
    func refreshClock(_ date: Date = Date()) {
        guard date != now else { return }
        now = date
        recompute()
    }

    func select(currency: Currency) {
        guard currency.code != self.currency?.code else { return }
        self.currency = currency
        recompute()
    }

    // MARK: - P-2: the derivation, extracted so it can run off the main actor
    //
    // Same treatment as `ReportsViewModel` (see its `ReportsDerived` note). `InsightsViewModel` fetched
    // the whole ledger and then ran `monthlyStory`, a baseline, a forecast, `categoryTrends`,
    // `categoryMovements` and `yearWrapped` over it INLINE on the `@MainActor`. `yearWrapped` alone is an
    // all-year scan. Only the PDF export was ever detached (`renderStatementData`), never the load path.
    struct InsightsDerived: Sendable {
        var story: MonthlyStory?
        var forecast: MonthForecast?
        var baseline: BaselineComparison?
        var trends: [CategoryTrend] = []
        var growing: [CategoryMovement] = []
        var shrinking: [CategoryMovement] = []
        var wrapped: YearWrapped?
    }

    struct InsightsInputs: Sendable {
        var loaded: [Transaction]
        var currency: Currency?
        var transferCategoryIds: Set<UUID>
        var referenceMonth: Date
        var currentMonthStart: Date
        var now: Date
        var calendar: Calendar
        var insights: InsightsService
    }

    private func currentInputs() -> InsightsInputs {
        InsightsInputs(loaded: loaded, currency: currency, transferCategoryIds: transferCategoryIds,
                       referenceMonth: referenceMonth, currentMonthStart: currentMonthStart,
                       now: now, calendar: calendar, insights: insights)
    }

    private func apply(_ d: InsightsDerived) {
        story = d.story
        forecast = d.forecast
        baseline = d.baseline
        trends = d.trends
        growing = d.growing
        shrinking = d.shrinking
        wrapped = d.wrapped
    }

    private func recompute() {
        // Synchronous path for the cheap callers (`refreshClock`, currency switch) — they change one
        // input and are expected to land in the same turn.
        apply(Self.derive(currentInputs()))
    }

    /// Off-main-actor derivation for `load()`, the path that runs over a freshly-fetched whole ledger.
    private func recomputeOffActor() async {
        let inputs = currentInputs()
        let derived = await Task.detached(priority: .userInitiated) { Self.derive(inputs) }.value
        apply(derived)
    }

    /// The whole derivation, pure. `nonisolated static` so it provably cannot touch actor state.
    nonisolated static func derive(_ i: InsightsInputs) -> InsightsDerived {
        var out = InsightsDerived()
        guard let currency = i.currency else { return out }

        // F4: drop transfer-category transactions (ATM/CDM/account moves) before deriving any spending
        // insight — they are not spending or income, so they must not skew the story, trends, baselines,
        // movements, or wrapped. Default (no transfer categories) leaves `visible == loaded`.
        let visible = i.loaded.filter { !ReportingService.isTransfer($0, i.transferCategoryIds) }
        out.story = i.insights.monthlyStory(currency: currency, transactions: visible, reference: i.referenceMonth, calendar: i.calendar)

        let priorAvg = i.insights.monthlySpendBaseline(
            currency: currency, transactions: visible,
            months: baselineMonths, reference: i.referenceMonth, calendar: i.calendar
        )
        // B6 — a rest-of-month forecast only means something for the month still in progress: a fully
        // elapsed past month has no "remaining days" to project. Show it only while viewing the actual
        // current month, and anchor it on the real wall clock (`now`), not `referenceMonth`.
        out.forecast = i.referenceMonth == i.currentMonthStart
            ? i.insights.restOfMonthForecast(
                currency: currency, transactions: visible, now: i.now,
                baseline: priorAvg.amountMinor > 0 ? priorAvg : nil, calendar: i.calendar
            )
            : nil
        out.baseline = i.insights.baselineComparison(
            currency: currency, transactions: visible,
            baselineMonths: baselineMonths, reference: i.referenceMonth, calendar: i.calendar
        )

        out.trends = Array(i.insights.categoryTrends(
            currency: currency, transactions: visible,
            months: trendMonths, reference: i.referenceMonth, calendar: i.calendar
        ).prefix(5))

        let curRange = Self.monthRange(i.referenceMonth, calendar: i.calendar)
        let prevRange = Self.monthRange(i.calendar.date(byAdding: .month, value: -1, to: i.referenceMonth) ?? i.referenceMonth,
                                        calendar: i.calendar)
        let movements = i.insights.categoryMovements(
            currency: currency, transactions: visible, current: curRange, previous: prevRange
        )
        out.growing = i.insights.topGrowing(movements, limit: 3)
        out.shrinking = i.insights.topShrinking(movements, limit: 3)

        out.wrapped = i.insights.yearWrapped(
            currency: currency, transactions: visible,
            year: i.calendar.component(.year, from: i.referenceMonth), calendar: i.calendar
        )
        return out
    }

    /// P-2: pure form so the off-actor derivation shares one implementation with the instance helper.
    nonisolated static func monthRange(_ date: Date, calendar: Calendar) -> Range<Date> {
        let interval = calendar.dateInterval(of: .month, for: date)
            ?? DateInterval(start: calendar.startOfDay(for: date), duration: 0)
        return interval.start..<interval.end
    }

    private func monthRange(_ date: Date) -> Range<Date> {
        Self.monthRange(date, calendar: calendar)
    }
}

struct InsightsView: View {
    @StateObject private var viewModel: InsightsViewModel
    private let categories: [Category]
    private let categoryNamesById: [UUID: String]

    @State private var statement: StatementShareItem?
    /// J3-09 — true while the statement PDF is rendering off the main actor.
    @State private var isExportingStatement = false
    /// J3-08 — re-reads the wall clock on foreground so a stale forecast doesn't linger across a
    /// month boundary/overnight background.
    @Environment(\.scenePhase) private var scenePhase

    init(repository: any TransactionRepository, entitlement _: EntitlementCoordinator, categories: [Category] = []) {
        _viewModel = StateObject(wrappedValue: InsightsViewModel(repository: repository, categories: categories))
        self.categories = categories
        self.categoryNamesById = Dictionary(categories.map { ($0.id, $0.localizedName()) }, uniquingKeysWith: { f, _ in f })
    }

    init(viewModel: InsightsViewModel, entitlement _: EntitlementCoordinator, categories: [Category] = []) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.categories = categories
        self.categoryNamesById = Dictionary(categories.map { ($0.id, $0.localizedName()) }, uniquingKeysWith: { f, _ in f })
    }

    private func categoryName(_ id: UUID?) -> String {
        guard let id else { return String(localized: "Uncategorized") }
        return categoryNamesById[id] ?? String(localized: "Unknown category")
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemeTokens.backgroundPrimary)
            .navigationTitle("Insights")
            .toolbar { toolbarContent }
            .sheet(item: $statement) { item in StatementShareSheet(data: item.data) }
            .task { await viewModel.load() }
            .refreshable { await viewModel.load() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { viewModel.refreshClock() }
            }
    }

    @ViewBuilder
    private var content: some View {
        if !viewModel.hasLoaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.loadFailed {
            // J3-07: a store failure reads as "couldn't load", never as "no insights yet".
            loadFailedState
        } else {
            ScrollView {
                VStack(spacing: ThemeTokens.spaceLG) {
                    // B6 — always visible (even when the selected month is empty) so the user can step
                    // to whichever prior month has a story.
                    monthStepper

                    if let story = viewModel.story, !story.isEmpty {
                        MonthlyStoryCard(story: story, topCategoryName: categoryName(story.topCategory?.categoryId))
                        if let savings = story.savingsRate { SavingsRateCard(rate: savings) }
                        if let forecast = viewModel.forecast { ForecastCard(forecast: forecast) }
                        // F7: only show "Vs your usual" once there's a real prior-months baseline. With a
                        // single month of data the average is 0, making the comparison meaningless.
                        if let baseline = viewModel.baseline, baseline.baseline.amountMinor > 0 {
                            BaselineCard(comparison: baseline)
                        }

                        if !viewModel.trends.isEmpty {
                            TrendSparklinesCard(trends: viewModel.trends, name: categoryName)
                        }
                        if !viewModel.growing.isEmpty || !viewModel.shrinking.isEmpty {
                            MoversCard(growing: viewModel.growing, shrinking: viewModel.shrinking, name: categoryName)
                        }

                        if let wrapped = viewModel.wrapped, !wrapped.isEmpty {
                            WrappedCard(wrapped: wrapped, name: categoryName)
                        }

                        exportButton(story: story)
                    } else {
                        ContentUnavailableView(
                            "No insights yet",
                            systemImage: "sparkles",
                            description: Text("Try a different month, or once you have spending, your money story appears here.")
                        )
                        .padding(.top, ThemeTokens.spaceXL)
                    }
                }
                .padding(ThemeTokens.spaceMD)
            }
            .muscatPage()
        }
    }

    /// B6 — back/forward chevrons + the reference month label. `chevron.backward`/`.forward` (not
    /// `.left`/`.right`) so the direction auto-mirrors under RTL — "forward" stays "toward more recent",
    /// which reads as the trailing direction in both layout directions.
    private var monthStepper: some View {
        HStack {
            Button {
                viewModel.stepMonth(by: -1)
            } label: {
                Image(systemName: "chevron.backward")
                    .font(ThemeTokens.fontBody.weight(.semibold))
                    .foregroundStyle(viewModel.canStepBack ? ThemeTokens.textPrimary : ThemeTokens.textTertiary)
            }
            .disabled(!viewModel.canStepBack)
            .accessibilityLabel(String(localized: "Previous month"))

            Spacer()

            // J3-03: rendered via the shared report-calendar-pinned formatter, not the device's raw
            // Gregorian formatting (mirrors the story header + PDF fix below).
            Text(insightsMonthLabel(viewModel.referenceMonth))
                .font(ThemeTokens.fontSubheadline.weight(.medium))
                .foregroundStyle(ThemeTokens.textPrimary)

            Spacer()

            Button {
                viewModel.stepMonth(by: 1)
            } label: {
                Image(systemName: "chevron.forward")
                    .font(ThemeTokens.fontBody.weight(.semibold))
                    .foregroundStyle(viewModel.canStepForward ? ThemeTokens.textPrimary : ThemeTokens.textTertiary)
            }
            .disabled(!viewModel.canStepForward)
            .accessibilityLabel(String(localized: "Next month"))
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if viewModel.availableCurrencies.count > 1 {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ForEach(viewModel.availableCurrencies, id: \.code) { currency in
                        Button { viewModel.select(currency: currency) } label: {
                            if currency.code == viewModel.currency?.code {
                                Label(currency.code, systemImage: "checkmark")
                            } else { Text(currency.code) }
                        }
                    }
                } label: {
                    Text(viewModel.currency?.code ?? "").font(ThemeTokens.fontSubheadline.weight(.medium))
                }
            }
        }
    }

    private func exportButton(story: MonthlyStory) -> some View {
        Button {
            Task { await exportStatement(story: story) }
        } label: {
            if isExportingStatement {
                HStack(spacing: ThemeTokens.spaceSM) {
                    ProgressView()
                    Text(String(localized: "insights.export.preparing", defaultValue: "Preparing statement…"))
                }
                .frame(maxWidth: .infinity)
            } else {
                Label("Export monthly statement", systemImage: "doc.richtext")
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.bordered)
        .tint(ThemeTokens.brand)
        .disabled(isExportingStatement)
    }

    /// J3-09 — render the PDF off the main actor (`MonthlyStatementPDFRenderer.render` is documented
    /// "safe to call off the main actor"), so a multi-page statement built from a large ledger doesn't
    /// freeze the tap gesture / scroll. Mirrors `HomeViewModel.load()`'s `Task.detached(...).value`
    /// pattern: only Sendable value snapshots are captured (no `self`), the heavy work runs detached, and
    /// state is written back after resuming on the calling (main) context.
    private func exportStatement(story: MonthlyStory) async {
        guard !isExportingStatement else { return }
        isExportingStatement = true
        let debits = viewModel.monthDebits(currency: story.currency)
        let transferCategoryIds = viewModel.transferCategoryIds
        let names = categoryNamesById
        let data = await Task.detached(priority: .userInitiated) {
            Self.renderStatementData(
                story: story, debits: debits, transferCategoryIds: transferCategoryIds, categoryNamesById: names
            )
        }.value
        isExportingStatement = false
        statement = StatementShareItem(data: data)
    }

    /// Build the branded statement PDF from the current story + breakdown. `nonisolated`/`static` and
    /// free of `self` so it can run inside `Task.detached` (J3-09) — every input is a `Sendable` value
    /// snapshot the caller already captured.
    nonisolated private static func renderStatementData(
        story: MonthlyStory,
        debits: [Transaction],
        transferCategoryIds: Set<UUID>,
        categoryNamesById: [UUID: String]
    ) -> Data {
        let locale = Locale.current
        // J3-03: mirrors ReportsViewModel.bucketLabel — pinned to the report calendar's Asia/Muscat
        // timezone (not the device's) and honors the user's Hijri calendar preference.
        let monthLabel = insightsMonthLabel(story.monthStart)
        var summary: [StatementContent.Row] = [
            .init(label: String(localized: "Total spent"), amount: story.totalSpent.displayString(locale: locale, showCode: true)),
            .init(label: String(localized: "Total income"), amount: story.totalIncome.displayString(locale: locale, showCode: true)),
            .init(label: String(localized: "Net"), amount: story.net.displayString(locale: locale, showCode: true))
        ]
        if let rate = story.savingsRate {
            summary.append(.init(
                label: String(localized: "Savings rate"),
                amount: rate.rate.formatted(.percent.precision(.fractionLength(0)))
            ))
        }
        let breakdown = ReportingService().categoryBreakdown(
            currency: story.currency,
            transactions: debits,
            transferCategoryIds: transferCategoryIds
        )
        func name(_ id: UUID?) -> String {
            guard let id else { return String(localized: "Uncategorized") }
            return categoryNamesById[id] ?? String(localized: "Unknown category")
        }
        let categories = breakdown.map { item in
            StatementContent.Row(
                label: name(item.categoryId),
                amount: item.total.displayString(locale: locale, showCode: false),
                detail: String(localized: "\(item.count) transactions")
            )
        }
        let content = StatementContent(
            title: String(localized: "Monthly statement"),
            subtitle: "\(monthLabel) · \(story.currency.code)",
            summary: summary,
            categoryTitle: String(localized: "By category"),
            categories: categories,
            footer: String(localized: "Generated by Ghawazi")
        )
        return MonthlyStatementPDFRenderer().render(content)
    }

    /// J3-07 — shown instead of the scroll content when the most recent `load()` failed (a store error),
    /// so a transient failure never reads as "no insights yet". Mirrors the "Try again" retry convention
    /// already used for a failed StoreKit fetch (`PaywallView.pricingRetryRow`).
    private var loadFailedState: some View {
        ContentUnavailableView {
            Label(
                String(localized: "insights.loadFailed.title", defaultValue: "Couldn't load your insights"),
                systemImage: "exclamationmark.triangle"
            )
        } description: {
            Text(String(localized: "loadFailed.message", defaultValue: "Check your connection and try again."))
        } actions: {
            Button(String(localized: "Try again")) { Task { await viewModel.load() } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// J3-03 — shared month-label formatting for the story header, stepper, and PDF: renders via
/// `DisplayDate.style` pinned to the report calendar's Asia/Muscat timezone (mirrors
/// `ReportsViewModel.bucketLabel`), so a device west of UTC+4 can't roll the label into the wrong month,
/// and the user's Hijri calendar preference (previously ignored on this screen) is honored too.
/// A free (non-member) function, so it carries no actor isolation of its own — safe to call from
/// `InsightsView.renderStatementData` inside `Task.detached`.
func insightsMonthLabel(_ date: Date, calendarPreference: CalendarPreference = FeatureFlags.persistedCalendar()) -> String {
    var style: Date.FormatStyle = .dateTime.month(.wide).year()
    style = DisplayDate.style(style, preference: calendarPreference, timeZone: ReportingService.reportCalendar.timeZone)
    return date.formatted(style)
}

// MARK: - Cards

private struct InsightCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ThemeTokens.spaceMD)
            .muscatCard()
    }
}

/// Item 62: the monthly money story headline card.
private struct MonthlyStoryCard: View {
    let story: MonthlyStory
    let topCategoryName: String

    var body: some View {
        InsightCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                // J3-03: report-calendar-pinned (Asia/Muscat) + Hijri-preference-aware label, not the
                // device's raw Gregorian formatting — a device west of UTC+4 could otherwise render a
                // July story as "June 2026".
                Text(insightsMonthLabel(story.monthStart))
                    .font(ThemeTokens.fontTitle3)
                    .foregroundStyle(ThemeTokens.textSecondary)

                ReportAmountLine(money: story.totalSpent, color: ThemeTokens.selectedDebit) {
                    Text("Spent")
                }
                let saved = story.net.amountMinor >= 0
                ReportAmountLine(money: saved ? story.net : story.net.negated,
                                 color: saved ? ThemeTokens.selectedCredit : ThemeTokens.selectedDebit,
                                 prefix: saved ? "" : "−") {
                    Text(saved ? String(localized: "Saved") : String(localized: "Overspent"))
                }

                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    line(String(localized: "You spent on \(story.activeSpendingDays) days"))
                    if story.topCategory != nil {
                        line(String(localized: "Most went to \(topCategoryName)"))
                    }
                    if let change = story.spendChangeVsPreviousMonth {
                        line(changeLine(change))
                    }
                }
            }
        }
    }

    private func line(_ text: String) -> some View {
        Text(text).font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textPrimary)
    }

    private func changeLine(_ change: Double) -> String {
        let pct = abs(change).formatted(.percent.precision(.fractionLength(0)))
        return change >= 0
            ? String(localized: "Up \(pct) vs last month")
            : String(localized: "Down \(pct) vs last month")
    }
}

/// Item 67: savings-rate indicator.
private struct SavingsRateCard: View {
    let rate: SavingsRate
    var body: some View {
        InsightCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                Text("Savings rate").font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textSecondary)
                HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceSM) {
                    Text(rate.rate.formatted(.percent.precision(.fractionLength(0))))
                        .font(ThemeTokens.fontLargeTitle)
                        .foregroundStyle(rate.isNegative ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit)
                        .monospacedDigit()
                    Spacer()
                    CurrencyAmount(rate.saved, symbolHeight: 12)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                // UI2-10: a negative rate fills the bar in the debit color (an "overspent" state)
                // rather than leaving an empty green-tinted bar that looks identical to a true 0% saver.
                // A >100% rate stays clamped full, matching the ≥100% text above.
                ProgressView(value: rate.isNegative ? 1 : max(0, min(1, rate.rate)))
                    .tint(rate.isNegative ? ThemeTokens.selectedDebit : ThemeTokens.brand)
                Text(rate.isNegative
                     ? String(localized: "You spent more than you earned this month.")
                     : String(localized: "You kept this share of your income."))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
    }
}

/// Item 66: rest-of-month forecast.
private struct ForecastCard: View {
    let forecast: MonthForecast
    var body: some View {
        InsightCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                Text("Rest-of-month forecast").font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textSecondary)
                ReportAmountLine(money: forecast.projectedTotal, color: ThemeTokens.selectedDebit) {
                    Text("Projected total")
                }
                ReportAmountLine(money: forecast.projectedRemaining) {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Text("Expected to spend")
                        Text(String(localized: "\(forecast.daysRemaining) days left"))
                    }
                }
                if let vs = forecast.vsBaseline {
                    Text(vs.amountMinor > 0
                         ? String(localized: "Heading over your usual by \(vs.displayString(showCode: true))")
                         : String(localized: "On track with your usual"))
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(vs.amountMinor > 0 ? ThemeTokens.warningText : ThemeTokens.selectedCredit)
                }
            }
        }
    }
}

/// Item 68: personal-baseline comparison.
private struct BaselineCard: View {
    let comparison: BaselineComparison
    var body: some View {
        InsightCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                Text("Vs your usual").font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textSecondary)
                ReportAmountLine(money: comparison.current) { Text("This month") }
                ReportAmountLine(money: comparison.baseline) { Text("Your average") }
                if let frac = comparison.changeFraction {
                    let pct = abs(frac).formatted(.percent.precision(.fractionLength(0)))
                    Text(comparison.isAboveBaseline
                         ? String(localized: "\(pct) above your usual")
                         : String(localized: "\(pct) below your usual"))
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(comparison.isAboveBaseline ? ThemeTokens.warningText : ThemeTokens.selectedCredit)
                }
            }
        }
    }
}

/// Item 64: category trend sparklines.
private struct TrendSparklinesCard: View {
    let trends: [CategoryTrend]
    let name: (UUID?) -> String

    var body: some View {
        InsightCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Text("Category trends").font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textSecondary)
                ForEach(trends) { trend in
                    ReportAmountLine(money: Money(amountMinor: trend.latest, currency: trend.currency)) {
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                            Text(name(trend.categoryId))
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.textPrimary)
                            Sparkline(points: trend.points)
                                .frame(width: 88, height: 24)
                        }
                    }
                    // PR-1 / A-1 (audit 2026-08-05): the row already shows the category and its LATEST
                    // amount, and `Sparkline` is correctly `.accessibilityHidden` (decorative — its value
                    // is printed beside it). What was lost is the one thing only the line conveyed: which
                    // WAY it is going. Combining the row into a single element lets the direction ride
                    // along with the figures instead of being visual-only.
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(TrendSparklineAccessibility.direction(for: trend))
                }
            }
        }
    }
}

/// A flat, brand-green sparkline drawn from integer-minor-unit points. No gradient fill.
///
/// PE-008: `peak` and the unit-square-normalized points are precomputed once at init (they depend only
/// on `points`, not on layout size). The `GeometryReader` closure then only applies an affine scale to
/// the cached `[CGPoint]`, so scroll / rotation / Dynamic-Type re-layouts no longer walk all points and
/// rebuild the geometry from scratch — they just multiply by the current `geo.size`.
struct Sparkline: View {
    let points: [Int64]
    /// Points normalized into the unit square ([0,1] x [0,1], y already flipped so 0 is the top).
    /// Empty when there is nothing meaningful to draw (fewer than two points or a flat zero peak).
    private let normalized: [CGPoint]

    init(points: [Int64]) {
        self.points = points
        self.normalized = Self.normalize(points)
    }

    /// Precompute `peak` and map every value to the unit square once. Layout-independent.
    private static func normalize(_ points: [Int64]) -> [CGPoint] {
        let peak = points.max() ?? 0
        guard points.count > 1, peak > 0 else { return [] }
        let stepX = 1.0 / CGFloat(points.count - 1)
        // UI2-11: with no variance (every value equal), `1 - value/peak` pins every point to y=0 (top
        // edge), reading as "at maximum" instead of "flat". Draw a flat series on the mid-line instead.
        let trough = points.min() ?? peak
        if peak == trough {
            return points.enumerated().map { i, _ in
                CGPoint(x: CGFloat(i) * stepX, y: 0.5)
            }
        }
        return points.enumerated().map { i, value in
            CGPoint(x: CGFloat(i) * stepX, y: 1 - CGFloat(value) / CGFloat(peak))
        }
    }

    var body: some View {
        GeometryReader { geo in
            Path { path in
                guard normalized.count > 1 else { return }
                let w = geo.size.width, h = geo.size.height
                for (i, p) in normalized.enumerated() {
                    let scaled = CGPoint(x: p.x * w, y: p.y * h)
                    if i == 0 { path.move(to: scaled) } else { path.addLine(to: scaled) }
                }
            }
            .stroke(ThemeTokens.brand, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

/// Item 65: top growing / shrinking categories.
private struct MoversCard: View {
    let growing: [CategoryMovement]
    let shrinking: [CategoryMovement]
    let name: (UUID?) -> String
    var body: some View {
        InsightCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                if !growing.isEmpty {
                    Text("Spending more on").font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textSecondary)
                    ForEach(growing) { row in moverRow(row, up: true) }
                }
                if !shrinking.isEmpty {
                    Text("Spending less on").font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textSecondary)
                    ForEach(shrinking) { row in moverRow(row, up: false) }
                }
            }
        }
    }

    private func moverRow(_ row: CategoryMovement, up: Bool) -> some View {
        ReportAmountLine(money: up ? row.delta : row.delta.negated,
                         color: up ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit,
                         prefix: up ? "+" : "−") {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(name(row.categoryId))
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                if row.isNew {
                    Text("New").foregroundStyle(ThemeTokens.brand)
                } else if let frac = row.changeFraction {
                    Text((up ? "+" : "") + frac.formatted(.percent.precision(.fractionLength(0))))
                        .monospacedDigit()
                }
            }
        }
    }
}

/// Item 63: year-in-review / wrapped.
private struct WrappedCard: View {
    let wrapped: YearWrapped
    let name: (UUID?) -> String

    var body: some View {
        InsightCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Text(String(localized: "\(String(wrapped.year)) in review"))
                    .font(ThemeTokens.fontTitle3).foregroundStyle(ThemeTokens.textPrimary)
                // PR-1 (audit 2026-08-05): this sparkline had NO adjacent value of any kind — unlike the
                // category rows above, which print their latest amount beside the line. Twelve months of
                // spending were readable as a shape and as nothing else: no scale, no endpoints, and
                // (being `.accessibilityHidden`) nothing at all for VoiceOver. The low/high caption is
                // the smallest thing that gives the shape a scale, and it doubles as the spoken value.
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Sparkline(points: wrapped.monthlySpend).frame(height: 36)
                    if let range = TrendSparklineAccessibility.rangeCaption(monthlySpend: wrapped.monthlySpend, currency: wrapped.currency) {
                        Text(range)
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textTertiary)
                            .monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "insights.wrapped.sparkline.a11y.label",
                                           defaultValue: "Monthly spending through the year",
                                           comment: "VoiceOver label for the year-in-review monthly spending sparkline"))
                .accessibilityValue(TrendSparklineAccessibility.rangeCaption(monthlySpend: wrapped.monthlySpend, currency: wrapped.currency) ?? "")
                ForEach(wrapped.highlights) { h in highlightRow(h) }
            }
        }
    }

    @ViewBuilder
    private func highlightRow(_ h: WrappedHighlight) -> some View {
        HStack {
            Text(label(for: h)).font(ThemeTokens.fontCallout).foregroundStyle(ThemeTokens.textSecondary)
            Spacer()
            if let money = h.money {
                CurrencyAmount(money, symbolHeight: 12).font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textPrimary).monospacedDigit()
            } else if let count = h.count {
                Text("\(count)").font(ThemeTokens.fontCallout).foregroundStyle(ThemeTokens.textPrimary).monospacedDigit()
            }
        }
    }

    private func label(for h: WrappedHighlight) -> String {
        switch h.kind {
        case .totalSpent:       return String(localized: "Total spent")
        case .totalIncome:      return String(localized: "Total income")
        case .savedThisYear:    return String(localized: "Net for the year")
        case .busiestMonth:
            if let m = h.monthStart { return String(localized: "Busiest month: \(m.formatted(.dateTime.month(.wide)))") }
            return String(localized: "Busiest month")
        case .topCategory:      return String(localized: "Top category: \(name(h.categoryId))")
        case .biggestPurchase:  return String(localized: "Biggest purchase")
        case .transactionCount: return String(localized: "Transactions")
        }
    }
}

// MARK: - PDF share

/// Identifiable wrapper so the rendered PDF can drive a `.sheet(item:)`.
struct StatementShareItem: Identifiable {
    let id = UUID()
    let data: Data
}

/// Wraps `UIActivityViewController` so the generated statement can be saved/shared (offline; the system
/// share sheet handles Files/Mail/etc.). A temporary file is used so the share sheet shows a proper PDF.
///
/// SH-005 / SH-008: the temp PDF is a full month of the ledger in plaintext, so it is written with
/// `.completeFileProtection` (encrypted at rest) and DELETED in the share-sheet completion handler so a
/// plaintext statement copy never lingers in the container after the sheet is dismissed or cancelled.
struct StatementShareSheet: UIViewControllerRepresentable {
    let data: Data

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Ghawazi-Statement-\(UUID().uuidString.prefix(8)).pdf")
        // `.completeFileProtection`: the on-disk statement is unreadable while the device is locked.
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: url)
        }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Preview

@MainActor private func sampleInsightsViewModel() -> InsightsViewModel {
    InsightsViewModel(fetchTransactions: { SampleData.transactions })
}

#Preview("Insights") {
    NavigationStack {
        InsightsView(
            viewModel: sampleInsightsViewModel(),
            entitlement: EntitlementCoordinator(cache: InMemoryEntitlementCacheStore(tier: .premium)),
            categories: SampleData.categories
        )
        .environmentObject(FeatureFlags())
        .environmentObject(AppEnvironment.preview())
    }
}


/// PR-1 / A-1 (audit 2026-08-05) — the pure string logic behind sparkline accessibility, extracted from
/// the two private card views so it is unit-testable without rendering SwiftUI.
///
/// `Sparkline` is `.accessibilityHidden(true)`, which is correct: on the category rows its latest value
/// is already printed beside it, so announcing the line again would be duplication. But that left the one
/// thing only the line carried — which way it is going — conveyed by nothing at all, and left
/// `WrappedCard`'s year sparkline with no adjacent value whatsoever.
enum TrendSparklineAccessibility {

    /// The shape as one spoken word. Compares the FIRST and LAST plotted months on raw minor units: the
    /// series is single-currency by construction, so an integer compare is exact and needs no `Money`
    /// ordering (which would fall back to a currency-code tiebreak across currencies).
    ///
    /// Equal endpoints read as "Steady" even when the middle moved — the phrase describes the endpoints,
    /// and claiming a direction the endpoints do not support would be worse than saying nothing.
    static func direction(for trend: CategoryTrend) -> String {
        guard let first = trend.points.first, let last = trend.points.last, first != last else {
            return String(localized: "insights.trend.a11y.flat", defaultValue: "Steady",
                          comment: "VoiceOver value for a category trend that ended where it started")
        }
        return last > first
            ? String(localized: "insights.trend.a11y.up", defaultValue: "Trending up",
                     comment: "VoiceOver value for a rising category trend")
            : String(localized: "insights.trend.a11y.down", defaultValue: "Trending down",
                     comment: "VoiceOver value for a falling category trend")
    }

    /// "Low OMR 0.000 · High OMR 480.000" — the smallest caption that gives twelve months of shape a
    /// readable scale, doubling as the spoken value. Formatted through `Money.displayString` so the
    /// currency and OMR's three baisa digits survive rather than being hand-rendered.
    ///
    /// A month with no spend is a REAL zero and is included in the low: the line is drawn against that
    /// range, so excluding it would caption a different chart than the one on screen. Returns `nil` when
    /// nothing was spent all year, so the caption disappears rather than reading "Low 0 · High 0".
    static func rangeCaption(monthlySpend: [Int64], currency: Currency) -> String? {
        guard let low = monthlySpend.min(), let high = monthlySpend.max(),
              monthlySpend.contains(where: { $0 > 0 }) else { return nil }
        let lowMoney = Money(amountMinor: low, currency: currency).displayString()
        let highMoney = Money(amountMinor: high, currency: currency).displayString()
        return String(localized: "insights.wrapped.sparkline.range",
                      defaultValue: "Low \(lowMoney) · High \(highMoney)",
                      comment: "Caption under the year-in-review sparkline giving its lowest and highest month")
    }
}
