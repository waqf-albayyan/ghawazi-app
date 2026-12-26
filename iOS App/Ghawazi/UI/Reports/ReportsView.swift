// Interactive time-based spending reports: weekly/monthly/quarterly/yearly totals, averages, a simple
// trend, and a user-picked custom date range (B3).
import SwiftUI

/// B3 — the Reports screen's period selector: weekly/monthly (backed by `ReportPeriod`, the granularity
/// `TimeReport` and the premium `AdvancedChartsView` trend chart already understand) plus two coarser
/// scopes, quarterly/yearly (backed by `ReportingService.CoarseReportPeriod`). Kept as its own type
/// rather than widening `ReportPeriod` itself — `AdvancedChartsView.periodLabel` switches exhaustively
/// over `ReportPeriod`'s exact two cases, so adding cases there would force an unrelated file to grow
/// matching branches. A user-picked custom range lives alongside this (`ReportsViewModel.customRange`),
/// since it carries associated dates.
enum ReportScope: String, CaseIterable, Hashable, Sendable, Identifiable {
    case weekly
    case monthly
    case quarterly
    case yearly

    var id: String { rawValue }

    var pickerTitle: String {
        switch self {
        case .weekly:    return String(localized: "Weekly")
        case .monthly:   return String(localized: "Monthly")
        case .quarterly: return String(localized: "Quarterly")
        case .yearly:    return String(localized: "Yearly")
        }
    }

    var averageLabel: String {
        switch self {
        case .weekly:    return String(localized: "Average / week")
        case .monthly:   return String(localized: "Average / month")
        case .quarterly: return String(localized: "Average / quarter")
        case .yearly:    return String(localized: "Average / year")
        }
    }
}

/// B3 — the figures the summary + trend cards render, unified across every scope so the view body has
/// one code path regardless of which underlying result (`TimeReport` for weekly/monthly/custom, or
/// `ReportingService.CoarseTimeReport` for quarterly/yearly) produced them.
struct ReportFigures: Hashable {
    let currency: Currency
    let total: Money
    let average: Money
    let averageLabel: String
    let buckets: [ReportBucket]

    var isEmpty: Bool { buckets.isEmpty }
    /// The largest bucket total in minor units, for scaling a trend bar. Zero when empty.
    var peakMinor: Int64 { buckets.map(\.total.amountMinor).max() ?? 0 }

    init(timeReport: TimeReport, averageLabel: String) {
        self.currency = timeReport.currency
        self.total = timeReport.total
        self.average = timeReport.average
        self.averageLabel = averageLabel
        self.buckets = timeReport.buckets
    }

    init(coarseReport: CoarseTimeReport, averageLabel: String) {
        self.currency = coarseReport.currency
        self.total = coarseReport.total
        self.average = coarseReport.average
        self.averageLabel = averageLabel
        self.buckets = coarseReport.buckets
    }
}

/// Loads transactions and derives report figures for the selected scope + currency. The data source
/// is injected as a closure so the screen previews and tests without a SwiftData store; the app uses
/// the `repository:` convenience init. Recomputation is pure and in-memory, so switching scope or
/// currency is instant and never refetches.
@MainActor
final class ReportsViewModel: ObservableObject {

    @Published private(set) var scope: ReportScope
    /// B3 — a user-picked custom date range, set via `selectCustomRange`. When non-nil it OVERRIDES
    /// `scope` for the summary/trend/breakdown (bucketed monthly, matching the "Monthly" scope's grain).
    /// Picking a scope from the picker (`select(scope:)`) clears it.
    @Published private(set) var customRange: ClosedRange<Date>?
    @Published private(set) var hasLoaded = false
    @Published private(set) var loadFailed = false
    @Published private(set) var updating = false
    @Published private(set) var result = ReportsDerived()
    private var requestedCurrency: Currency?
    private var generation = 0
    private var identity: (any BalanceCheckpointIdentitySource)?
    private var revision: (storeUUID: UUID, epoch: Int64)?
    private var preparation: Task<Source, Error>?
    private var computation: Task<Void, Never>?
    private let reads = LedgerReadState<Source>()
    var lastSuccess: Date? { reads.lastSuccess }
    var hasCurrentRead: Bool { reads.current != nil }
    var hasSpendingHistory: Bool { result.hasSpendingHistory }

    var currency: Currency? { result.currency }
    var availableCurrencies: [Currency] { result.availableCurrencies }
    var report: TimeReport? { result.report }
    var figures: ReportFigures? { result.figures }
    var categoryBreakdown: [CategorySpend] { result.categoryBreakdown }
    var accountBreakdown: [AccountSpend] { result.accountBreakdown }
    var trendRows: [TrendRowData] { result.trendRows }
    var spendNudges: [MerchantInsights.SpendNudge] { result.spendNudges }
    var unattributedSpend: MerchantInsights.UnattributedSpendSummary? { result.unattributedSpend }
    var hijriMonthGroups: [HijriMonthGroup] { result.hijriMonthGroups }
    var currentSpend: [Transaction] { result.currentSpend }
    var currentFlow: [Transaction] { result.currentFlow }
    var weekendSplit: ReportingService.WeekendSplit? { result.weekendSplit }
    var payCycleReport: TimeReport? { result.payCycleReport }
    var dailyCashFlow: [DailyCashFlow] { result.dailyCashFlow }
    var monthlyCashFlowCalendar: [DailyCashFlow] { result.monthlyCashFlowCalendar }
    var cashFlowProjection: MonthEndProjection? { result.cashFlowProjection }
    var recurringSplit: RecurringSplit? { result.recurringSplit }
    var accountCategoryBreakdown: [UUID?: [CategorySpend]] { result.accountCategoryBreakdown }

    /// The user's configured weekend days / payday, fed in by the view (they live in `FeatureFlags`,
    /// which this view model doesn't depend on) via `updateAdvancedSettings`. Defaults match
    /// `FeatureFlags`' own Gulf-convention defaults so the first `recompute()` — before the view has had a
    /// chance to call `updateAdvancedSettings` — is still sensible.
    private var weekendDays: Set<Int> = [6, 7]
    private var payday: Int?

    /// Injected so the nudge precompute is deterministic in tests (mirrors how `spendNudges(now:)`
    /// takes `now`). Defaults to wall-clock; recompute reads it once per pass.
    private let now: () -> Date
    private let cashFlowService = CashFlowService()

    private let fetchTransactions: () async throws -> [Transaction]
    private let service: ReportingService
    /// The single calendar all bucketing agrees on (ACC-22) — pinned to Asia/Muscat by default so a
    /// travelling device never shifts a boundary transaction into the wrong week/month.
    private var calendar: Calendar
    private var transferCategoryIds: Set<UUID>
    private var accountCurrencies: [UUID: Currency]
    private let readContext: @Sendable () throws -> Context

    struct Context: Sendable {
        var home: Currency = .omr
        var rates = FXRateBook()
        var snapshots: [BalanceSnapshot] = []
    }

    /// Work shared by every selection of one ledger revision. Full transactions
    /// stay available for reconciliation, which includes internal movements.
    private struct Source: Sendable {
        let id = UUID()
        let ledger: [Transaction]
        let merchantInsights = MerchantInsights()
        var flow: [Transaction] = []
        var currencies: [Currency] = []
        var unresolved = false
        let context: Context

        nonisolated init(ledger: [Transaction], context: Context, accountCurrencies: [UUID: Currency],
                         transfers: Set<UUID>) throws {
            self.ledger = ledger
            self.context = context
            var counts: [Currency: Int] = [:]
            for (index, tx) in ledger.enumerated() {
                if index.isMultiple(of: 512) { try Task.checkCancellation() }
                let kind = ReportingService.movement(tx, transferCategoryIds: transfers, accountCurrencies: accountCurrencies)
                if kind == .unresolved { unresolved = true }
                guard kind.contributesToFlow else { continue }
                flow.append(tx)
                counts[tx.amount.currency, default: 0] += 1
            }
            // Never compare unrelated minor units. Prefer the requested home
            // currency, then the most frequently used native currency.
            currencies = counts.keys.sorted { a, b in
                if a == b { return false }
                if a == context.home || b == context.home { return a == context.home }
                if counts[a] != counts[b] { return (counts[a] ?? 0) > (counts[b] ?? 0) }
                return (a.code, a.minorUnitScale) < (b.code, b.minorUnitScale)
            }
        }
    }

    /// B5 — account ids the caller actually knows about (resolve to a displayable account); any other
    /// `accountId` on a transaction collapses into the "unassigned" bucket.
    private var knownAccountIds: Set<UUID>

    init(
        scope: ReportScope = .monthly,
        fetchTransactions: @escaping () async throws -> [Transaction],
        service: ReportingService = ReportingService(),
        calendar: Calendar = ReportingService.reportCalendar,
        now: @escaping () -> Date = { Date() },
        categories: [Category] = [],
        accounts: [Account] = [],
        readContext: @escaping @Sendable () throws -> Context = { Context() }
    ) {
        self.readContext = readContext
        self.accountCurrencies = Dictionary(accounts.map { ($0.id, $0.currency) }, uniquingKeysWith: { first, _ in first })
        self.scope = scope
        self.fetchTransactions = fetchTransactions
        self.service = service
        self.calendar = calendar
        self.now = now
        self.transferCategoryIds = Set(categories.filter { $0.direction == .transfer }.map(\.id))
        self.knownAccountIds = Set(accounts.map(\.id))
    }

    /// App wiring: read stored transactions from the repository, newest-first and store-sorted
    /// (PERF-11 / PERF-32) via `fetch(query:)` rather than the unsorted `fetchAll()`.
    ///
    /// J3-07: the fetch is no longer swallowed with `try? … ?? []` — a store failure now propagates so
    /// `load()` can distinguish "the store errored" (`loadFailed`) from "there's genuinely nothing yet".
    convenience init(repository: any TransactionRepository, scope: ReportScope = .monthly,
                     categories: [Category] = [], accounts: [Account] = [],
                     readContext: @escaping @Sendable () throws -> Context = { Context() }) {
        self.init(
            scope: scope,
            fetchTransactions: { try await repository.fetch(query: TransactionQuery()) },
            categories: categories,
            accounts: accounts,
            readContext: readContext
        )
    }

    /// B5 — the bucket id a raw transaction account resolves to: itself when known, `nil` (unassigned)
    /// otherwise. The single source of truth for the account-dimension collapsing rule.
    ///
    /// P-2: `nonisolated static` so the off-actor derivation can use the same rule as the instance
    /// callers below — one implementation, no chance of the two dimensions drifting apart.
    nonisolated static func accountBucket(for accountId: UUID, knownAccountIds: Set<UUID>) -> UUID? {
        knownAccountIds.contains(accountId) ? accountId : nil
    }

    func configure(accounts: [Account], categories: [Category], calendar: Calendar) {
        self.calendar = calendar
        self.accountCurrencies = Dictionary(accounts.map { ($0.id, $0.currency) }, uniquingKeysWith: { first, _ in first })
        self.knownAccountIds = Set(accountCurrencies.keys)
        self.transferCategoryIds = Set(categories.filter { $0.direction == .transfer }.map(\.id))
    }

    func load(scope readScope: LedgerReadScope = LedgerReadScope(generation: 0)) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let request = generation
        computation?.cancel()
        preparation?.cancel()
        identity = readScope.identity
        updating = true
        loadFailed = false
        result = ReportsDerived()
        let currencies = accountCurrencies, transfers = transferCategoryIds, context = readContext
        let source = await reads.reload(scope: readScope, isEmpty: { $0.ledger.isEmpty }) {
            let version = await readScope.identity?.checkpointIdentity()
            guard generation == request else { throw CancellationError() }
            revision = version
            let rows = try await fetchTransactions()
            try Task.checkCancellation()
            guard generation == request, readScope.allowsRead() else { throw CancellationError() }
            let task = Task.detached(priority: .userInitiated) {
                try Source(ledger: rows, context: context(), accountCurrencies: currencies, transfers: transfers)
            }
            preparation = task
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        }
        guard request == generation else { return }
        preparation = nil
        guard let source else {
            loadFailed = true
            updating = false
            hasLoaded = true
            return
        }
        if let requestedCurrency, !source.currencies.contains(requestedCurrency) { self.requestedCurrency = nil }
        recompute(immediate: true)
        await waitForReport()
    }

    func invalidate() {
        generation &+= 1
        computation?.cancel()
        preparation?.cancel()
        preparation = nil
        reads.invalidate()
        identity = nil
        revision = nil
        requestedCurrency = nil
        result = ReportsDerived()
        hasLoaded = false
        updating = false
    }

    /// All selectors change only small inputs. One cancellable worker handles a
    /// burst and publishes one immutable snapshot after rechecking the read scope.
    private func recompute(immediate: Bool = false) {
        guard let source = reads.current else { return }
        generation &+= 1
        let request = generation
        computation?.cancel()
        updating = true
        let inputs = ReportsInputs(
            loaded: source.flow, currency: requestedCurrency ?? source.currencies.first,
            scope: scope, customRange: customRange, calendar: calendar,
            transferCategoryIds: transferCategoryIds, knownAccountIds: knownAccountIds,
            weekendDays: weekendDays, payday: payday, now: now(), calendarPreference: FeatureFlags.persistedCalendar(),
            service: service, merchantInsights: source.merchantInsights, cashFlowService: cashFlowService,
            context: source.context
        )
        // Only the last published evidence is reusable. A new source always has a
        // new identity, even for stores without a checkpoint or same-count edits.
        let basis = SelectionBasis(sourceID: source.id, inputs: inputs)
        let previous = result.basis == basis ? result : nil
        computation = Task { [weak self] in
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                Self.derive(inputs, reusing: previous)
            }
            var snapshot = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled, self.generation == request else { return }
            let version = await self.identity?.checkpointIdentity()
            guard !Task.isCancelled, self.generation == request else { return }
            guard self.reads.current != nil,
                  version?.storeUUID == self.revision?.storeUUID, version?.epoch == self.revision?.epoch else {
                self.invalidate()
                self.hasLoaded = true
                self.loadFailed = true
                return
            }
            snapshot.basis = basis
            snapshot.asOf = inputs.now
            snapshot.availableCurrencies = source.currencies
            snapshot.unresolved = source.unresolved
            self.result = snapshot
            self.hasLoaded = true
            self.updating = false
        }
    }

    func waitForReport() async { await computation?.value }

    /// J3-06 — feed the user's weekend-day/payday configuration in from the view (they live in
    /// `FeatureFlags`, which this view model intentionally doesn't depend on) and recompute the
    /// advanced-section aggregations that use them. A no-op when neither has changed, so calling this
    /// every time the view's `body` reads `featureFlags` doesn't force redundant work.
    func updateAdvancedSettings(weekendDays: Set<Int>, payday: Int?) {
        guard weekendDays != self.weekendDays || payday != self.payday else { return }
        self.weekendDays = weekendDays
        self.payday = payday
        recompute()
    }

    /// A scope switch only changes time bucketing; the category breakdown is rescoped to the new
    /// trend span but the currency-filtered subset is unchanged (PERF-33). Exits custom-range mode.
    func select(scope: ReportScope) {
        let wasCustom = customRange != nil
        customRange = nil
        guard scope != self.scope || wasCustom else { return }
        self.scope = scope
        recompute()
    }

    /// B3 — pick a custom date range, overriding `scope` for the summary/trend/breakdown until the
    /// user picks a scope again or calls `clearCustomRange()`. Bucketed monthly (the "Monthly" grain),
    /// same as `BusinessVATView`'s date-range pattern: both endpoints anchor on the report calendar so
    /// an inclusive range covers the full final day regardless of the picker's time-of-day instant.
    func selectCustomRange(from: Date, to: Date) {
        let lo = calendar.startOfDay(for: min(from, to))
        guard let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: max(from, to))) else { return }
        // Date rounds a one-nanosecond subtraction back up to midnight.
        let hi = Date(timeIntervalSinceReferenceDate: end.timeIntervalSinceReferenceDate.nextDown)
        guard hi >= lo else { return }
        customRange = lo...hi
        recompute()
    }

    /// B3 — leave custom-range mode and return to the last-picked `scope`.
    func clearCustomRange() {
        guard customRange != nil else { return }
        customRange = nil
        recompute()
    }

    func select(currency: Currency) {
        guard reads.current?.currencies.contains(currency) == true, requestedCurrency != currency else { return }
        requestedCurrency = currency
        recompute()
    }

    // MARK: Immutable report snapshot

    struct CurrencySummary: Sendable {
        let native: [Money]
        let home: HomeCurrencyTotal
        let rates: [FXRateBook.ResolvedRate]
    }

    /// All selection inputs except the trend grain and display labels. The
    /// source owns the immutable ledger, FX book and merchant alias resolver.
    fileprivate struct SelectionBasis: Equatable, Sendable {
        let sourceID: UUID
        let currency: Currency?
        let range: ClosedRange<Date>?
        let calendar: Calendar
        let transfers: Set<UUID>
        let accounts: Set<UUID>
        let weekendDays: Set<Int>
        let payday: Int?

        init(sourceID: UUID, inputs: ReportsInputs) {
            self.sourceID = sourceID
            currency = inputs.currency
            range = inputs.customRange
            calendar = inputs.calendar
            transfers = inputs.transferCategoryIds
            accounts = inputs.knownAccountIds
            weekendDays = inputs.weekendDays
            payday = inputs.payday
        }
    }

    struct ReportsDerived: Sendable {
        init() {}

        fileprivate var basis: SelectionBasis?
        fileprivate var asOf: Date?
        fileprivate(set) var id = UUID()
        var currency: Currency?
        var availableCurrencies: [Currency] = []
        var unresolved = false
        var spendSummary: CurrencySummary?
        var inflowSummary: CurrencySummary?
        var accountCategoryTransactions: [UUID?: [UUID?: [Transaction]]] = [:]
        var dailyWindowLimited = false
        var nativeInflow: Money?
        var committed: CommittedSplit?
        var committedTrend: [CommittedTrendPoint] = []
        var report: TimeReport?
        var figures: ReportFigures?
        var categoryBreakdown: [CategorySpend] = []
        var accountBreakdown: [AccountSpend] = []
        var trendRows: [TrendRowData] = []
        var spendNudges: [MerchantInsights.SpendNudge] = []
        var unattributedSpend: MerchantInsights.UnattributedSpendSummary?
        var unattributedTransactionsCache: [Transaction] = []
        var categoryTransactionCache: [UUID?: [Transaction]] = [:]
        var accountCategoryBreakdown: [UUID?: [CategorySpend]] = [:]
        var hasSpendingHistory = false
        var hijriMonthGroups: [HijriMonthGroup] = []
        var currentSpend: [Transaction] = []
        var currentFlow: [Transaction] = []
        // The advanced-section aggregations (formerly `recomputeAdvanced()`), folded in because they are
        // pure over the same inputs and depend on `report`, so computing them here keeps the whole
        // derivation one off-actor pass instead of two.
        var weekendSplit: ReportingService.WeekendSplit?
        var payCycleReport: TimeReport?
        var dailyCashFlow: [DailyCashFlow] = []
        var monthlyCashFlowCalendar: [DailyCashFlow] = []
        var cashFlowProjection: MonthEndProjection?
        var recurringSplit: RecurringSplit?
    }

    /// The inputs `derive` needs. A struct rather than 13 parameters so adding one later is a one-line
    /// change at each of the (few) call sites, and so the whole set is visibly `Sendable`.
    struct ReportsInputs: Sendable {
        var loaded: [Transaction]
        var currency: Currency?
        var scope: ReportScope
        var customRange: ClosedRange<Date>?
        var calendar: Calendar
        var transferCategoryIds: Set<UUID>
        var knownAccountIds: Set<UUID>
        var weekendDays: Set<Int>
        var payday: Int?
        var now: Date
        var calendarPreference: CalendarPreference
        var service: ReportingService
        var merchantInsights: MerchantInsights
        var cashFlowService: CashFlowService
        var context = Context()
    }

    /// The whole derivation, pure. `nonisolated static` so it provably cannot touch actor state.
    nonisolated static func derive(_ i: ReportsInputs) -> ReportsDerived {
        derive(i, reusing: nil)
    }

    private nonisolated static func derive(_ i: ReportsInputs, reusing previous: ReportsDerived?) -> ReportsDerived {
        var out = ReportsDerived()
        guard let currency = i.currency else {
            // No selectable currency: every derived value is its empty form (the struct's defaults),
            // including the advanced aggregations the old `recomputeAdvanced()` guard cleared.
            return out
        }
        func summary(_ native: [Money]) -> CurrencySummary? {
            guard !native.isEmpty else { return nil }
            let home = BalanceService().homeCurrencyTotal(of: BalanceResult(totals: native),
                book: i.context.rates, homeCurrency: i.context.home, asOf: i.now)
            let rates = native.compactMap { amount -> FXRateBook.ResolvedRate? in
                guard amount.currency != i.context.home else { return nil }
                return i.context.rates.resolve(base: amount.currency.code, quote: i.context.home.code, asOf: i.now)
            }
            return CurrencySummary(native: native, home: home, rates: rates)
        }

        // Keep the arrays and drill-down dictionaries shared by value. Crossing
        // a local day rebuilds the daily projection and all calendar-based cards.
        if var shared = previous, let asOf = shared.asOf,
           i.calendar.isDate(asOf, inSameDayAs: i.now) {
            shared.id = UUID()
            shared.spendSummary = summary(shared.spendSummary?.native ?? [])
            shared.inflowSummary = summary(shared.inflowSummary?.native ?? [])
            if i.customRange == nil, asOf != i.now {
                let earlier = min(asOf, i.now), later = max(asOf, i.now)
                if shared.currentFlow.contains(where: { $0.date > earlier && $0.date <= later }) {
                    shared.cashFlowProjection = i.cashFlowService.monthEndProjection(
                        currency: currency, transactions: shared.currentFlow, now: i.now, calendar: i.calendar)
                }
                guard !Task.isCancelled else { return out }
                if nudgeWindowsChanged(shared.currentSpend, from: asOf, to: i.now, calendar: i.calendar) {
                    shared.spendNudges = i.merchantInsights.spendNudges(
                        currency: currency, in: shared.currentSpend, now: i.now,
                        windowDays: nudgeDays, calendar: i.calendar)
                }
            }
            guard !Task.isCancelled else { return out }
            updateTrend(&shared, inputs: i, currency: currency)
            return shared
        }

        out.currency = currency
        var debits: [Currency: Int64] = [:]
        var credits: [Currency: Int64] = [:]
        var spend: [Transaction] = []
        for (index, tx) in i.loaded.enumerated() {
            if index.isMultiple(of: 512), Task.isCancelled { return out }
            let kind = ReportingService.movement(tx, transferCategoryIds: i.transferCategoryIds)
            guard kind.contributesToFlow else { continue }
            let unit = tx.amount.currency
            if unit == currency { out.hasSpendingHistory = true }
            if let range = i.customRange, !range.contains(tx.date) { continue }
            if kind == .spend {
                debits[unit] = ReportingService.saturatingAdd(debits[unit] ?? 0, tx.amount.amountMinor)
                if unit == currency { spend.append(tx) }
            } else if tx.direction == .credit {
                credits[unit] = ReportingService.saturatingAdd(credits[unit] ?? 0, tx.amount.amountMinor)
            }
            if unit == currency { out.currentFlow.append(tx) }
        }

        func native(_ totals: [Currency: Int64]) -> [Money] {
            totals.map { Money(amountMinor: $0.value, currency: $0.key) }
                .sorted { $0.currency.code < $1.currency.code }
        }
        out.spendSummary = summary(native(debits))
        out.inflowSummary = summary(native(credits))
        out.nativeInflow = credits[currency].map { Money(amountMinor: $0, currency: currency) }
        guard !Task.isCancelled else { return out }
        spend.sort {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString > $1.id.uuidString
        }
        out.currentSpend = spend
        out.categoryTransactionCache = Dictionary(grouping: spend, by: \.categoryId)
        let accountTransactionCache = Dictionary(grouping: spend) {
            Self.accountBucket(for: $0.accountId, knownAccountIds: i.knownAccountIds)
        }
        out.accountCategoryTransactions = accountTransactionCache.mapValues { Dictionary(grouping: $0, by: \.categoryId) }
        out.accountCategoryBreakdown = accountTransactionCache.mapValues {
            i.service.categoryBreakdown(currency: currency, transactions: $0)
        }
        guard !Task.isCancelled else { return out }
        out.categoryBreakdown = i.service.categoryBreakdown(currency: currency, transactions: spend)
        out.accountBreakdown = i.service.accountBreakdown(currency: currency, transactions: spend, knownAccountIds: i.knownAccountIds)
        updateTrend(&out, inputs: i, currency: currency)
        guard !Task.isCancelled else { return out }

        out.spendNudges = i.merchantInsights.spendNudges(currency: currency, in: spend, now: i.customRange?.upperBound ?? i.now,
                                                          windowDays: nudgeDays, calendar: i.calendar)
        guard !Task.isCancelled else { return out }
        // Attribution depends only on the raw name and this source's resolver.
        // Bound the scratch map even for imports with a unique name per row.
        var missingByName: [String: Bool] = [:]
        var unattributed: [Transaction] = []
        for (index, tx) in spend.enumerated() {
            if index.isMultiple(of: 512), Task.isCancelled { return out }
            guard let name = tx.merchantName else { unattributed.append(tx); continue }
            let missing: Bool
            if let cached = missingByName[name] {
                missing = cached
            } else {
                missing = i.merchantInsights.merchantKey(for: tx) == nil
                if missingByName.count < 1024 { missingByName[name] = missing }
            }
            if missing { unattributed.append(tx) }
        }
        out.unattributedTransactionsCache = unattributed
        let unattributedMinor = ReportingService.saturatingSum(unattributed.lazy.map(\.amount.amountMinor))
        out.unattributedSpend = MerchantInsights.UnattributedSpendSummary(
            currency: currency, totalSpent: Money(amountMinor: unattributedMinor, currency: currency),
            debitCount: unattributed.count
        )

        guard !Task.isCancelled else { return out }
        out.hijriMonthGroups = i.service.hijriMonthBreakdown(currency: currency, transactions: spend, gregorianCalendar: i.calendar)

        out.weekendSplit = i.service.weekendWeekdaySplit(
            currency: currency, transactions: out.currentSpend, weekendDays: i.weekendDays, calendar: i.calendar,
            transferCategoryIds: i.transferCategoryIds
        )
        out.payCycleReport = i.payday.map {
            i.service.payCycleReport(
                payday: $0, currency: currency, transactions: out.currentSpend, calendar: i.calendar,
                transferCategoryIds: i.transferCategoryIds
            )
        }
        guard !Task.isCancelled else { return out }
        let series = i.cashFlowService.dailyNetSeries(currency: currency, transactions: out.currentFlow, calendar: i.calendar)
        let days = i.cashFlowService.dailyCashFlow(from: series, calendar: i.calendar)
        out.dailyWindowLimited = days.count > 366
        out.dailyCashFlow = Array(days.suffix(366))
        let reference = i.customRange?.upperBound ?? i.now
        out.monthlyCashFlowCalendar = i.cashFlowService.monthlyCalendar(from: series, monthContaining: reference, calendar: i.calendar)
        if i.customRange == nil {
            out.cashFlowProjection = i.cashFlowService.monthEndProjection(currency: currency, transactions: out.currentFlow,
                                                                         now: i.now, calendar: i.calendar)
        }
        out.recurringSplit = i.cashFlowService.recurringSplit(currency: currency, transactions: spend, calendar: i.calendar)
        if let split = out.recurringSplit {
            out.committed = CommittedSplit(currency: currency, committedMinor: split.recurringTotal.amountMinor,
                                           discretionaryMinor: split.oneOffTotal.amountMinor)
        }
        guard !Task.isCancelled else { return out }
        out.committedTrend = i.cashFlowService.committedTrend(currency: currency, transactions: spend,
                                                              now: reference, calendar: i.calendar)

        return out
    }

    private nonisolated static let nudgeDays = 30

    /// MerchantInsights uses rolling (start, end] windows and drops incomplete
    /// baselines. Check the same calendar-day indices, including the earliest
    /// purchase test, before sharing nudges. A clock change can cross any of
    /// those boundaries even within one day. Spend is sorted newest first.
    private nonisolated static func nudgeWindowsChanged(_ spend: [Transaction], from old: Date,
                                                        to now: Date, calendar: Calendar) -> Bool {
        func crossesPurchase(_ a: Date, _ b: Date) -> Bool {
            var lo = 0, hi = spend.count
            let upper = max(a, b)
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if spend[mid].date > upper { lo = mid + 1 } else { hi = mid }
            }
            return lo < spend.count && spend[lo].date > min(a, b)
        }
        guard !crossesPurchase(old, now),
              let before = calendar.date(byAdding: .day, value: -nudgeDays, to: old),
              let after = calendar.date(byAdding: .day, value: -nudgeDays, to: now),
              !crossesPurchase(before, after) else { return true }
        var lastDate: Date?
        var lastWindow: Int?
        for index in spend.indices {
            if index.isMultiple(of: 512), Task.isCancelled { return false }
            let date = spend[index].date
            guard date <= before, date != lastDate else { continue }
            lastDate = date
            guard let a = calendar.dateComponents([.day], from: date, to: before).day, a >= 0,
                  let b = calendar.dateComponents([.day], from: date, to: after).day, b >= 0,
                  a / nudgeDays == b / nudgeDays else { return true }
            let window = a / nudgeDays
            guard window != lastWindow else { continue }
            lastWindow = window
            let (offset, overflow) = nudgeDays.multipliedReportingOverflow(by: window + 1)
            guard !overflow,
                  let start = calendar.date(byAdding: .day, value: -offset, to: before),
                  let end = calendar.date(byAdding: .day, value: -offset, to: after),
                  !crossesPurchase(start, end) else { return true }
        }
        return false
    }

    private nonisolated static func updateTrend(_ out: inout ReportsDerived, inputs i: ReportsInputs, currency: Currency) {
        let scope: ReportScope = i.customRange == nil ? i.scope : .monthly
        switch scope {
        case .weekly, .monthly:
            let period: ReportPeriod = scope == .weekly ? .weekly : .monthly
            let time = i.service.report(period: period, currency: currency, transactions: out.currentSpend, calendar: i.calendar)
            out.report = time
            out.figures = ReportFigures(timeReport: time, averageLabel: scope.averageLabel)
        case .quarterly, .yearly:
            out.report = nil
            let period: CoarseReportPeriod = scope == .quarterly ? .quarterly : .yearly
            let coarse = i.service.report(period: period, currency: currency, transactions: out.currentSpend, calendar: i.calendar)
            out.figures = ReportFigures(coarseReport: coarse, averageLabel: scope.averageLabel)
        }
        guard !Task.isCancelled else { return }

        // PERF-06: resolve bucket labels once, newest-first (matching the trend card's order).
        let activeCustomRange = i.customRange
        let activeScope = i.scope
        let peak = out.figures?.peakMinor ?? 0
        out.trendRows = (out.figures?.buckets ?? []).suffix(120).reversed().map { bucket in
            let label: String
            if activeCustomRange != nil {
                label = ReportsViewModel.bucketLabel(bucket.start, period: .monthly, calendar: i.calendar, calendarPreference: i.calendarPreference)
            } else {
                switch activeScope {
                case .weekly, .monthly:
                    let period: ReportPeriod = activeScope == .weekly ? .weekly : .monthly
                    label = ReportsViewModel.bucketLabel(bucket.start, period: period, calendar: i.calendar, calendarPreference: i.calendarPreference)
                case .quarterly, .yearly:
                    let coarsePeriod: CoarseReportPeriod = activeScope == .quarterly ? .quarterly : .yearly
                    label = ReportsViewModel.coarseBucketLabel(bucket.start, period: coarsePeriod, calendar: i.calendar, calendarPreference: i.calendarPreference)
                }
            }
            return TrendRowData(
                id: bucket.start,
                label: label,
                amount: bucket.total,
                fraction: peak > 0 ? Double(bucket.total.amountMinor) / Double(peak) : 0
            )
        }
    }

    /// "Jun 2026" for months; "Week of 8 Jun" for weeks. Static + pinned calendar so it is computed
    /// off the view body (PERF-06) and matches the report calendar's zone (ACC-22).
    nonisolated static func bucketLabel(_ start: Date, period: ReportPeriod, calendar: Calendar,
                            calendarPreference: CalendarPreference = FeatureFlags.persistedCalendar()) -> String {
        var style: Date.FormatStyle
        switch period {
        case .monthly: style = .dateTime.month(.abbreviated).year()
        case .weekly:  style = .dateTime.day().month(.abbreviated)
        }
        // S14-4: keep the bucket's Asia/Muscat zone (labels stay aligned with Gregorian bucketing) but
        // render the date in the user's chosen display calendar.
        style = DisplayDate.style(style, preference: calendarPreference, timeZone: calendar.timeZone)
        let formatted = start.formatted(style)   // FormatStyle is locale-aware (Arabic month names / digits)
        // UX#15: localize the "Week of …" prefix (the date itself already follows the locale).
        return period == .weekly ? String(localized: "Week of \(formatted)") : formatted
    }

    /// B3 — "Q1 2026" / "2026" bucket labels for the quarterly/yearly scopes. Bucket boundaries are
    /// always Gregorian (ACC-22); only the rendered year switches calendar system. A Hijri "quarter"
    /// isn't a stable concept, so the quarter word is localized on its own (English/MSA) rather than
    /// remapped onto the display calendar, and only the year alongside it follows the display preference.
    nonisolated static func coarseBucketLabel(_ start: Date, period: CoarseReportPeriod, calendar: Calendar,
                                  calendarPreference: CalendarPreference = FeatureFlags.persistedCalendar()) -> String {
        var yearStyle: Date.FormatStyle = .dateTime.year()
        yearStyle = DisplayDate.style(yearStyle, preference: calendarPreference, timeZone: calendar.timeZone)
        let yearLabel = start.formatted(yearStyle)
        switch period {
        case .yearly:
            return yearLabel
        case .quarterly:
            let month = calendar.component(.month, from: start)
            let quarterWord: String
            switch (month - 1) / 3 {
            case 0:  quarterWord = String(localized: "First quarter")
            case 1:  quarterWord = String(localized: "Second quarter")
            case 2:  quarterWord = String(localized: "Third quarter")
            default: quarterWord = String(localized: "Fourth quarter")
            }
            return "\(quarterWord) \(yearLabel)"
        }
    }

    func transactions(forCategory categoryId: UUID?, currency: Currency) -> [Transaction] {
        guard currency == self.currency else { return [] }
        return result.categoryTransactionCache[categoryId] ?? []
    }

    func transactions(forCategory categoryId: UUID?, currency: Currency, accountId: UUID?) -> [Transaction] {
        guard currency == self.currency else { return [] }
        return result.accountCategoryTransactions[accountId]?[categoryId] ?? []
    }

    func unattributedTransactions(currency: Currency) -> [Transaction] {
        guard currency == self.currency else { return [] }
        return result.unattributedTransactionsCache
    }

    func categoryBreakdown(forAccount accountId: UUID?, currency: Currency) -> [CategorySpend] {
        guard currency == self.currency else { return [] }
        return accountCategoryBreakdown[accountId] ?? []
    }

    /// B5 — true when there's more than one account bucket with spend in the current period. A
    /// single-account user's whole ledger is already one bucket, so a breakdown of "their one account"
    /// tells them nothing; the Reports screen hides the "By account" card in that case.
    var showAccountBreakdown: Bool { accountBreakdown.count > 1 }

    var loadedTransactions: [Transaction] { reads.current?.ledger ?? [] }
    var balanceSnapshots: [BalanceSnapshot] { reads.current?.context.snapshots ?? [] }
}

/// A precomputed trend row: label + amount + bar fraction, resolved once in `recompute()` (PERF-06)
/// so the view body never formats a date per pass.
struct TrendRowData: Identifiable, Hashable, Sendable {
    let id: Date
    let label: String
    let amount: Money
    let fraction: Double
}

extension ReportsViewModel.CurrencySummary {
    // Even a numerically equal FX result can cover a different set of transactions.
    func represents(_ nativeTotal: Money) -> Bool {
        home.isComplete && home.converted == nativeTotal && native == [nativeTotal]
    }
}

extension ReportsViewModel.ReportsDerived {
    /// The chart describes the headline. Validate its scope and exact sum before computing widths.
    var showsSpendingBar: Bool {
        guard !unresolved, let figures, !figures.isEmpty, figures.currency == currency,
              figures.total.currency == currency, figures.total.amountMinor > 0,
              spendSummary?.represents(figures.total) == true else { return false }
        var sum = Money.zero(in: figures.currency)
        for item in categoryBreakdown {
            guard item.total.amountMinor > 0, let next = try? sum.adding(item.total) else { return false }
            sum = next
        }
        return sum == figures.total
    }
}

/// The headline covers all currencies. The breakdown and its destinations stay in the selected currency.
struct ReportsView: View {
    @StateObject private var viewModel: ReportsViewModel
    /// Advanced mode unlocks the deeper Swift Charts section; off by default (beginner-first).
    /// Injected at the app root via `.environmentObject(env.featureFlags)`.
    @EnvironmentObject private var featureFlags: FeatureFlags
    @EnvironmentObject private var env: AppEnvironment
    /// Used to resolve bank names in the category drill-down list (same row presentation as the
    /// transaction list). Optional — without them the drill-down still shows merchant/amount/date.
    private let accounts: [Account]
    /// The category list for the current report revision.
    private let categories: [Category]

    /// Insights builds its own month-scoped model from this repository.
    private let repository: (any TransactionRepository)?
    private let entitlement: EntitlementCoordinator

    /// PERF-20: the id→category map is built once at init (not rebuilt on every `categoryName` read) and
    /// reused for the breakdown list, the drill-down title, and the advanced charts.
    private typealias CategoryEntry = (category: Category, name: String)
    private let categoriesById: [UUID: CategoryEntry]

    /// B5 — the id→display-name map for the "By account" breakdown, built once at init like
    /// `categoriesById`. "Bank · Name" when a bank is set (matching `HomeView.scopeDescription`'s
    /// account-label convention), else just the name.
    private let accountNamesById: [UUID: String]

    @AppStorage(FXRateStore.defaultsKey) private var cachedRates: Data?
    @AppStorage(HomeCurrency.defaultsKey) private var homeCode = HomeCurrency.defaultCode
    @AppStorage(HomeViewModel.balanceHiddenDefaultsKey) private var hidden = false

    private struct ReadKey: Hashable {
        let generation: Int
        let hidden: Bool
        let accounts: [Account]
        let categories: [Category]
        let home: String
        let timeZone: String
        let calendar: CalendarPreference
    }

    private var readKey: ReadKey {
        ReadKey(generation: env.rightsGeneration, hidden: hidden, accounts: accounts, categories: categories,
                home: homeCode, timeZone: featureFlags.reportTimeZoneIdentifier, calendar: featureFlags.calendarPreference)
    }

    private func reload() async {
        viewModel.configure(accounts: accounts, categories: categories, calendar: ReportingService.reportCalendar)
        await viewModel.load(scope: LedgerReadScope(environment: env))
    }

    /// B3 — custom date-range sheet state. `customFrom`/`customTo` are the sheet's working dates,
    /// seeded from the view model's active custom range (if any) each time the sheet opens.
    @State private var showCustomRangeSheet = false
    @State private var customFrom = Date()
    @State private var customTo = Date()

    init(repository: any TransactionRepository, entitlement: EntitlementCoordinator, accounts: [Account] = [], categories: [Category] = []) {
        _viewModel = StateObject(wrappedValue: ReportsViewModel(
            repository: repository, categories: categories, accounts: accounts,
            readContext: {
                ReportsViewModel.Context(home: HomeCurrency.current(), rates: try FXRateStore.read(),
                                         snapshots: try LedgerReadFiles.balanceSnapshots())
            }
        ))
        self.repository = repository
        self.entitlement = entitlement
        self.accounts = accounts
        self.categories = categories
        self.categoriesById = Self.makeCategoryIndex(categories)
        self.accountNamesById = Self.makeAccountNames(accounts)
    }

    /// Seam for previews/tests that inject a pre-configured view model.
    init(viewModel: ReportsViewModel, entitlement: EntitlementCoordinator, accounts: [Account] = [], categories: [Category] = []) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.repository = nil
        self.entitlement = entitlement
        self.accounts = accounts
        self.categories = categories
        self.categoriesById = Self.makeCategoryIndex(categories)
        self.accountNamesById = Self.makeAccountNames(accounts)
    }

    private static func makeCategoryIndex(_ categories: [Category]) -> [UUID: CategoryEntry] {
        Dictionary(categories.map { ($0.id, (category: $0, name: $0.localizedName())) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// B5 — "Bank · Name" when a bank is set, else just the name (mirrors
    /// `HomeView.scopeDescription`'s account-label convention).
    private static func makeAccountNames(_ accounts: [Account]) -> [UUID: String] {
        Dictionary(accounts.map { account in
            let label = account.bankName.map { "\($0) · \(account.localizedDisplayName)" } ?? account.localizedDisplayName
            return (account.id, label)
        }, uniquingKeysWith: { first, _ in first })
    }

    private func category(_ id: UUID?) -> Category? {
        id.flatMap { categoriesById[$0]?.category }
    }

    /// "Jan 1 – Jun 30, 2026" for the custom-range pill. Plain date formatting glued with a fixed en
    /// dash separator (not a full sentence, so no localization key — matches how `InsightsView` joins
    /// already-formatted pieces, e.g. `"\(monthLabel) · \(currency.code)"`).
    private func customRangeLabel(_ range: ClosedRange<Date>) -> String {
        var style: Date.FormatStyle = .dateTime.day().month(.abbreviated).year()
        style = DisplayDate.style(style, preference: FeatureFlags.persistedCalendar(), timeZone: ReportingService.reportCalendar.timeZone)
        return "\(range.lowerBound.formatted(style)) – \(range.upperBound.addingTimeInterval(-1).formatted(style))"
    }

    /// Display name for a breakdown row / drill-down title — a pure read of the prebuilt map (PERF-20).
    private func categoryName(_ id: UUID?) -> String {
        guard let id else { return String(localized: "Uncategorized") }
        return categoriesById[id]?.name ?? String(localized: "Unknown category")
    }

    /// B5 — display name for an account breakdown row: the prebuilt "Bank · Name" map, or "Unassigned"
    /// for the collapsed nil bucket (a transaction whose account isn't one of `accounts`).
    private func accountName(_ id: UUID?) -> String {
        guard let id else { return String(localized: "Unassigned") }
        return accountNamesById[id] ?? String(localized: "Unassigned")
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ThemeTokens.backgroundPrimary)
                .navigationTitle("Reports")
                .toolbar { toolbarContent }
                .navigationDestination(for: CategoryRoute.self) { route in
                    // UI2-13: render the snapshot captured at tap time, not a re-derivation against the
                    // live `loaded` set — a mid-flight `.refreshable` reload must not make the drill-down
                    // disagree with the bar the user tapped.
                    CategoryTransactionsView(
                        title: categoryName(route.categoryId),
                        transactions: route.transactions,
                        accounts: accounts,
                        category: category
                    )
                }
                .navigationDestination(for: UnattributedSpendRoute.self) { route in
                    CategoryTransactionsView(
                        title: String(localized: "reports.unattributedSpend", defaultValue: "Unattributed spend"),
                        transactions: route.transactions,
                        accounts: accounts,
                        category: category
                    )
                }
                .navigationDestination(for: AccountRoute.self) { route in
                    AccountCategoryBreakdownView(
                        accountName: route.accountName,
                        breakdown: route.breakdown,
                        currency: route.currency,
                        categoryName: categoryName,
                        category: category,
                        transactionsProvider: { categoryId in
                            route.transactions[categoryId] ?? []
                        },
                        accounts: accounts
                    )
                }
                .sheet(isPresented: $showCustomRangeSheet) {
                    CustomRangeSheet(
                        from: $customFrom,
                        to: $customTo,
                        onApply: {
                            viewModel.selectCustomRange(from: customFrom, to: customTo)
                            showCustomRangeSheet = false
                        },
                        onCancel: { showCustomRangeSheet = false }
                    )
                    .environment(\.timeZone, ReportingService.reportCalendar.timeZone)
                }
                .refreshable { await reload() }
                .onChange(of: cachedRates) { _, _ in
                    Task { await reload() }
                }
                .onChange(of: featureFlags.weekendDays) { _, newValue in
                    viewModel.updateAdvancedSettings(weekendDays: newValue, payday: featureFlags.payday)
                }
                .onChange(of: featureFlags.payday) { _, newValue in
                    viewModel.updateAdvancedSettings(weekendDays: featureFlags.weekendDays, payday: newValue)
                }
        }
        .id(readKey)
        .task(id: readKey) {
            guard !Task.isCancelled else { return }
            viewModel.invalidate()
            viewModel.updateAdvancedSettings(weekendDays: featureFlags.weekendDays, payday: featureFlags.payday)
            await reload()
        }
    }

    @ViewBuilder
    private var content: some View {
        if !viewModel.hasLoaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.loadFailed || (!viewModel.hasCurrentRead && !viewModel.updating) {
            // J3-07: a store failure reads as "couldn't load", never as "no spending yet" (which a user
            // reads as their data having vanished).
            loadFailedState
        } else {
            ScrollView {
                VStack(spacing: ThemeTokens.spaceLG) {
                    if let range = viewModel.customRange {
                        customRangeControl(range)
                    }
                    if viewModel.updating {
                        ProgressView()
                    } else {
                        if viewModel.result.unresolved {
                            Label(String(localized: "reports.settlement.pending"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(ThemeTokens.warningText)
                        }
                        aggregateCard
                        if let currency = viewModel.currency {
                            nativeBreakdown(currency: currency)
                        } else if !viewModel.result.unresolved {
                            emptyState
                        }
                    }
                }
                .padding(ThemeTokens.spaceMD)
            }
        }
    }

    @ViewBuilder
    private func nativeBreakdown(currency: Currency) -> some View {
        let result = viewModel.result
        let hasSpend = result.figures?.isEmpty == false
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            HStack {
                Text(hasSpend ? String(localized: "reports.whereItWent") : String(localized: "reports.native.detail"))
                    .font(ThemeTokens.fontTitle3)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                currencyControl(currency)
            }
            if let figures = result.figures, hasSpend, result.spendSummary?.represents(figures.total) != true {
                ReportAmountLine(money: figures.total, color: ThemeTokens.selectedDebit) {
                    Text("Total spent")
                }
            }
            if let inflow = result.nativeInflow, result.inflowSummary?.represents(inflow) != true {
                ReportAmountLine(money: inflow) { Text("reports.inflow.native") }
            }
            if hasSpend {
                categoryRows(currency: currency)
            } else {
                Text("reports.noSpend.currency")
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }

        if let figures = result.figures, hasSpend {
            trendCard(figures)
            if viewModel.showAccountBreakdown {
                accountCard(currency: currency)
            }
            if let unattributed = viewModel.unattributedSpend, !unattributed.isEmpty {
                unattributedSpendCard(unattributed)
            }
            moreReportsCard(currency: currency)
            if featureFlags.advancedMode {
                AdvancedChartsView(
                    advancedMode: true,
                    // B3 — `nil` for the quarterly/yearly scopes (no real `TimeReport`
                    // exists there); the view still renders its category chart / nudges.
                    report: viewModel.report,
                    breakdown: viewModel.categoryBreakdown,
                    categoryName: categoryName,
                    payCycleReport: viewModel.payCycleReport,
                    weekendSplit: viewModel.weekendSplit,
                    spendNudges: viewModel.spendNudges,
                    spendNudgesEntitled: true
                )
                if result.dailyWindowLimited {
                    Text("reports.flow.window").font(ThemeTokens.fontCaption)
                }
                CashFlowView(
                    enabled: true,
                    daily: viewModel.dailyCashFlow,
                    monthDays: viewModel.monthlyCashFlowCalendar,
                    projection: viewModel.cashFlowProjection,
                    runway: nil,
                    recurring: viewModel.recurringSplit
                )
            }
        }
    }

    private var loadFailedState: some View {
        LedgerReadFailure(lastSuccess: viewModel.lastSuccess) { Task { await reload() } }
            .padding()
    }

    @ViewBuilder
    private var aggregateCard: some View {
        let result = viewModel.result
        if result.spendSummary != nil || result.inflowSummary != nil {
            ReportCard {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                    if let spend = result.spendSummary {
                        if spend.home.isComplete {
                            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                                let sameScope = result.currency == spend.home.converted.currency && spend.represents(spend.home.converted)
                                Text(sameScope ? String(localized: "reports.youSpent") : String(localized: "reports.spend.allCurrencies"))
                                    .font(ThemeTokens.fontBody)
                                    .foregroundStyle(ThemeTokens.textSecondary)
                                ViewThatFits(in: .horizontal) {
                                    CurrencyAmount(spend.home.converted, symbolHeight: 25)
                                        .font(ThemeTokens.fontLargeTitle)
                                        .fixedSize()
                                    CurrencyAmount(spend.home.converted, symbolHeight: 18)
                                        .font(ThemeTokens.fontTitle2)
                                }
                                .foregroundStyle(ThemeTokens.textPrimary)
                                .monospacedDigit()
                            }
                            .accessibilityElement(children: .combine)
                            if result.showsSpendingBar {
                                spendingBar(total: spend.home.converted, items: result.categoryBreakdown)
                            }
                        } else {
                            incompleteSummary(spend, title: String(localized: "reports.spend.allCurrencies"))
                        }
                        rateEvidence(spend)
                    }
                    if let inflow = result.inflowSummary {
                        if inflow.home.isComplete {
                            ReportAmountLine(money: inflow.home.converted) {
                                Text("reports.inflow.allCurrencies")
                            }
                        } else {
                            incompleteSummary(inflow, title: String(localized: "reports.inflow.allCurrencies"))
                        }
                        rateEvidence(inflow)
                    }
                }
            }
        }
    }

    private func spendingBar(total: Money, items: [CategorySpend]) -> some View {
        GeometryReader { geometry in
            // Cap the gaps so a long tail of categories can't consume the available width.
            let gap = min(3, geometry.size.width / CGFloat(items.count * 8))
            let width = geometry.size.width - gap * CGFloat(items.count - 1)
            HStack(spacing: gap) {
                ForEach(items) { item in
                    let share = CGFloat(item.total.amountMinor) / CGFloat(total.amountMinor)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(MuscatTone.category(category(item.categoryId)).chart)
                        .frame(width: width * share)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .frame(height: ThemeTokens.spaceMD)
        .accessibilityHidden(true)
    }

    private func incompleteSummary(_ summary: ReportsViewModel.CurrencySummary, title: String) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            Text(title).font(ThemeTokens.fontBodyMedium)
            Label("home.fx.incomplete", systemImage: "exclamationmark.triangle")
                .foregroundStyle(ThemeTokens.warningText)
            ForEach(summary.native, id: \.currency) { money in
                ReportAmountLine(money: money) {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Text(verbatim: money.currency.code)
                        if summary.home.unconverted.contains(money) {
                            Text("reports.fx.unavailable").foregroundStyle(ThemeTokens.warningText)
                        }
                    }
                }
            }
        }
    }

    private func rateEvidence(_ summary: ReportsViewModel.CurrencySummary) -> some View {
        ForEach(summary.rates, id: \.rate.pairKey) { quote in
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                HStack {
                    Text(verbatim: quote.rate.pairKey)
                        .environment(\.layoutDirection, .leftToRight)
                    Text(quote.observedAsOf, style: .date)
                }
                Text(quote.rate.source == .manual ? String(localized: "home.fx.manual") : String(localized: "home.fx.refreshed"))
                if quote.isInverseOnly { Text("reports.fx.inverse") }
            }
            .font(ThemeTokens.fontFootnote)
            .foregroundStyle(ThemeTokens.textSecondary)
            .accessibilityElement(children: .combine)
        }
    }

    private func editCustomRange() {
        if let range = viewModel.customRange {
            customFrom = range.lowerBound
            customTo = range.upperBound.addingTimeInterval(-1)
        } else {
            let now = Date()
            customFrom = ReportingService.reportCalendar.dateInterval(of: .month, for: now)?.start ?? now
            customTo = now
        }
        showCustomRangeSheet = true
    }

    private func customRangeControl(_ range: ClosedRange<Date>) -> some View {
        HStack {
            Button(action: editCustomRange) {
                Label(customRangeLabel(range), systemImage: "calendar")
                    .frame(minHeight: 44)
            }
            Spacer()
            Button { viewModel.clearCustomRange() } label: {
                Image(systemName: "xmark.circle.fill")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(String(localized: "Clear custom range"))
        }
        .font(ThemeTokens.fontSubheadline)
        .tint(ThemeTokens.brand)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if viewModel.hasCurrentRead {
            ToolbarItem(placement: .topBarTrailing) {
                let title = viewModel.customRange == nil ? viewModel.scope.pickerTitle : String(localized: "Custom range")
                Menu {
                    ForEach(ReportScope.allCases) { scope in
                        Button { viewModel.select(scope: scope) } label: {
                            if viewModel.customRange == nil && viewModel.scope == scope {
                                Label(scope.pickerTitle, systemImage: "checkmark")
                            } else {
                                Text(scope.pickerTitle)
                            }
                        }
                    }
                    Divider()
                    Button(action: editCustomRange) {
                        Label("Custom range", systemImage: "calendar")
                    }
                } label: {
                    HStack(spacing: ThemeTokens.spaceXS) {
                        Text(title)
                        Image(systemName: "chevron.down").font(ThemeTokens.fontCaption)
                    }
                }
                .accessibilityLabel(Text("Period"))
                .accessibilityValue(Text(title))
            }
        }
    }

    @ViewBuilder
    private func currencyControl(_ selected: Currency) -> some View {
        if viewModel.availableCurrencies.count > 1 {
            Menu {
                ForEach(viewModel.availableCurrencies, id: \.self) { currency in
                    Button { viewModel.select(currency: currency) } label: {
                        if currency == selected {
                            Label(currency.code, systemImage: "checkmark")
                        } else {
                            Text(verbatim: currency.code)
                        }
                    }
                }
            } label: {
                HStack(spacing: ThemeTokens.spaceXS) {
                    Text(verbatim: selected.code)
                    Image(systemName: "chevron.down").font(ThemeTokens.fontCaption)
                }
                .frame(minHeight: 44)
            }
            .accessibilityLabel(Text("reports.native.detail"))
            .accessibilityValue(Text(verbatim: selected.code))
        } else {
            Text(verbatim: selected.code)
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    private func trendCard(_ figures: ReportFigures) -> some View {
        ReportCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Text("reports.overTime")
                    .font(ThemeTokens.fontTitle3)
                    .accessibilityAddTraits(.isHeader)
                ReportAmountLine(money: figures.average) { Text(figures.averageLabel) }
                if figures.buckets.count > viewModel.trendRows.count {
                    Text("reports.trend.window").font(ThemeTokens.fontCaption)
                }
                // Newest first, labels precomputed once in recompute() (PERF-06).
                ForEach(viewModel.trendRows) { row in
                    TrendRow(label: row.label, amount: row.amount, fraction: row.fraction)
                }
            }
        }
    }

    private func categoryRows(currency: Currency) -> some View {
        let breakdown = viewModel.categoryBreakdown
        return ForEach(breakdown) { item in
            if item.id != breakdown.first?.id { Divider() }
            // Keep the exact debit slice and revision that backed the tapped amount.
            NavigationLink(value: CategoryRoute(
                revision: viewModel.result.id,
                categoryId: item.categoryId,
                currency: currency,
                transactions: viewModel.transactions(forCategory: item.categoryId, currency: currency)
            )) {
                CategoryRow(
                    name: categoryName(item.categoryId),
                    amount: item.total,
                    count: item.count,
                    icon: MuscatIcon(category: category(item.categoryId))
                )
            }
            .buttonStyle(.plain)
        }
    }

    /// Part B — a single-row card: total spend with no identified merchant/payee, in `figures.currency`.
    /// Deliberately kept SEPARATE from `categoryBreakdown`/`categoryRows` (a category concept) — this is
    /// the merchant/counterparty-side signal (`MerchantInsights.unattributedSpendSummary`), reusing the
    /// same `CategoryRow` presentation so it reads as one visual family with "By category"/"By account".
    /// Tapping drills into the actual unattributed transactions (`UnattributedSpendRoute`), same UI2-13
    /// tap-time-snapshot discipline as `categoryRows`.
    private func unattributedSpendCard(_ summary: MerchantInsights.UnattributedSpendSummary) -> some View {
        let label = String(localized: "reports.unattributedSpend", defaultValue: "Unattributed spend")
        return ReportCard {
            NavigationLink(value: UnattributedSpendRoute(
                revision: viewModel.result.id,
                currency: summary.currency,
                transactions: viewModel.unattributedTransactions(currency: summary.currency)
            )) {
                CategoryRow(
                    name: label,
                    amount: summary.totalSpent,
                    count: summary.debitCount,
                    icon: MuscatIcon(systemName: "questionmark", tone: .neutral)
                )
            }
            .buttonStyle(.plain)
        }
    }

    /// Carry the selected account's category and transaction snapshots into the drill-down.
    private func accountCard(currency: Currency) -> some View {
        let breakdown = viewModel.accountBreakdown
        let peak = breakdown.first?.total.amountMinor ?? 0
        return ReportCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Text("By account")
                    .font(ThemeTokens.fontTitle3)
                    .accessibilityAddTraits(.isHeader)
                ForEach(breakdown) { item in
                    NavigationLink(value: AccountRoute(
                        revision: viewModel.result.id,
                        breakdown: viewModel.accountCategoryBreakdown[item.accountId] ?? [],
                        transactions: viewModel.result.accountCategoryTransactions[item.accountId] ?? [:],
                        accountId: item.accountId,
                        accountName: accountName(item.accountId),
                        currency: currency
                    )) {
                        CategoryRow(
                            name: accountName(item.accountId),
                            amount: item.total,
                            count: item.count,
                            icon: MuscatIcon(systemName: "creditcard", tone: .sky),
                            fraction: peak > 0 ? Double(item.total.amountMinor) / Double(peak) : 0
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView(
            "No spending to report yet",
            systemImage: "chart.bar",
            description: Text("Once you have spending, trends appear here.")
        )
        .padding(.top, ThemeTokens.spaceXXL)
    }

    // MARK: - More reports (wires the standalone report screens)

    /// The money story keeps its own month selector. The remaining links use the report snapshot.
    @ViewBuilder
    private func moreReportsCard(currency: Currency) -> some View {
        ReportCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Text("More reports")
                    .font(ThemeTokens.fontTitle3)
                    .accessibilityAddTraits(.isHeader)

                if let repository, viewModel.hasSpendingHistory {
                    NavigationLink {
                        InsightsView(repository: repository, entitlement: entitlement, categories: categories)
                    } label: {
                        moreReportRow(title: String(localized: "reports.story.history"), systemImage: "sparkles", tone: .honey)
                    }
                    .buttonStyle(.plain)
                }

                // Committed vs discretionary (NF-071) — free, deterministic.
                NavigationLink {
                    committedSpendDestination(currency: currency)
                } label: {
                    moreReportRow(
                        title: String(localized: "Committed vs discretionary"),
                        subtitle: String(localized: "Fixed obligations vs flexible spend"),
                        systemImage: "lock.circle"
                    )
                }
                .buttonStyle(.plain)

                // Reconciliation-gap drilldown (NF-082) — free; only when there are accounts to scope it
                // to. Picks an account first, then replays its running balance against bank snapshots.
                if !accountsForReconciliation.isEmpty {
                    NavigationLink {
                        ReconciliationAccountPickerView(
                            accounts: accountsForReconciliation,
                            transactions: viewModel.loadedTransactions,
                            snapshots: viewModel.balanceSnapshots
                        )
                    } label: {
                        moreReportRow(
                            title: String(localized: "Reconciliation"),
                            subtitle: String(localized: "reports.reconcile.history"),
                            systemImage: "checkmark.seal"
                        )
                    }
                    .buttonStyle(.plain)
                }

                if !viewModel.categoryBreakdown.isEmpty {
                    NavigationLink {
                        CategoryTrendPickerView(
                            breakdown: viewModel.categoryBreakdown,
                            currency: currency,
                            transactions: viewModel.currentSpend,
                            reference: viewModel.customRange?.upperBound ?? Date(),
                            categoryName: categoryName,
                            category: category
                        )
                    } label: {
                        moreReportRow(
                            title: String(localized: "Category trends"),
                            subtitle: String(localized: "How each category moves month to month"),
                            systemImage: "chart.xyaxis.line", tone: .sky
                        )
                    }
                    .buttonStyle(.plain)
                }

                // J3-05 — free, deterministic; offered only when the user's calendar preference is Umm
                // al-Qura (otherwise a Hijri-month breakdown is a display mode nobody asked for). The
                // underlying totals are always Gregorian/Asia-Muscat (HijriReportGrouping is display-only);
                // only the bucket LABELS switch calendar system.
                if FeatureFlags.persistedCalendar() == .islamicUmmAlQura, !viewModel.hijriMonthGroups.isEmpty {
                    NavigationLink {
                        HijriMonthBreakdownView(groups: viewModel.hijriMonthGroups)
                    } label: {
                        moreReportRow(
                            title: String(localized: "hijriMonthBreakdown.title", defaultValue: "By Hijri month"),
                            subtitle: String(localized: "hijriMonthBreakdown.subtitle", defaultValue: "Spend grouped by the Hijri calendar"),
                            systemImage: "moon.stars", tone: .iris
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// Accounts that match the report's selected currency (reconciliation replays a per-account,
    /// single-currency running balance, so only same-currency accounts make sense to offer).
    private var accountsForReconciliation: [Account] {
        guard let currency = viewModel.currency else { return [] }
        return accounts.filter { $0.currency.code == currency.code && !$0.isArchived }
    }

    /// The committed-vs-discretionary report for the selected currency, computed once from the loaded
    /// debit set (CashFlowService is pure; the view is presentation-only).
    @ViewBuilder
    private func committedSpendDestination(currency: Currency) -> some View {
        if let split = viewModel.result.committed {
            CommittedSpendReportView(split: split, trend: viewModel.result.committedTrend)
        }
    }

    private func moreReportRow(title: String, subtitle: String? = nil, systemImage: String, tone: MuscatTone = .mint) -> some View {
        HStack(spacing: ThemeTokens.spaceSM) {
            MuscatIcon(systemName: systemImage, tone: tone)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(title)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
            Spacer(minLength: ThemeTokens.spaceXS)
            Image(systemName: "chevron.forward")
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textSecondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

// MARK: - Building blocks

/// A calm, rounded surface card used for each report section.
private struct ReportCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ThemeTokens.spaceMD)
            .muscatCard()
    }
}

/// Leave space for the label to wrap, then give the amount a line of its own.
struct ReportAmountLine<Label: View>: View {
    let money: Money
    let color: Color
    let prefix: String
    let label: Label
    @Environment(\.dynamicTypeSize) private var typeSize

    init(money: Money, color: Color = ThemeTokens.textPrimary, prefix: String = "", @ViewBuilder label: () -> Label) {
        self.money = money
        self.color = color
        self.prefix = prefix
        self.label = label()
    }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: ThemeTokens.spaceSM) {
                        label.frame(idealWidth: 128, maxWidth: .infinity, alignment: .leading)
                        amount.fixedSize()
                    }
                    stacked
                }
            }
        }
        .font(ThemeTokens.fontSubheadline)
        .foregroundStyle(ThemeTokens.textSecondary)
        .accessibilityElement(children: .combine)
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            label
            amount
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var amount: some View {
        CurrencyAmount(money, prefix: prefix, symbolHeight: 13)
            .font(ThemeTokens.fontBodyMedium)
            .foregroundStyle(color)
            .monospacedDigit()
    }
}

private struct RelativeSpendBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(ThemeTokens.backgroundPrimary)
                Capsule()
                    .fill(ThemeTokens.brand)
                    .frame(width: geo.size.width * CGFloat(fraction))
            }
        }
        .frame(height: ThemeTokens.spaceSM)
        .accessibilityHidden(true)
    }
}

private struct TrendRow: View {
    let label: String
    let amount: Money
    let fraction: Double

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            ReportAmountLine(money: amount) { Text(label) }
            RelativeSpendBar(fraction: fraction)
        }
    }
}

/// B3 — the custom date-range sheet: two constrained DatePickers (mirrors `BusinessVATView`'s From/To
/// pattern) so "To" can't precede "From" and vice versa.
private struct CustomRangeSheet: View {
    @Binding var from: Date
    @Binding var to: Date
    let onApply: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                DatePicker(String(localized: "From"), selection: $from, in: ...to, displayedComponents: .date)
                DatePicker(String(localized: "To"), selection: $to, in: from..., displayedComponents: .date)
            }
            .navigationTitle(String(localized: "Custom range"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Apply"), action: onApply)
                }
            }
        }
    }
}

/// Navigation value for drilling from a category bar into its transactions. Captures the currency AND
/// the exact transaction slice at tap time (UI2-13) so the destination stays correct even if the
/// currency selection or loaded set changes afterward (e.g. a `.refreshable` reload mid-navigation).
private protocol ReportRoute: Hashable {
    var revision: UUID { get }
    var bucket: UUID? { get }
}

private extension ReportRoute {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.bucket == rhs.bucket
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(revision)
        hasher.combine(bucket)
    }
}

// Hash only the snapshot identity and bucket. SwiftUI can compare routes
// without scanning thousands of transaction values on the main actor.
private struct CategoryRoute: ReportRoute {
    let revision: UUID
    let categoryId: UUID?
    var bucket: UUID? { categoryId }
    let currency: Currency
    let transactions: [Transaction]
}

private struct UnattributedSpendRoute: ReportRoute {
    let revision: UUID
    var bucket: UUID? { nil }
    let currency: Currency
    let transactions: [Transaction]
}

private struct AccountRoute: ReportRoute {
    let revision: UUID
    let breakdown: [CategorySpend]
    let transactions: [UUID?: [Transaction]]
    let accountId: UUID?
    var bucket: UUID? { accountId }
    let accountName: String
    let currency: Currency
}

/// Build an immutable destination only when opened. Cancelling navigation
/// suppresses publication and cancels its worker.
private struct ReportDetail<Value: Sendable, Content: View>: View {
    let compute: @Sendable () -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?

    var body: some View {
        if let value {
            content(value)
        } else {
            ProgressView().task {
                let worker = Task.detached(priority: .userInitiated, operation: compute)
                let output = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { value = .some(output) }
            }
        }
    }
}

/// List navigation supplies its own chevron. Plain scroll-view links need an explicit one.
private struct CategoryRow: View {
    let name: String
    let amount: Money
    let count: Int
    let icon: MuscatIcon
    var showsChevron = true
    var fraction: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            HStack(spacing: ThemeTokens.spaceSM) {
                ReportAmountLine(money: amount) {
                    HStack(spacing: ThemeTokens.spaceSM) {
                        icon.accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name)
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.textPrimary)
                            Text(String(localized: "\(count) transactions"))
                                .font(ThemeTokens.fontSubheadline)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                }
                if showsChevron {
                    Image(systemName: "chevron.forward")
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            if let fraction {
                RelativeSpendBar(fraction: fraction)
            }
        }
        .frame(minHeight: 44)
        .padding(.vertical, ThemeTokens.spaceXS)
        .contentShape(Rectangle())
    }
}

/// The drill-down: the transactions behind one category bar, in the exact same row presentation as
/// the main transaction list (reuses `TransactionRowView`).
private struct CategoryTransactionsView: View {
    let title: String
    let transactions: [Transaction]
    let accounts: [Account]
    let category: (UUID?) -> Category?

    var body: some View {
        ReportDetail(compute: { [transactions, accounts] in
            TransactionListViewModel.makeRows(transactions: transactions, accounts: accounts)
        }) { rows in
            if rows.isEmpty {
                ContentUnavailableView(
                    "No transactions",
                    systemImage: "tray",
                    description: Text("Nothing in this category yet.")
                )
            } else {
                List(rows) { row in
                    TransactionRowView(row: row, category: category(row.categoryId))
                }
                .muscatPage()
                .listStyle(.plain)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// B5 drill-down: "where does this account's money go" — the tapped account's own category breakdown
/// for the same period, in the exact same `CategoryRow` presentation as the top-level "By category"
/// card. Tapping a row here pushes `CategoryTransactionsView` scoped to this account's transactions in
/// that category — the same destination the top-level card uses, just fed a narrower slice.
private struct AccountCategoryBreakdownView: View {
    let accountName: String
    let breakdown: [CategorySpend]
    let currency: Currency
    let categoryName: (UUID?) -> String
    let category: (UUID?) -> Category?
    /// Resolved lazily per row (this screen's `List` runs once per visit, not per parent body pass), so
    /// no upfront per-category transaction snapshot is needed here.
    let transactionsProvider: (UUID?) -> [Transaction]
    let accounts: [Account]

    var body: some View {
        let peak = breakdown.first?.total.amountMinor ?? 0
        Group {
            if breakdown.isEmpty {
                ContentUnavailableView(
                    "No spending to report yet",
                    systemImage: "chart.bar",
                    description: Text("Once you have spending, trends appear here.")
                )
            } else {
                List(breakdown) { item in
                    NavigationLink {
                        CategoryTransactionsView(
                            title: categoryName(item.categoryId),
                            transactions: transactionsProvider(item.categoryId),
                            accounts: accounts,
                            category: category
                        )
                    } label: {
                        CategoryRow(
                            name: categoryName(item.categoryId),
                            amount: item.total,
                            count: item.count,
                            icon: MuscatIcon(category: category(item.categoryId)),
                            showsChevron: false,
                            fraction: peak > 0 ? Double(item.total.amountMinor) / Double(peak) : 0
                        )
                    }
                    .buttonStyle(.plain)
                }
                .muscatPage()
                .listStyle(.plain)
            }
        }
        .navigationTitle(accountName)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Report pickers (route into the per-account / per-category report screens)

/// Lets the user pick which account to reconcile, then pushes `ReconciliationReportView` scoped to that
/// account's transactions and the same-account bank snapshots. The replay/diff lives in `BalanceLedger`;
/// this screen only narrows the inputs per account.
private struct ReconciliationAccountPickerView: View {
    let accounts: [Account]
    let transactions: [Transaction]
    let snapshots: [BalanceSnapshot]

    var body: some View {
        List(accounts) { account in
            NavigationLink {
                ReportDetail(compute: { [transactions, snapshots] in
                    BalanceLedger.reconciliationGaps(accountId: account.id, currency: account.currency,
                                                     transactions: transactions, snapshots: snapshots)
                }) { gaps in
                    ReconciliationReportView(accountName: account.localizedDisplayName, currency: account.currency, gaps: gaps)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.localizedDisplayName)
                        .font(ThemeTokens.fontCallout)
                        .foregroundStyle(ThemeTokens.textPrimary)
                    if let bank = account.bankName {
                        Text(bank)
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                }
            }
        }
        .muscatPage()
        .listStyle(.plain)
        .navigationTitle(String(localized: "Reconciliation"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Lets the user pick a category, then pushes `CategoryTrendDetailView` with stats computed once for the
/// chosen category over the report window. The breakdown rows are reused as the category list so the set
/// matches the "By category" card exactly.
private struct CategoryTrendPickerView: View {
    let breakdown: [CategorySpend]
    let currency: Currency
    let transactions: [Transaction]
    let reference: Date
    let categoryName: (UUID?) -> String
    let category: (UUID?) -> Category?

    /// Window length for the trend, in months. Matches the service default (NF-072).
    private let months = 6

    var body: some View {
        List(breakdown) { item in
            NavigationLink {
                ReportDetail(compute: { [currency, transactions, months, reference] in
                    InsightsService().categoryTrendStats(categoryId: item.categoryId, currency: currency,
                        transactions: transactions, months: months, reference: reference)
                }) { stats in
                    CategoryTrendDetailView(categoryName: categoryName(item.categoryId), stats: stats, months: months)
                }
            } label: {
                CategoryRow(
                    name: categoryName(item.categoryId),
                    amount: item.total,
                    count: item.count,
                    icon: MuscatIcon(category: category(item.categoryId)),
                    showsChevron: false
                )
            }
        }
        .muscatPage()
        .listStyle(.plain)
        .navigationTitle(String(localized: "Category trends"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// J3-05 — the Hijri-month grouping destination: a calm list of `HijriMonthGroup` rows (newest month
/// first, matching the service's own ordering), each showing the localized Hijri label + total. Kept
/// minimal — the same underlying totals as the Gregorian "By category"/trend cards, just relabeled.
private struct HijriMonthBreakdownView: View {
    let groups: [HijriMonthGroup]

    var body: some View {
        let peak = groups.map(\.total.amountMinor).max() ?? 0
        List(groups) { group in
            CategoryRow(
                name: group.label(),
                amount: group.total,
                count: group.count,
                icon: MuscatIcon(systemName: "moon.stars", tone: .iris),
                showsChevron: false,
                fraction: peak > 0 ? Double(group.total.amountMinor) / Double(peak) : 0
            )
        }
        .muscatPage()
        .listStyle(.plain)
        .navigationTitle(String(localized: "hijriMonthBreakdown.title", defaultValue: "By Hijri month"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Previews

@MainActor private func sampleReportsViewModel() -> ReportsViewModel {
    ReportsViewModel(fetchTransactions: { SampleData.transactions })
}

#Preview("Light") {
    ReportsView(viewModel: sampleReportsViewModel(), entitlement: EntitlementCoordinator(cache: InMemoryEntitlementCacheStore(tier: .premium)), accounts: SampleData.accounts, categories: SampleData.categories)
        .environmentObject(FeatureFlags())
        .environmentObject(AppEnvironment.preview())
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    ReportsView(viewModel: sampleReportsViewModel(), entitlement: EntitlementCoordinator(cache: InMemoryEntitlementCacheStore(tier: .premium)), accounts: SampleData.accounts, categories: SampleData.categories)
        .environmentObject(FeatureFlags())
        .environmentObject(AppEnvironment.preview())
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    ReportsView(viewModel: ReportsViewModel(fetchTransactions: { [] }), entitlement: EntitlementCoordinator(cache: InMemoryEntitlementCacheStore(tier: .premium)))
        .environmentObject(FeatureFlags())
        .environmentObject(AppEnvironment.preview())
}
