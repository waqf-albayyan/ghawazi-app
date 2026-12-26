// Dashboard tab: today's spending and the user's selected balance scope at a glance.
import SwiftUI
import UIKit   // J2-07: UIApplication.significantTimeChangeNotification

/// Today's outgoing spend, grouped per currency.
///
/// "Spend" is debits only — credits are income, not money leaving. The result keeps one total per
/// currency (no implicit FX, exactly like `BalanceResult`) so a mixed OMR/USD day never invents a
/// converted figure. `count` is the number of debit transactions today, for a readable subtitle.
struct TodaySpend: Equatable, Sendable {
    /// One `Money` per currency, sorted by currency code for stable display.
    let totals: [Money]
    let count: Int

    static let none = TodaySpend(totals: [], count: 0)

    var isEmpty: Bool { totals.isEmpty }
}

/// This-month aggregates for the configurable Home hero (S4). `spent` is debits-only (like TodaySpend);
/// `net` is income − expense. Both keep one `Money` per currency (no implicit FX), so a mixed-currency
/// month never invents a converted figure. Empty totals ⇒ render the calm zero/empty state.
struct MonthTotals: Equatable, Sendable {
    /// Debits this month, one per currency, sorted by code. Same rule as `TodaySpend.totals`.
    let spent: [Money]
    /// Net flow this month (credits − debits), one per currency, sorted by code. Can be negative.
    let net: [Money]
    /// Count of debit transactions this month, for the "Spent this month" subtitle.
    let spentCount: Int

    static let none = MonthTotals(spent: [], net: [], spentCount: 0)

    var spentIsEmpty: Bool { spent.isEmpty }
    var netIsEmpty: Bool { net.isEmpty }
}

/// Refresh-local inputs. Balance replay and envelopes still receive the complete fetched ledger.
struct HomeRefreshInputs {
    private(set) var window: [Transaction] = []
    private(set) var recentDebits: [Transaction] = []
    private(set) var activityIndex: [UUID: Int] = [:]
    private(set) var insightDebits: [Transaction] = []

    init(transactions: [Transaction], currencies: [UUID: Currency], transferIds: Set<UUID>,
         now: Date, calendar: Calendar) throws {
        let month = calendar.dateInterval(of: .month, for: now)
        let prior = month.flatMap { calendar.date(byAdding: .month, value: -1, to: $0.start) }
        let start = prior.flatMap { calendar.dateInterval(of: .month, for: $0)?.start } ?? .distantPast
        let end = month?.end ?? .distantFuture
        let recentStart = calendar.date(byAdding: .day, value: -31, to: now) ?? .distantPast
        var spending = Set<Currency>()
        var settled = Set<Currency>()

        for (index, tx) in transactions.enumerated() {
            if index.isMultiple(of: 512) { try Task.checkCancellation() }
            // Reconciliation asks only whether any row exists and whether a balance-affecting
            // row reaches the anchor. Keep the latest such row, or any attempt if none settled.
            if let previous = activityIndex[tx.accountId] {
                let old = transactions[previous]
                if tx.status.affectsBalance && (!old.status.affectsBalance || tx.date > old.date) {
                    activityIndex[tx.accountId] = index
                }
            } else {
                activityIndex[tx.accountId] = index
            }

            let inWindow = tx.date >= start && tx.date < end
            // Historic credits cannot affect any spending currency, chart or forecast. Avoid
            // running income classification (including merchant and note matching) on them.
            guard inWindow || tx.direction == .debit else { continue }
            let kind = ReportingService.movement(tx, transferCategoryIds: transferIds, accountCurrencies: currencies)
            guard kind.contributesToFlow else { continue }
            if tx.direction == .debit && tx.date >= recentStart && tx.date <= now {
                recentDebits.append(tx)
            }

            // Concentration and projection select their currency BEFORE restricting dates.
            // Keep the first spend in input order for each currency, even outside both months.
            // Insights ignore future spend, so preserve the first settled example as well.
            let first = kind == .spend && spending.insert(tx.amount.currency).inserted
            let firstSettled = kind == .spend && tx.date <= now && settled.insert(tx.amount.currency).inserted
            if inWindow || first || firstSettled { window.append(tx) }
        }

        if settled.count <= 1 {
            insightDebits = window.filter { $0.direction == .debit && $0.date <= now }
        } else {
            // The dominant currency depends on 90-day volume with an all-time fallback.
            // Preserve every eligible debit and its order for that decision, including refunds.
            for (index, tx) in transactions.enumerated() {
                if index.isMultiple(of: 512) { try Task.checkCancellation() }
                guard tx.direction == .debit && tx.date <= now else { continue }
                if ReportingService.movement(tx, transferCategoryIds: transferIds,
                                             accountCurrencies: currencies).contributesToFlow {
                    insightDebits.append(tx)
                }
            }
        }
    }
}

private struct HomeForecast {
    let safeToSpend: SafeToSpend?
    let hasEnoughData: Bool

    init(scope: BalanceScope, accounts: [Account], balance: BalanceResult, recurring: [RecurringItem],
         recentDebits: [Transaction], now: Date, calendar: Calendar) {
        let ids = Set(scope.resolve(against: accounts).map(\.id))
        let bills = Self.selectedBills(recurring, scope: scope, ids: ids)
        guard let primary = Self.primarySpendingTotal(balance, bills: bills) else {
            safeToSpend = nil
            hasEnoughData = false
            return
        }
        let scoped = recentDebits.filter { ids.contains($0.accountId) }
        let cashFlow = CashFlowService()
        hasEnoughData = cashFlow.forecastGate(
            currency: primary.currency, transactions: scoped, now: now, calendar: calendar
        ).hasEnoughData
        safeToSpend = cashFlow.safeToSpend(
            currency: primary.currency, balance: primary, transactions: scoped,
            recurringItems: bills, now: now, calendar: calendar
        )
    }

    static func selectedBills(_ items: [RecurringItem], scope: BalanceScope, ids: Set<UUID>) -> [RecurringItem] {
        items.filter { item in
            guard item.isActive, item.direction == .debit else { return false }
            return item.accountId.map(ids.contains) ?? (scope == .combinedAll)
        }
    }

    /// Mixed balances or bills need a narrower scope before comparing minor units.
    static func primarySpendingTotal(_ balance: BalanceResult, bills: [RecurringItem]) -> Money? {
        let values = balance.totals.count == 1 ? balance.totals : balance.totals.filter { !$0.isZero }
        guard values.count == 1, let primary = values.first,
              bills.allSatisfy({ $0.amount.currency == primary.currency }) else { return nil }
        return primary
    }
}

/// PE-074 — the pure, derived dashboard figures computed off the main actor in one detached pass
/// (today's spend + insights), then assigned back. Plain carrier; the heavy whole-history work that
/// produced it already ran on a background thread by the time this crosses back.
private struct HomeDerived {
    let todaySpend: TodaySpend
    let purchases: [HomePresentation.Purchase]
    let monthTotals: MonthTotals
    let insights: [Insight]
    let metricTiles: [MetricTileModel]
    // PERF-097 — the persisted balance anchors, read off the main actor alongside the derived figures so
    // the synchronous ledger file-read (I/O + JSON decode + one-time legacy migration) no longer blocks
    // the main thread on appear/refresh.
    let snapshots: [BalanceSnapshot]
    // Resolved from a validated checkpoint or a fresh replay for this exact read.
    let checkpointAccountBalances: [UUID: Money]
    let checkpointRestoreDetected: Bool
    let recentDebits: [Transaction]
    let forecast: HomeForecast
    let activityIndex: [UUID: Int]
}

/// Loads accounts + transactions and derives the two dashboard figures: **today's spend** (across
/// every account) and the **balance for the selected scope**. The data sources are injected as
/// closures so the screen previews and tests without a SwiftData store; the app uses the
/// `repository:` convenience init.
///
/// `now`/`calendar` are injected so "today" is deterministic in tests. Balance recomputation is pure
/// and in-memory, so switching scope is instant and never refetches.
@MainActor
final class HomeViewModel: ObservableObject {

    /// The scope whose balance is shown. User-selectable; balance meaning is never forced into one
    /// interpretation (product truth). Today's spend is deliberately *not* scoped — "what did I spend
    /// today" is an all-accounts question.
    @Published private(set) var scope: BalanceScope
    @Published private(set) var balance: BalanceResult = .empty
    private(set) var purchases: [HomePresentation.Purchase] = []
    @Published private(set) var todaySpend: TodaySpend = .none
    /// S4 — this-month aggregates for the configurable hero (spent-this-month / net-this-month). Cached
    /// like `todaySpend`; the body reads this, never re-filters.
    @Published private(set) var monthTotals: MonthTotals = .none
    @Published private(set) var accounts: [Account] = []
    /// Light, accurate spending insights for the current month. Empty until there's something to say.
    @Published private(set) var insights: [Insight] = []
    /// Pilot info-tile metrics for the current month (total spend / daily average / largest expense /
    /// transaction count / spend concentration / month-end projection), in the dominant spending currency.
    /// Empty until there's spend to summarise — a tile is emitted only when its data genuinely exists, so
    /// the grid never shows a placeholder (mirrors `InsightGenerator`).
    @Published private(set) var metricTiles: [MetricTileModel] = []
    /// FB1-33 — set only when the shown balance is genuinely uncertain (single-account scope, no/stale
    /// anchor), so the "does this look right?" confirm row stays rare. nil ⇒ confident, no prompt.
    @Published private(set) var balanceUncertainty: BalanceUncertainty?
    @Published private(set) var hasLoaded = false
    /// J2-08 — set when the most recent `load()` failed to read accounts/transactions from the store, so
    /// the view can show a retry row instead of silently rendering the same empty state a genuine
    /// fresh-install shows (which used to read as "my money is gone").
    @Published private(set) var loadFailed = false

    /// F16 — "safe to spend" for the rest of the month (deterministic STS), in the scope's primary
    /// currency. nil when there's no balance or not enough spend history yet (the tile then shows a calm
    /// "not enough data" state rather than a misleading figure).
    @Published private(set) var safeToSpend: SafeToSpend?
    @Published private(set) var safeToSpendHasEnoughData = false
    /// J2-09 — recurring bills/subscriptions threaded into safe-to-spend. The view supplies these from
    /// its `RecurringStore` (mirroring how `refreshWhatsLeft` is fed envelopes/sadaqah); defaults to
    /// empty so existing call sites/tests are unaffected until they opt in.
    private var recurringItems: [RecurringItem] = []

    /// NF-065 — cached "what's left this period" figure. PE-012: computed off the main actor when the
    /// ledger/envelopes change (via `refreshWhatsLeft`), never re-scanned from the view body per render.
    @Published private(set) var whatsLeft: WhatsLeftMetric?

    /// Category 9 — number of loaded transactions, for the setup checklist (read-only; no PII).
    var loadedTransactionCount: Int { loadedTransactions.count }

    /// v0.10.2 — stealth balance mode: when true the hero amounts render as a masked placeholder. The
    /// preference persists, so the app reopens in the same state the user left it.
    @Published private(set) var isBalanceHidden: Bool

    func syncStealth() {
        isBalanceHidden = defaults.bool(forKey: Self.balanceHiddenDefaultsKey)
    }

    /// UserDefaults key for the stealth-balance preference.
    nonisolated static let balanceHiddenDefaultsKey = "ghawazi.stealthBalance"

    /// J2-08 — throwing so `load()` can tell a genuine fetch failure apart from "no data yet".
    private let fetchAccounts: () async throws -> [Account]
    private let fetchTransactions: () async throws -> [Transaction]
    private let balanceService: BalanceService
    /// Frozen category list, only to resolve names in the insight detail (a category store arrives
    /// later). Defaults to empty — insights still render with generic category labels without it.
    private let categories: [Category]
    private let now: () -> Date
    private let calendar: Calendar
    /// Where the stealth preference persists. Injectable so tests use an isolated suite.
    private let defaults: UserDefaults

    /// Retained so a scope change recomputes the balance without hitting the store again.
    private var loadedTransactions: [Transaction] = []
    private var loadRevision = 0
    private var forecastRevision = 0
    private var recentDebits: [Transaction] = []
    private var activityIndex: [UUID: Int] = [:]
    private var refreshTask: Task<HomeDerived?, Never>?
    private var runwayTask: Task<Void, Never>?
    @Published private(set) var lastSuccessfulRead: Date?
    @Published private(set) var rates = FXRateBook()
    /// Bank-stated balance anchors (INF#43), read from the persisted `BalanceLedger`. When present, the
    /// balance card anchors on the most recent stated balance + later transactions instead of a zero start.
    private var loadedSnapshots: [BalanceSnapshot] = []
    /// PF-H — the live repository, retained ONLY so `load()` can offer it to
    /// `BalanceService.checkpointedAccountBalances` (the checkpoint fast path needs the repository itself,
    /// not just a `fetchTransactions` closure, to cast for `BalanceCheckpointIdentitySource`). `nil` for
    /// the closure-based init (previews/most tests), which replays the full ledger on every refresh.
    private let transactionRepository: (any TransactionRepository)?
    /// Per-account balances from this read only. Before loading or after an anchor edit,
    /// `recomputeBalance()` falls back to replaying the loaded ledger.
    private var checkpointAccountBalances: [UUID: Money]?
    /// PF-H — true when the last `load()` detected the transaction store's identity no longer matches an
    /// existing checkpoint while the store already holds data (a restore/replace). Folded into
    /// `balanceUncertainty` for a single-account scope so the existing re-anchor prompt fires instead of
    /// silently trusting a freshly-recomputed (but possibly bank-unconfirmed) total — see
    /// `BalanceReconciliation` and PF-H design point 6.
    @Published private(set) var checkpointRestoreDetected = false

    init(
        scope: BalanceScope = .combinedAll,
        fetchAccounts: @escaping () async throws -> [Account],
        fetchTransactions: @escaping () async throws -> [Transaction],
        categories: [Category] = [],
        balanceService: BalanceService = BalanceService(),
        now: @escaping () -> Date = { Date() },
        // ACC-22: pin "today"/"this month" bucketing to the report calendar (Asia/Muscat) so a
        // boundary transaction never lands in the wrong day/month on a travelling device.
        calendar: Calendar = ReportingService.reportCalendar,
        defaults: UserDefaults = .standard,
        transactionRepository: (any TransactionRepository)? = nil
    ) {
        self.scope = scope
        self.fetchAccounts = fetchAccounts
        self.fetchTransactions = fetchTransactions
        self.categories = categories
        self.balanceService = balanceService
        self.now = now
        self.calendar = calendar
        self.defaults = defaults
        self.transactionRepository = transactionRepository
        self.isBalanceHidden = defaults.bool(forKey: Self.balanceHiddenDefaultsKey)
    }

    /// Toggle stealth balance mode and persist the new preference.
    func toggleBalanceHidden() {
        isBalanceHidden.toggle()
        defaults.set(isBalanceHidden, forKey: Self.balanceHiddenDefaultsKey)
    }

    /// App wiring: read accounts and transactions from the live stores. Balance anchors come from the
    /// persisted `BalanceLedger` (INF#43); with no stated balances yet, `BalanceService` falls back to
    /// running totals (it handles the empty-snapshot case).
    convenience init(
        transactionRepository: any TransactionRepository,
        accountRepository: any AccountRepository,
        categories: [Category] = [],
        scope: BalanceScope = .combinedAll,
        defaults: UserDefaults = .standard
    ) {
        // PERF-08/PERF-11: read via the store-sorted `fetch(query:)` (newest-first, date-indexed)
        // rather than the unsorted `fetchAll()`. The full history is still loaded because the balance
        // card is a running total over all transactions (no snapshot store yet); the insight/today
        // work no longer re-instantiates ReportingService or re-scans repeatedly (PERF-19).
        //
        // PERF-041/070: an unscoped `TransactionQuery()` is intentional here and must NOT be narrowed to
        // `scope` — `select(_:)` recomputes the balance in memory from `loadedTransactions` (instant scope
        // switch, no refetch), `todaySpend` is deliberately all-accounts, and `CashFlowService`
        // (safe-to-spend) reads `merchantName`. The analytic projection (`fetchAnalyticRows`) omits merchant,
        // so it can't feed this path; the full domain model is required. Narrowing/projecting here would drop
        // rows the other scopes need and break the merchant-based recurring detection.
        // J2-08: propagate the repository error instead of swallowing it into `[]` — `load()` catches it
        // and sets `loadFailed`, so a genuine store failure shows a retry row rather than the identical
        // "no accounts yet" empty state a fresh install shows.
        self.init(
            scope: scope,
            fetchAccounts: { try await accountRepository.fetchAll() },
            fetchTransactions: { try await transactionRepository.fetch(query: TransactionQuery()) },
            categories: categories,
            defaults: defaults,
            transactionRepository: transactionRepository
        )
    }

    func load() async {
        // J2-08 — a genuine fetch failure surfaces as `loadFailed` (retry row) rather than silently
        // rendering as an empty ledger, which used to look identical to a fresh install with no data.
        guard !Task.isCancelled else { return }
        refreshTask?.cancel()
        refreshTask = nil
        loadRevision &+= 1
        let revision = loadRevision
        let accounts: [Account]
        let transactions: [Transaction]
        do {
            accounts = try await fetchAccounts()
            guard !Task.isCancelled, revision == loadRevision else { return }
            transactions = try await fetchTransactions()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, revision == loadRevision else { return }
            loadFailed = true
            hasLoaded = true
            return
        }
        guard !Task.isCancelled, revision == loadRevision else { return }

        // PE-074 / PE-012 — offload the whole-history pure compute (today's-spend filter+sum+sort AND
        // the insight partition/group) off the main actor. `load()` is `@MainActor`; before this both
        // ran inline on the main thread on every appear/refresh, stalling the UI on a large ledger. The
        // inputs are `Sendable` value types (a `[Transaction]` array + a frozen `[UUID: String]` name
        // map), so the detached task can't touch actor state — it only computes and we assign the
        // results back on the main actor. `todaySpend` is the *single* cached aggregate (PE-012): the
        // body never re-filters/re-sorts; it just reads `@Published var todaySpend`.
        let snapshotNow = now()
        let snapshotCalendar = calendar
        // PERF-097 — capture the injected defaults as a local so the detached closure reads the ledger
        // without capturing `self`/MainActor state. `BalanceLedgerStore.load` is a `nonisolated static`.
        let snapshotDefaults = defaults
        // Resolve category names from a frozen, Sendable map (no self/MainActor capture in the closure).
        let nameById: [UUID: String] = Dictionary(
            categories.map { ($0.id, $0.localizedName()) }, uniquingKeysWith: { first, _ in first }
        )
        let uncategorized = String(localized: "Uncategorized")
        let unknownCategory = String(localized: "Unknown category")
        // F4: transfer-category ids so insights drop ATM/CDM/transfer moves from spending.
        let transferIds = Set(categories.filter { $0.direction == .transfer }.map(\.id))
        // PF-H — ship-gated (default OFF). Both `[TransactionRepository]`-existential and `BalanceService`
        // are `Sendable`, so they cross into the detached task like the other captured values here.
        let checkpointEnabled = FeatureFlags.persistedBalanceCheckpointEnabled(defaults: snapshotDefaults)
        let checkpointRepository = transactionRepository
        let snapshotBalanceService = balanceService

        let snapshotScope = scope
        let snapshotRecurring = recurringItems
        let initialForecastRevision = forecastRevision
        let previewCategories = categories
        let worker = Task.detached(priority: .userInitiated) { () -> HomeDerived? in
            let nameFor: (UUID?) -> String = { id in
                guard let id else { return uncategorized }
                return nameById[id] ?? unknownCategory
            }
            let currencies = Dictionary(accounts.map { ($0.id, $0.currency) }, uniquingKeysWith: { first, _ in first })
            guard let inputs = try? HomeRefreshInputs(
                transactions: transactions, currencies: currencies, transferIds: transferIds,
                now: snapshotNow, calendar: snapshotCalendar
            ), !Task.isCancelled else { return nil }
            let today = Self.dailyDebits(inputs.window, now: snapshotNow, calendar: snapshotCalendar,
                                         transferCategoryIds: transferIds)
            let spend = Self.totalDebits(today)
            let purchases = HomePresentation.purchases(today, accounts: accounts, categories: previewCategories)
            let month = Self.monthTotals(transactions: inputs.window, now: snapshotNow, calendar: snapshotCalendar,
                                         transferCategoryIds: transferIds)
            guard !Task.isCancelled else { return nil }
            let insights = InsightGenerator.insights(
                transactions: inputs.insightDebits,
                categoryName: nameFor,
                now: snapshotNow,
                calendar: snapshotCalendar,
                transferCategoryIds: transferIds
            )
            // Tiles choose the first spending currency, independently of insight volume.
            guard !Task.isCancelled else { return nil }
            let metricTiles = Self.metricTiles(
                transactions: inputs.window,
                now: snapshotNow,
                calendar: snapshotCalendar,
                transferCategoryIds: transferIds
            )
            // INF#43 / PERF-097: anchor balances on the persisted bank-stated balances (BalanceLedger)
            // rather than a zero-start running total — now read here off the main actor. Empty ledger →
            // BalanceService falls back to running totals as before.
            guard !Task.isCancelled,
                  let snapshots = try? LedgerReadFiles.balanceSnapshots(defaults: snapshotDefaults) else { return nil }

            // PF-H — resolve the checkpoint-cached per-account balances (fast path), or fall back to a
            // full recompute that also self-heals the checkpoint, ONLY when ship-gated on AND a live
            // repository is available. Other reads replay every account below.
            var checkpointBalances: [UUID: Money]?
            var checkpointRestoreDetected = false
            if checkpointEnabled, let checkpointRepository {
                let fetch = await snapshotBalanceService.checkpointedAccountBalances(
                    accounts: accounts, snapshots: snapshots, preloadedTransactions: transactions,
                    repository: checkpointRepository
                )
                guard !fetch.loadFailed else { return nil }
                checkpointBalances = fetch.accountBalances
                checkpointRestoreDetected = fetch.restoreDetected
            }

            guard !Task.isCancelled else { return nil }
            let balances = checkpointBalances ?? snapshotBalanceService.perAccountBalances(
                accounts: accounts, transactions: transactions, snapshots: snapshots)
            guard !Task.isCancelled else { return nil }
            let balance = snapshotBalanceService.balance(for: snapshotScope, accounts: accounts, accountBalances: balances)
            let forecast = HomeForecast(
                scope: snapshotScope, accounts: accounts, balance: balance, recurring: snapshotRecurring,
                recentDebits: inputs.recentDebits, now: snapshotNow, calendar: snapshotCalendar)
            return HomeDerived(todaySpend: spend, purchases: purchases, monthTotals: month, insights: insights,
                               metricTiles: metricTiles, snapshots: snapshots,
                               checkpointAccountBalances: balances,
                               checkpointRestoreDetected: checkpointRestoreDetected,
                               recentDebits: inputs.recentDebits, forecast: forecast,
                               activityIndex: inputs.activityIndex)
        }
        refreshTask = worker
        let derived = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard revision == loadRevision else { return }
        refreshTask = nil
        guard !Task.isCancelled else { return }
        guard let derived else {
            loadFailed = true
            hasLoaded = true
            return
        }
        self.accounts = accounts
        self.loadedTransactions = transactions
        recentDebits = derived.recentDebits
        activityIndex = derived.activityIndex
        rates = FXRateStore.load(defaults: defaults)
        loadFailed = false
        lastSuccessfulRead = snapshotNow
        purchases = derived.purchases
        self.todaySpend = derived.todaySpend
        self.monthTotals = derived.monthTotals
        self.insights = derived.insights
        self.metricTiles = derived.metricTiles
        self.loadedSnapshots = derived.snapshots
        self.checkpointAccountBalances = derived.checkpointAccountBalances
        self.checkpointRestoreDetected = derived.checkpointRestoreDetected

        // A scope or bill edit during the detached work wins over its captured forecast.
        recomputeBalance(forecast: forecastRevision == initialForecastRevision ? derived.forecast : nil)
        self.hasLoaded = true
    }

    /// Switch the balance scope and recompute from already-loaded data (no refetch). No-op if unchanged.
    func select(_ scope: BalanceScope) {
        guard scope != self.scope else { return }
        self.scope = scope
        recomputeBalance()
    }

    /// J2-09 — update the recurring items (bills/subscriptions) used by safe-to-spend and recompute. The
    /// view calls this from its `RecurringStore`, the same pattern `refreshWhatsLeft` uses for
    /// envelopes/sadaqah.
    func updateRecurringItems(_ items: [RecurringItem]) {
        guard items != recurringItems else { return }
        recurringItems = items
        recomputeBalance()
    }

    private func recomputeBalance(forecast: HomeForecast? = nil) {
        // The per-account map belongs to this load. Confirming an anchor invalidates it immediately.
        if let checkpointAccountBalances {
            balance = balanceService.balance(for: scope, accounts: accounts, accountBalances: checkpointAccountBalances)
        } else {
            balance = balanceService.balance(
                for: scope, accounts: accounts, transactions: loadedTransactions, snapshots: loadedSnapshots
            )
        }
        // FB1-33 — only a single-account scope can prompt (so "your balance is X" is unambiguous).
        let account = BalanceReconciliation.soleAccount(scope, accounts: accounts)
        balanceUncertainty = BalanceReconciliation.uncertainty(
            scope: scope,
            accounts: accounts,
            snapshots: loadedSnapshots,
            transactions: account.flatMap { activityIndex[$0.id] }.map { [loadedTransactions[$0]] } ?? [],
            lastDismissed: account.flatMap { reviewedDate(for: $0.id) },
            now: now()
        )
        // PF-H design point 6 — a detected restore/replace must never silently degrade to an unconfirmed
        // total. For a single-account scope, force the SAME "does this look right?" prompt the existing
        // FB1-33 uncertainty banner already renders (bypassing any prior snooze — a genuine restore
        // invalidates an earlier dismissal, which was against different data). Combined/custom scopes have
        // no single account for `BalanceConfirmSheet` to re-anchor, so this only strengthens the existing,
        // already-shipped single-account path; the shown NUMBER is always correct regardless (a detected
        // restore only ever accompanies a fresh, full recompute — never a cached/stale figure).
        if checkpointRestoreDetected, balanceUncertainty == nil, account != nil {
            balanceUncertainty = .noAnchor
        }
        let result = forecast ?? HomeForecast(
            scope: scope, accounts: accounts, balance: balance, recurring: recurringItems,
            recentDebits: recentDebits, now: now(), calendar: calendar)
        safeToSpend = result.safeToSpend
        safeToSpendHasEnoughData = result.hasEnoughData
        // J2-04 — the "Budget runway" tile needs a whole-history `MonthEndProjectionService` scan; run it
        // off the main actor (see `refreshBudgetRunwayTile`) instead of synchronously inside a computed
        // property that used to re-run on every render. Fire-and-forget from this sync context, mirroring
        // `IslamicFinanceStore`'s `Task { await self.hydrate() }`.
        forecastRevision &+= 1
        runwayTask?.cancel()
        budgetRunwayTile = nil
        runwayTask = Task { [weak self] in await self?.refreshBudgetRunwayTile() }
    }

    /// Feature #6 / J2-04 — the cached "Budget runway" Key-metric tile: how many days the known balance
    /// would last at the recent daily spending pace (balance ÷ recent daily average), matching the
    /// metric's own explainer. Computed off the main actor by `refreshBudgetRunwayTile()` (called from
    /// `recomputeBalance()`) instead of synchronously inside a view computed property that used to
    /// re-scan the whole ledger on every render. Premium gating is the caller's (the view) — this only
    /// decides whether the data to show it genuinely exists.
    @Published private(set) var budgetRunwayTile: MetricTileModel?

    /// J2-04 — off-main recompute of `budgetRunwayTile`. Called from `recomputeBalance()` (load + scope
    /// change); safe to call directly too (e.g. a future explicit refresh).
    func refreshBudgetRunwayTile() async {
        guard !Task.isCancelled else { return }
        let accountIDs = Set(scope.resolve(against: accounts).map(\.id))
        let bills = HomeForecast.selectedBills(recurringItems, scope: scope, ids: accountIDs)
        guard let primary = HomeForecast.primarySpendingTotal(balance, bills: bills), primary.amountMinor > 0 else {
            budgetRunwayTile = nil
            return
        }
        let revision = forecastRevision
        let debits = recentDebits
        let snapshotNow = now()
        let snapshotCalendar = calendar
        let transferIds = Set(categories.filter { $0.direction == .transfer }.map(\.id))
        let worker = Task.detached(priority: .userInitiated) { () -> MetricTileModel? in
            let transactions = debits.filter {
                accountIDs.contains($0.accountId) && $0.amount.currency == primary.currency
            }
            guard !Task.isCancelled else { return nil }
            return Self.computeBudgetRunwayTile(
                primary: primary, transactions: transactions, now: snapshotNow, calendar: snapshotCalendar,
                transferCategoryIds: transferIds
            )
        }
        let tile = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, revision == forecastRevision else { return }
        budgetRunwayTile = tile
    }

    /// Pure: the actual budget-runway arithmetic, extracted so it can run inside `Task.detached` without
    /// touching `self`/MainActor state. Returns nil unless there's a positive balance AND a positive
    /// recent daily average in the SAME currency, so the tile never shows a misleading or
    /// divide-by-zero figure.
    nonisolated private static func computeBudgetRunwayTile(
        primary: Money, transactions: [Transaction], now: Date, calendar: Calendar, transferCategoryIds: Set<UUID>
    ) -> MetricTileModel? {
        guard let projection = MonthEndProjectionService().project(
            transactions: transactions, now: now, calendar: calendar, transferCategoryIds: transferCategoryIds
        ), projection.hasSpend else { return nil }
        let daily = projection.dailyAverage
        guard daily.currency == primary.currency, daily.amountMinor > 0 else { return nil }
        let days = Int(primary.amountMinor / daily.amountMinor)
        guard days > 0 else { return nil }
        return MetricTileModel(
            id: MetricID.budgetRunway.rawValue,
            iconSystemName: "hourglass",
            label: MetricExplainerCatalog.explainer(for: .budgetRunway).title.resolved(),
            value: String(localized: "\(days) days"),
            trend: nil
        )
    }

    // MARK: - FB1-33 balance reconciliation

    /// UserDefaults key for the per-account "last reviewed/dismissed" timestamps (the prompt snooze).
    static let balanceReviewDatesKey = "ghawazi.balanceReviewDates"

    /// The currency the confirm field should parse in (the sole account's currency).
    var balanceConfirmCurrency: Currency? {
        BalanceReconciliation.soleAccount(scope, accounts: accounts)?.currency
    }

    /// The computed amount to prefill the confirm field with. It MUST match `balanceConfirmCurrency`
    /// (the sole account's currency): `totals` is sorted by code, so `totals.first` is an arbitrary
    /// alphabetical pick and can be a *different* currency's figure — prefilling that would show digits
    /// from currency A while the sheet parses/writes them in currency B, corrupting the anchor.
    var balanceConfirmPrefill: Money? {
        guard let currency = balanceConfirmCurrency else { return nil }
        return balance.totals.first(where: { $0.currency == currency })
    }

    /// Record the user's real balance: write a user-confirmed anchor to the ledger (dated now), re-read
    /// snapshots, snooze the prompt for this account, and recompute so the figure re-anchors immediately.
    func confirmBalance(_ realBalance: Money) {
        guard let account = BalanceReconciliation.soleAccount(scope, accounts: accounts) else { return }
        var ledger = BalanceLedgerStore.load(defaults: defaults)
        refreshTask?.cancel()
        refreshTask = nil
        loadRevision &+= 1
        ledger.userConfirm(accountId: account.id, balance: realBalance, date: now())
        BalanceLedgerStore.save(ledger, defaults: defaults)
        loadedSnapshots = ledger.snapshots()
        // The cached map predates this anchor. Recompute immediately; the next load validates its digest.
        checkpointAccountBalances = nil
        markReviewed(account.id)
        recomputeBalance()
    }

    /// "Not now" — snooze the prompt for this account and clear the flag.
    func dismissBalanceUncertainty() {
        if let account = BalanceReconciliation.soleAccount(scope, accounts: accounts) {
            markReviewed(account.id)
        }
        recomputeBalance()
    }

    private func reviewedDate(for accountId: UUID) -> Date? {
        (defaults.dictionary(forKey: Self.balanceReviewDatesKey) as? [String: Date])?[accountId.uuidString]
    }

    private func markReviewed(_ accountId: UUID) {
        var map = (defaults.dictionary(forKey: Self.balanceReviewDatesKey) as? [String: Date]) ?? [:]
        map[accountId.uuidString] = now()
        defaults.set(map, forKey: Self.balanceReviewDatesKey)
    }

    /// Pure: total of today's **debit** transactions, grouped per currency. Injected `now`/`calendar`
    /// make "today" testable. Mirrors `BalanceService`'s per-currency grouping (no implicit FX).
    ///
    /// J2-05: excludes transfer-category rows (ATM/CDM/account moves are not spend) and `.declined`
    /// attempts (no money moved) — the same discipline `monthTotals`/Reports/Insights already apply, so
    /// "Spent today" never disagrees with the rest of the screen.
    nonisolated static func todaySpend(
        transactions: [Transaction],
        now: Date,
        calendar: Calendar = ReportingService.reportCalendar,   // ACC-22
        transferCategoryIds: Set<UUID> = []
    ) -> TodaySpend {
        totalDebits(dailyDebits(transactions, now: now, calendar: calendar, transferCategoryIds: transferCategoryIds))
    }

    nonisolated static func dailyDebits(_ transactions: [Transaction], now: Date, calendar: Calendar,
                                        transferCategoryIds: Set<UUID>) -> [Transaction] {
        transactions.filter {
            $0.direction == .debit
                && !$0.excludedFromReports
                && $0.status.affectsBalance
                && !ReportingService.isTransfer($0, transferCategoryIds)
                && calendar.isDate($0.date, inSameDayAs: now)
        }
    }

    nonisolated private static func totalDebits(_ todays: [Transaction]) -> TodaySpend {
        var totalsByCode: [String: Money] = [:]
        for tx in todays {
            let code = tx.amount.currency.code
            if let running = totalsByCode[code] {
                totalsByCode[code] = Money(amountMinor: running.amountMinor + tx.amount.amountMinor, currency: tx.amount.currency)
            } else {
                totalsByCode[code] = tx.amount
            }
        }
        let totals = totalsByCode.values.sorted { $0.currency.code < $1.currency.code }
        return TodaySpend(totals: totals, count: todays.count)
    }

    /// PF-I — identical rule to `todaySpend(transactions:...)` above, reading the lightweight
    /// `TransactionAnalyticRow` projection instead of full domain models (for callers that already have
    /// the projection in hand, e.g. `WidgetSnapshotWriter`'s row-based `write` overload). Must stay in
    /// exact lock-step with the `transactions:` overload; `ForegroundFetchProjectionTests` pins the two as
    /// producing identical `TodaySpend` from equivalent data.
    nonisolated static func todaySpend(
        rows: [TransactionAnalyticRow],
        now: Date,
        calendar: Calendar = ReportingService.reportCalendar,
        transferCategoryIds: Set<UUID> = []
    ) -> TodaySpend {
        let todays = rows.filter { row in
            let isTransfer = !transferCategoryIds.isEmpty
                && row.categoryId.map { transferCategoryIds.contains($0) } == true
            return row.direction == .debit
                && !row.excludedFromReports
                && row.status.affectsBalance
                && !isTransfer
                && calendar.isDate(row.date, inSameDayAs: now)
        }
        var totalsByCode: [String: Money] = [:]
        for row in todays {
            let code = row.amount.currency.code
            if let running = totalsByCode[code] {
                totalsByCode[code] = Money(amountMinor: running.amountMinor + row.amount.amountMinor, currency: row.amount.currency)
            } else {
                totalsByCode[code] = row.amount
            }
        }
        let totals = totalsByCode.values.sorted { $0.currency.code < $1.currency.code }
        return TodaySpend(totals: totals, count: todays.count)
    }

    /// Pure: this-month aggregates for the configurable hero (S4). `spent` is debits-only; `net` is
    /// credits − debits. Both grouped per currency (no implicit FX), `excludedFromReports` dropped — the
    /// same rules as `todaySpend`. "This month" is the calendar month of `now` in the injected calendar
    /// (ACC-22: Asia/Muscat by default), so a boundary transaction never lands in the wrong month.
    nonisolated static func monthTotals(
        transactions: [Transaction],
        now: Date,
        calendar: Calendar = ReportingService.reportCalendar,
        transferCategoryIds: Set<UUID> = []
    ) -> MonthTotals {
        // J2-05: exclude `.declined` attempts (no money moved) — matching every other spend/net surface.
        let thisMonth = transactions.filter {
            !$0.excludedFromReports
                && $0.status.affectsBalance
                && calendar.isDate($0.date, equalTo: now, toGranularity: .month)
        }
        var spentByCode: [String: Money] = [:]
        var netByCode: [String: Money] = [:]
        var spentCount = 0
        for tx in thisMonth {
            // B1/F4: a transfer-category move (ATM/CDM/account transfer) is neither income nor spend, so
            // exclude it from BOTH net and spent — keeping the Home heroes consistent with Reports/Insights,
            // which already drop transfers. A pure `.transfer` direction already nets to 0 via
            // signedAmountMinor; this additionally catches a transfer-category leg carrying a credit/debit
            // direction (e.g. the +50 cash leg of an ATM withdrawal).
            if ReportingService.isTransfer(tx, transferCategoryIds) { continue }
            let code = tx.amount.currency.code
            // Net: credits add, debits subtract, transfers are neutral (minor units, same currency only —
            // no FX). T1: route through signedAmountMinor so a .transfer contributes 0, never -amount.
            let runningNet = netByCode[code]?.amountMinor ?? 0
            netByCode[code] = Money(amountMinor: runningNet + tx.signedAmountMinor, currency: tx.amount.currency)
            // Spent: debits only.
            if tx.direction == .debit {
                spentCount += 1
                let runningSpent = spentByCode[code]?.amountMinor ?? 0
                spentByCode[code] = Money(amountMinor: runningSpent + tx.amount.amountMinor, currency: tx.amount.currency)
            }
        }
        let spent = spentByCode.values.sorted { $0.currency.code < $1.currency.code }
        let net = netByCode.values.sorted { $0.currency.code < $1.currency.code }
        return MonthTotals(spent: spent, net: net, spentCount: spentCount)
    }

    // MARK: - Pilot info-tile metrics

    /// Pure: the scannable info-tiles for the current month in the dominant spending currency, chosen the
    /// same way `InsightGenerator` does (J2-01: `dominantSpendingCurrency`, by actual spend volume — not
    /// an alphabetical `.first` pick; `[]` when none). Debits only, transfers/excluded rows dropped — the
    /// same discipline as the insights. Each tile is emitted only when its underlying data actually
    /// exists, so the grid never shows a placeholder. Money is never hand-formatted: every value goes
    /// through `Money.displayString(showCode:false)`.
    nonisolated static func metricTiles(
        transactions: [Transaction],
        now: Date,
        calendar: Calendar = ReportingService.reportCalendar,   // ACC-22: pinned zone, not .current
        transferCategoryIds: Set<UUID> = []
    ) -> [MetricTileModel] {
        let month = calendar.dateInterval(of: .month, for: now)
        let recordedCount = transactions.filter { tx in
            tx.status.affectsBalance && tx.date <= now
                && (month.map { interval in interval.start <= tx.date && tx.date < interval.end } ?? false)
        }.count
        let priorCount: Int = {
            guard let month, let priorStart = calendar.date(byAdding: .month, value: -1, to: month.start),
                  let priorEnd = calendar.date(byAdding: .month, value: -1, to: now) else { return 0 }
            return transactions.filter {
                $0.status.affectsBalance && $0.date >= priorStart && $0.date <= priorEnd
            }.count
        }()

        let concentration = SpendConcentrationService.concentration(
            transactions: transactions, now: now, calendar: calendar,
            transferCategoryIds: transferCategoryIds, period: .thisMonth
        )
        let projection = MonthEndProjectionService().project(
            transactions: transactions, now: now, calendar: calendar,
            transferCategoryIds: transferCategoryIds
        )

        // B2 — period-over-period baselines, computed once here (not per tile) and reused below.
        // `priorWindow` mirrors the elapsed portion of THIS month one month earlier, so a partial current
        // month compares against an equally partial prior month rather than a full one (which would
        // always read as "down" early in the month, a misleading trend). `priorMonthActualTotal` is the
        // real, COMPLETE previous calendar month — the fair baseline for `eomProjection`, since that tile
        // is itself already a full-month estimate.
        let priorWindow = priorPeriodConcentration(
            transactions: transactions, now: now, calendar: calendar, transferCategoryIds: transferCategoryIds
        )
        let priorMonthActualTotal = previousCalendarMonthConcentration(
            transactions: transactions, now: now, calendar: calendar, transferCategoryIds: transferCategoryIds
        )?.totalMinor

        // Reuse the bilingual catalog titles as tile labels (EN + MSA), so no label ever ships one-language.
        func label(_ id: MetricID) -> String { MetricExplainerCatalog.explainer(for: id).title.resolved() }

        var tiles: [MetricTileModel] = []

        // Month spend, largest expense, count and concentration all come from the one concentration pass —
        // non-nil only when there is real spend this month, which is exactly when these tiles should show.
        if let concentration, concentration.totalMinor > 0 {
            tiles.append(MetricTileModel(
                id: MetricID.totalSpend.rawValue,
                iconSystemName: "creditcard",
                label: label(.totalSpend),
                value: concentration.total.displayString(showCode: false),
                trend: MetricTrend.periodOverPeriod(
                    current: concentration.totalMinor, prior: priorWindow?.concentration?.totalMinor ?? 0
                )
            ))
        }

        // Daily average — only once there's month-to-date spend to divide.
        if let projection, projection.hasSpend {
            // Prior "daily average" over the same elapsed window: same total-over-days shape as the
            // current figure (`projection.dailyAverage` is MTD spend ÷ days elapsed), so the two are
            // directly comparable.
            let priorDailyAverageMinor = priorWindow.map {
                ($0.concentration?.totalMinor ?? 0) / Int64($0.elapsedDays)
            }
            tiles.append(MetricTileModel(
                id: MetricID.dailyAverage.rawValue,
                iconSystemName: "calendar",
                label: label(.dailyAverage),
                value: projection.dailyAverage.displayString(showCode: false),
                trend: MetricTrend.periodOverPeriod(
                    current: projection.dailyAverage.amountMinor, prior: priorDailyAverageMinor ?? 0
                )
            ))
        }

        if let largest = concentration?.largest {
            tiles.append(MetricTileModel(
                id: MetricID.largestExpense.rawValue,
                iconSystemName: "arrow.up.right",
                label: label(.largestExpense),
                value: largest.amount.displayString(showCode: false),
                trend: MetricTrend.periodOverPeriod(
                    current: largest.amount.amountMinor,
                    prior: priorWindow?.concentration?.largest?.amount.amountMinor ?? 0
                )
            ))
        }

        if recordedCount > 0 {
            tiles.append(MetricTileModel(
                id: MetricID.transactionCount.rawValue,
                iconSystemName: "list.bullet",
                label: label(.transactionCount),
                value: "\(recordedCount)",   // a plain count, never money — no Money formatting
                trend: MetricTrend.periodOverPeriod(
                    current: Int64(recordedCount),
                    prior: Int64(priorCount)
                )
            ))
        }

        if let concentration, concentration.totalMinor > 0 {
            let pct = Int(concentration.largestSharePercent.rounded())
            // Scaled by 100 (basis points) before diffing so a 1-point real move (e.g. 24.6% → 25.8%)
            // doesn't get crushed by rounding both sides to whole percent first.
            tiles.append(MetricTileModel(
                id: MetricID.spendConcentration.rawValue,
                iconSystemName: "chart.pie",
                label: label(.spendConcentration),
                value: "\(pct)%",
                trend: MetricTrend.periodOverPeriod(
                    current: Int64((concentration.largestSharePercent * 100).rounded()),
                    prior: Int64(((priorWindow?.concentration?.largestSharePercent ?? 0) * 100).rounded())
                )
            ))
        }

        // Month-end projection — same gate as the daily average (needs run-rate spend). Compared against
        // last month's REAL total (see `priorMonthActualTotal` above), not a truncated slice.
        if let projection, projection.hasSpend {
            tiles.append(MetricTileModel(
                id: MetricID.eomProjection.rawValue,
                iconSystemName: "calendar.badge.clock",
                label: label(.eomProjection),
                value: projection.projectedMonthTotal.displayString(showCode: false),
                trend: MetricTrend.periodOverPeriod(
                    current: projection.projectedMonthTotal.amountMinor, prior: priorMonthActualTotal ?? 0
                )
            ))
        }

        return tiles
    }

    /// B2 — the equal-length window one calendar month before `now`: same start-of-month anchor, shifted
    /// back a month, truncated to the same number of elapsed days as the current (possibly partial)
    /// month. Comparing this against the current window (also naturally truncated to "today", since no
    /// transaction is ever dated in the future) is what makes the trend an honest like-for-like — a
    /// straight full-month-vs-partial-month comparison would always read as "down" early in the month.
    /// `nil` only on a calendar edge case (can't resolve month/day arithmetic); callers then skip the
    /// trend for that tile rather than show a bogus figure.
    private struct PriorPeriodWindow {
        let concentration: ConcentrationResult?
        let elapsedDays: Int
    }

    nonisolated private static func priorPeriodConcentration(
        transactions: [Transaction], now: Date, calendar: Calendar, transferCategoryIds: Set<UUID>
    ) -> PriorPeriodWindow? {
        guard let thisMonthStart = calendar.dateInterval(of: .month, for: now)?.start else { return nil }
        let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
        // Mirrors MonthEndProjectionService's own `daysElapsed`: day-of-month clamped into [1, daysInMonth].
        let elapsedDays = Swift.min(Swift.max(1, calendar.component(.day, from: now)), daysInMonth)
        guard let priorMonthStart = calendar.date(byAdding: .month, value: -1, to: thisMonthStart),
              let rawWindowEnd = calendar.date(byAdding: .day, value: elapsedDays, to: priorMonthStart)
        else { return nil }
        // Clamp: a longer current month (e.g. 31-day March) shifted back a month can overrun a shorter
        // prior month (28-day February) far enough to spill into THIS month's own data. Capping at
        // `thisMonthStart` keeps the two windows disjoint.
        let priorWindowEnd = Swift.min(rawWindowEnd, thisMonthStart)
        let interval = DateInterval(start: priorMonthStart, end: priorWindowEnd)
        let concentration = SpendConcentrationService.concentration(
            transactions: transactions, now: now, calendar: calendar,
            transferCategoryIds: transferCategoryIds, period: .custom(interval)
        )
        // Use the WINDOW's actual day count (post-clamp), not `elapsedDays`, as the divisor for any
        // "daily average" derived from `concentration.totalMinor` — keeps that figure accurate even on
        // the rare day a longer current month overruns a shorter prior month (see the clamp above).
        let actualDays = calendar.dateComponents([.day], from: priorMonthStart, to: priorWindowEnd).day ?? elapsedDays
        return PriorPeriodWindow(concentration: concentration, elapsedDays: Swift.max(1, actualDays))
    }

    /// B2 — the complete previous calendar month (not truncated), used only to baseline `eomProjection`
    /// against a real finished month rather than an equal-length partial slice.
    nonisolated private static func previousCalendarMonthConcentration(
        transactions: [Transaction], now: Date, calendar: Calendar, transferCategoryIds: Set<UUID>
    ) -> ConcentrationResult? {
        guard let thisMonthStart = calendar.dateInterval(of: .month, for: now)?.start,
              let priorAnchor = calendar.date(byAdding: .month, value: -1, to: thisMonthStart),
              let priorMonthInterval = calendar.dateInterval(of: .month, for: priorAnchor)
        else { return nil }
        return SpendConcentrationService.concentration(
            transactions: transactions, now: now, calendar: calendar,
            transferCategoryIds: transferCategoryIds, period: .custom(priorMonthInterval)
        )
    }

    // MARK: - NF-065 "What's left this period"

    /// The "what's left this period" hero metric for the currently-loaded ledger, given the user's
    /// envelopes/sadaqah (held by `IslamicFinanceStore`, read at the call site). Uses the already-loaded
    /// transactions so the hero costs nothing extra to fetch. `nil` ⇒ no active period ⇒ hide the card.
    func whatsLeftThisPeriod(envelopes: [SpendingEnvelope], sadaqah: [SadaqahEntry]) -> WhatsLeftMetric? {
        Self.whatsLeftThisPeriod(
            envelopes: envelopes, transactions: loadedTransactions, sadaqah: sadaqah, now: now()
        )
    }

    /// PE-012 — recompute the cached `whatsLeft` metric off the main actor from the loaded ledger and the
    /// user's envelopes/sadaqah (held by `IslamicFinanceStore` at the call site). Called from the view's
    /// `.task`/on-change instead of scanning the whole history inside the render body every frame.
    func refreshWhatsLeft(envelopes: [SpendingEnvelope], sadaqah: [SadaqahEntry]) async {
        let revision = loadRevision
        let transactions = loadedTransactions
        let snapshotNow = now()
        let metric = await Task.detached(priority: .userInitiated) { () -> WhatsLeftMetric? in
            Self.whatsLeftThisPeriod(
                envelopes: envelopes, transactions: transactions, sadaqah: sadaqah, now: snapshotNow
            )
        }.value
        guard !Task.isCancelled, revision == loadRevision else { return }
        self.whatsLeft = metric
    }

    /// Pure: the budgeting remainder for the active envelope period — a single calm number = target −
    /// committed for the one envelope whose window currently covers `now`. Mirrors `EnvelopeScheduler`'s
    /// same-currency, no-FX accounting. Returns `nil` when no envelope is active, so the hero stays a
    /// single number and never shows a placeholder. If several envelopes overlap (rare), the one ending
    /// soonest wins — that's the period the user is most immediately spending against.
    nonisolated static func whatsLeftThisPeriod(
        envelopes: [SpendingEnvelope],
        transactions: [Transaction],
        sadaqah: [SadaqahEntry] = [],
        now: Date
    ) -> WhatsLeftMetric? {
        let active = envelopes
            .filter { $0.covers(now) }
            .sorted { $0.endDate < $1.endDate }
        guard let envelope = active.first else { return nil }
        let progress = EnvelopeScheduler().progress(
            for: envelope, transactions: transactions, sadaqah: sadaqah
        )
        return WhatsLeftMetric(
            label: envelope.name,
            remaining: progress.remaining,
            isOverBudget: progress.isOverBudget
        )
    }
}

/// NF-065 — the single calm "what's left this period" figure for the Home hero: the budgeting remainder
/// for the active envelope window. Pure value type; integer minor units inside `remaining`.
struct WhatsLeftMetric: Equatable, Sendable {
    /// The envelope/period name (e.g. "Ramadan") shown under the number.
    let label: String
    /// Target − committed for the active period. Negative when over budget.
    let remaining: Money
    let isOverBudget: Bool
}

/// Human-readable label for a balance scope. Kept in the UI layer (not the domain `BalanceScope`) so
/// the model stays a pure, Apple-free value usable on Android later. English placeholders for now;
/// localized strings arrive with the broader Arabic pass.
extension BalanceScope {
    func displayLabel(accounts: [Account]) -> String {
        switch self {
        case .combinedAll:    return String(localized: "All accounts")
        case .combinedCash:   return String(localized: "Cash")
        case .account(let id): return accounts.first { $0.id == id }?.localizedDisplayName ?? String(localized: "Account")
        case .custom:         return String(localized: "Custom")
        }
    }

    /// A plain sentence spelling out exactly what the shown balance covers, so the figure is never
    /// ambiguous (v0.12.3 — balance interpretation must read clearly). Sits under the amount.
    func scopeDescription(accounts: [Account]) -> String {
        switch self {
        case .combinedAll:  return String(localized: "Across all your accounts")
        case .combinedCash: return String(localized: "Cash accounts only")
        case .account(let id):
            guard let account = accounts.first(where: { $0.id == id }) else { return String(localized: "One account") }
            if let bank = account.bankName { return "\(bank) · \(account.localizedDisplayName)" }
            return account.localizedDisplayName
        case .custom:       return String(localized: "A custom selection of accounts")
        }
    }
}

/// Home/dashboard: the primary "I know where my money went" surface and one of the 4 launch screens.
/// Two calm hero cards — the selected-scope balance (with an inline scope switcher) and today's spend.
struct HomeView: View {
    @StateObject private var viewModel: HomeViewModel
    /// S16 — the effective (enabled, ordered) tiles to render. The premium/free decision is made by the
    /// caller (RootTabView); HomeView just renders what it's given. Defaults to all tiles for previews.
    private let tiles: [HomeTile]
    /// Stage 2 UI integration — the app-provided category tree, threaded to the Tools hub (feature
    /// launchers) presented from the toolbar. Empty in the preview/test seam.
    private let categories: [Category]
    /// H2 — switch the root tab (Home balance → Accounts). Injected by RootTabView; nil in previews/tests.
    private let onSwitchTab: ((NavDestination) -> Void)?
    /// H3 — open the Transactions tab pre-filtered to today (from the "Spent today" card). Injected by
    /// RootTabView; nil in previews/tests.
    private let onShowToday: (() -> Void)?
    /// Feature B (notification tap routing) — bumped by RootTabView when a `.reviewQueue`/
    /// `.parseNeedsReview` notification is tapped AND the app is confirmed unlocked (never while the
    /// app-lock overlay is showing — see `RootTabView.routeToPendingNotificationDestination`), so this
    /// only ever opens the sheet behind a real unlock. Mirrors the `onShowToday`/`txFilterToken` pattern:
    /// a monotonically increasing counter (not a `Bool`) so re-tapping the same kind of notification
    /// re-triggers even if the sheet was already dismissed. Defaults to 0 for every existing caller/preview.
    private let openReviewQueueSignal: Int
    /// EASE-003 — show the Tools-hub toolbar entry on Home. RootTabView passes `decoy == nil`, so the hub
    /// (which reads live liabilities/goals/budgets/zakat/salary with no decoy variants) is WITHHELD in a
    /// decoy/duress session, matching SettingsHubView.showsMoreHub (SH-014). Default false = preview/decoy-safe.
    private let showsToolsEntry: Bool
    /// UI-O — mirrors `showsToolsEntry`'s SH-014 gate for the `.owed`/`.upcoming` tiles: both read
    /// `LiabilityStore`/`RecurringStore` directly, neither of which has a decoy counterpart (the same
    /// reason `AccountListView` withholds `env.liabilityStore` under decoy). RootTabView passes
    /// `decoy != nil`; default false keeps every preview/test seam genuine. See `showsLiveStoreTiles`.
    private let isDecoy: Bool
    /// Category 9 — onboarding state for the personalized setup checklist (Task 73).
    @EnvironmentObject private var onboarding: OnboardingState
    /// Category 9 — read the verified tier for the auto-input checklist step.
    @EnvironmentObject private var env: AppEnvironment
    // App Review 2.1(a): Home previously stacked ~10 separate `.sheet(isPresented:)` modifiers on one
    // view. Multiple sheets on the same view is a SwiftUI anti-pattern where some silently fail to
    // present — worst on iPad (the reviewer saw "Choose your bank / Add Card" do nothing). Consolidated
    // into ONE `.sheet(item:)` driven by this enum, so every entry point presents reliably.
    private enum HomeSheet: Identifiable {
        case tools, balanceConfirm, setupImport
        case bankPicker, manualEntry, paste, automationWizard, reviewQueue
        case owed, upcoming   // UI-O — tap-through targets for the promoted "What I owe" / "Upcoming" tiles
        case metricExplainer(MetricID)

        var id: String {
            switch self {
            case .tools:              return "tools"
            case .balanceConfirm:     return "balanceConfirm"
            case .setupImport:        return "setupImport"
            case .bankPicker:         return "bankPicker"
            case .paste: return "paste"
            case .manualEntry:        return "manualEntry"
            case .automationWizard:   return "automationWizard"
            case .reviewQueue:        return "reviewQueue"
            case .owed:               return "owed"
            case .upcoming:           return "upcoming"
            case .metricExplainer(let m): return "metric-\(m.rawValue)"
            }
        }
    }
    @AppStorage(HomeViewModel.balanceHiddenDefaultsKey) private var stealth = false
    @AppStorage(PrivacyModeArbiter.demoKey) private var demoMode = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var activeSheet: HomeSheet?
    @State private var openedPurchase: UUID?
    // EASE-004 — pending low-confidence review count for the Home review-queue tile.
    @State private var reviewPendingCount = 0
    /// J2-07 — foreground-reload coalescing (mirrors `RootTabView.ForegroundRefreshPolicy`).
    @Environment(\.scenePhase) private var scenePhase
    @State private var lastForegroundLoad: Date?
    private let foregroundLoadDebounce: TimeInterval = 2

    /// Held so the setup-checklist "Record your first transaction" step can present `ManualEntryView`
    /// against the live store. Optional — nil in the preview/test seam (that init has no repository).
    private let transactionRepository: (any TransactionRepository)?

    init(transactionRepository: any TransactionRepository, accountRepository: any AccountRepository,
         categories: [Category] = [], tiles: [HomeTile] = HomeTile.allCases,
         onSwitchTab: ((NavDestination) -> Void)? = nil,
         onShowToday: (() -> Void)? = nil,
         showsToolsEntry: Bool = false,
         isDecoy: Bool = false,
         openReviewQueueSignal: Int = 0) {
        self.tiles = tiles
        self.categories = categories
        self.onSwitchTab = onSwitchTab
        self.onShowToday = onShowToday
        self.showsToolsEntry = showsToolsEntry
        self.isDecoy = isDecoy
        self.openReviewQueueSignal = openReviewQueueSignal
        self.transactionRepository = transactionRepository
        _viewModel = StateObject(wrappedValue: HomeViewModel(
            transactionRepository: transactionRepository,
            accountRepository: accountRepository,
            categories: categories
        ))
    }

    /// Seam for previews/tests that inject a pre-configured view model.
    init(viewModel: HomeViewModel, tiles: [HomeTile] = HomeTile.allCases) {
        self.tiles = tiles
        self.categories = []
        self.onSwitchTab = nil
        self.onShowToday = nil
        self.showsToolsEntry = false
        self.isDecoy = false
        self.openReviewQueueSignal = 0
        self.transactionRepository = nil
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    private func refreshDashboard() async {
        await viewModel.load()
        guard !Task.isCancelled, !viewModel.loadFailed, !isDecoy else { return }
        let store = env.islamicFinanceStore
        await viewModel.refreshWhatsLeft(envelopes: store.envelopes, sadaqah: store.sadaqah)
        guard !Task.isCancelled else { return }
        viewModel.updateRecurringItems(env.recurringStore.items)
        await loadReviewPendingCount()
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ThemeTokens.backgroundPrimary)
                .toolbar(.hidden, for: .navigationBar)
                .onChange(of: stealth, initial: true) { _, _ in viewModel.syncStealth() }
                .navigationDestination(item: $openedPurchase) { id in
                    if let repository = transactionRepository, !isDecoy, !demoMode {
                        HomePurchaseDetail(id: id, repository: repository, accounts: viewModel.accounts,
                                           categories: categories, hidden: env.hiddenAccounts,
                                           locks: env.categoryLocks, lock: env.appLock) {
                            Task { await refreshDashboard() }
                        }
                        .toolbar(.visible, for: .navigationBar)
                    }
                }
                .task {
                    await refreshDashboard()
                    env.firstLoadSettled = true
                }
                .refreshable { await refreshDashboard() }
                // J2-07 — reload on foreground (coalesced/debounced like RootTabView's own foreground
                // refresh) and on a real calendar day change, so an overnight background never leaves
                // "today"/the ledger stale until the next manual pull-to-refresh.
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    let now = Date()
                    guard ForegroundRefreshPolicy.shouldRefresh(
                        last: lastForegroundLoad, now: now, debounce: foregroundLoadDebounce, force: false
                    ) else { return }
                    lastForegroundLoad = now
                    Task { await refreshDashboard() }
                }
                // Foundation-qualified: the app declares its own `protocol NotificationCenter` (NotificationService.swift).
                .onReceive(Foundation.NotificationCenter.default.publisher(for: NSNotification.Name.NSCalendarDayChanged)) { _ in
                    Task { await refreshDashboard() }
                }
                .onReceive(Foundation.NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    Task { await refreshDashboard() }
                }
                // J5-04 — republish the widget snapshot the instant stealth mode flips, so a Home-Screen
                // widget never keeps showing cleartext (or a stale mask) until the next foreground cycle.
                .onChange(of: viewModel.isBalanceHidden) { _, _ in
                    guard !isDecoy else { return }
                    Task { await env.refreshWidgetSnapshot() }
                }
                // Feature B (notification tap routing) — RootTabView bumps this only once the app is
                // confirmed unlocked (never from a locked state), so opening the sheet here can never
                // surface review-queue content behind/ahead of the lock screen.
                .onChange(of: openReviewQueueSignal) { _, newValue in
                    guard newValue > 0 else { return }
                    activeSheet = .reviewQueue
                }
                // 2.1(a) fix: ONE sheet presenter for every Home entry point (was ~10 stacked `.sheet`s).
                .sheet(item: $activeSheet, onDismiss: {
                    // Review, tools, bills and account creation can all change the visible snapshot.
                    Task { await refreshDashboard() }
                }) { sheet in
                    switch sheet {
                    case .tools:
                        ToolsHubView(accounts: viewModel.accounts, categories: categories)
                    case .balanceConfirm:
                        BalanceConfirmSheet(
                            currency: viewModel.balanceConfirmCurrency ?? .omr,
                            prefill: viewModel.balanceConfirmPrefill,
                            onConfirm: { viewModel.confirmBalance($0) },
                            onCancel: { viewModel.dismissBalanceUncertainty() }
                        )
                    case .setupImport:
                        ImportFromOtherAppView(accounts: viewModel.accounts)
                    case .bankPicker:
                        // BankPickerStepView writes onboarding.hasPickedBank so completing it checks the row off.
                        NavigationStack {
                            BankPickerStepView(onContinue: { activeSheet = nil })
                        }
                    case .manualEntry:
                        if let transactionRepository, canCapture {
                            ManualEntryView(repository: transactionRepository, accounts: viewModel.accounts,
                                            categories: categories)
                        }
                    case .paste:
                        if canCapture {
                            PasteMessageView(onCaptured: { Task { await refreshDashboard() } })
                        }
                    case .automationWizard:
                        SetupAutomationWizard(onFinish: { activeSheet = nil })
                    case .reviewQueue:
                        if let transactionRepository {
                            // JI-24 — surface NF-012's recently-skipped-as-duplicate strip here too.
                            // LP-5 — surface staged partial parses (design decision A) and let a
                            // missing-institution partial link out to the account-mapping picker.
                            ReviewQueueView(repository: transactionRepository, accounts: viewModel.accounts,
                                            categories: categories,
                                            skippedDuplicates: isDecoy ? nil : IngestionComposition.skippedDuplicates,
                                            pendingParseProvider: isDecoy ? nil : IngestionComposition.pendingParses,
                                            accountMapper: isDecoy ? nil : IngestionComposition.sharedMapper)
                        }
                    case .owed:
                        // UI-O — tap-through from the promoted "What I owe" tile. Only ever presented when
                        // `showsLiveStoreTiles(isDecoy:)` allowed the tile to render in the first place.
                        LiabilityStoreListView(store: env.liabilityStore, repository: transactionRepository,
                                               accounts: viewModel.accounts, categories: categories)
                    case .upcoming:
                        // UI-O — tap-through from the promoted "Upcoming" tile.
                        RecurringListView(store: env.recurringStore)
                    case .metricExplainer(let metric):
                        MetricExplainerSheet(
                            metric: metric,
                            headlineValue: viewModel.metricTiles.first { $0.id == metric.rawValue }?.value
                        )
                    }
                }
        }
    }

    /// Category 9 (Task 73) — the personalized setup checklist, shown until setup is finished.
    @ViewBuilder
    private var setupChecklistCard: some View {
        let setupState = SetupState(
            hasPickedBank: onboarding.hasPickedBank,
            accountCount: viewModel.accounts.count,
            transactionCount: viewModel.loadedTransactionCount,
            shortcut: onboarding.shortcut,
            hasImportedHistory: onboarding.hasImportedHistory
        )
        if !onboarding.hasDismissedChecklist {
            SetupChecklistView(
                state: setupState,
                onSelect: { step in
                    switch step {
                    case .pickBank:         activeSheet = .bankPicker
                    case .addAccount:       onSwitchTab?(.accounts)
                    case .firstTransaction: activeSheet = .manualEntry
                    case .enableAutoInput:  activeSheet = .automationWizard
                    case .importHistory:    activeSheet = .setupImport
                    }
                },
                onDismiss: { onboarding.dismissChecklist() }
            )
        }
    }

    private var canCapture: Bool {
        transactionRepository != nil && !isDecoy && !demoMode && !env.appLock.isLocked && !env.isRestoring &&
            viewModel.hasLoaded && !viewModel.loadFailed
    }

    @ViewBuilder private var tools: some View {
        if showsToolsEntry && !isDecoy {
            Button { activeSheet = .tools } label: {
                Label(String(localized: "Tools"), systemImage: "square.grid.2x2")
                    .modifier(HarbourToolStyle())
            }
        }
        if canCapture {
            Menu {
                Button {
                    if canCapture { activeSheet = .manualEntry }
                } label: {
                    Label(String(localized: "list.add.manual"), systemImage: "square.and.pencil")
                }
                Button {
                    if canCapture { activeSheet = .paste }
                } label: {
                    Label(String(localized: "list.add.pasteMessage"), systemImage: "doc.on.clipboard")
                }
            } label: {
                Label("Add transaction", systemImage: "plus").modifier(HarbourToolStyle(prominent: true))
            }
            .accessibilityLabel("Add transaction")
        }
    }

    // Preserve saved order, including a custom first tile. The illustration follows
    // the opening balance only when that tile would already be at the top.
    private var visibleTiles: [HomeTile] {
        HomePresentation.tiles(tiles, hero: env.appearance.heroMetric).filter {
            $0 != .whatsLeft || viewModel.whatsLeft != nil
        }
    }

    @ViewBuilder
    private var content: some View {
        if !viewModel.hasLoaded {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let ordered = visibleTiles
            let featured = ordered.first == .balance && !viewModel.loadFailed
            ScrollView {
                VStack(spacing: 0) {
                    HarbourHeader(tight: featured && env.appearance.heroMetric == .balance &&
                                  viewModel.balanceUncertainty == nil && viewModel.scope == .combinedAll) {
                        tools
                    } content: {
                        if featured { heroCard }
                    }
                    VStack(spacing: ThemeTokens.spaceLG) {
                        loadFailedRow
                        if !viewModel.loadFailed {
                            if !isDecoy {
                                UntrackedBalanceAlertBanner(accounts: viewModel.accounts, isBalanceHidden: stealth || viewModel.isBalanceHidden)
                            }
                            if viewModel.loadedTransactionCount == 0 && !isDecoy { setupChecklistCard }
                            if featured && env.appearance.heroMetric == .spentToday {
                                purchasePreview
                            }
                            dashboardTiles(Array(ordered.dropFirst(featured ? 1 : 0)))
                            if viewModel.loadedTransactionCount > 0 && !isDecoy { setupChecklistCard }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(ThemeTokens.spaceMD)
                    .background(ThemeTokens.backgroundPrimary,
                                in: UnevenRoundedRectangle(topLeadingRadius: 30, topTrailingRadius: 30))
                }
            }
        }
    }

    @ViewBuilder
    private func dashboardTiles(_ ordered: [HomeTile]) -> some View {
        let live = Self.showsLiveStoreTiles(isDecoy: isDecoy)
        let debts = live && ordered.contains(.owed) ? LiabilityCalculator.unsettled(env.liabilityStore.liabilities) : []
        let bills = live && ordered.contains(.upcoming)
            ? RecurringCalculator.upcoming(env.recurringStore.items, within: Self.upcomingTileWindowDays)
                .filter { $0.direction == .debit }
            : []
        let groups = HomePresentation.groups(ordered, owes: !debts.isEmpty, bills: !bills.isEmpty)
        ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
            switch group {
            case .single(let tile):
                tileView(tile)
            case .commitments(let owedFirst):
                let debt = CommitmentSummary(
                    title: "home.debts", symbol: "creditcard", tone: .iris,
                    totals: LiabilityCalculator.owedTotals(debts),
                    caption: Self.nextDueLiability(debts).map {
                        viewModel.isBalanceHidden ? Self.dueSoonText($0.dueDate ?? Date()) :
                            "\($0.name) · \(Self.dueSoonText($0.dueDate ?? Date()))"
                    } ?? String(localized: "What I owe"),
                    hidden: stealth || viewModel.isBalanceHidden
                ) { activeSheet = .owed }
                let due = CommitmentSummary(
                    title: "home.dueBills", symbol: "calendar", tone: .mint,
                    totals: RecurringCalculator.dueTotals(bills),
                    caption: String(localized: "Due in the next \(Self.upcomingTileWindowDays) days"),
                    hidden: stealth || viewModel.isBalanceHidden
                ) { activeSheet = .upcoming }
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize && !ThemeTokens.largeNumbersOn {
                        HStack(alignment: .top, spacing: ThemeTokens.spaceSM) {
                            if owedFirst { debt; due } else { due; debt }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                        if owedFirst { debt; due } else { due; debt }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var loadFailedRow: some View {
        if viewModel.loadFailed {
            HomeCard {
                HStack(spacing: ThemeTokens.spaceMD) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title3)
                        .foregroundStyle(ThemeTokens.semanticWarning)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "home.loadFailed.title", defaultValue: "Couldn't load the latest data"))
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.textPrimary)
                        Text("home.loadFailed.detail")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                    Spacer()
                    Button(String(localized: "home.loadFailed.retry", defaultValue: "Retry")) {
                        Task { await refreshDashboard() }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    /// S16 — render one configurable Home tile.
    @ViewBuilder
    private func tileView(_ tile: HomeTile) -> some View {
        switch tile {
        case .whatsLeft:
            whatsLeftCard
        case .balance:
            heroCard
            if env.appearance.heroMetric == .spentToday { purchasePreview }
        case .today:
            todayCard
        case .owed:
            owedCard
        case .upcoming:
            upcomingCard
        case .keyMetrics:
            keyMetricsSection
        case .safeToSpend:
            safeToSpendCard
        case .insights:
            // Keep the empty guard so an enabled-but-empty insights tile shows nothing (a card never lies).
            if !viewModel.insights.isEmpty {
                // R2: insights are computed across all accounts; flag that when a single-account scope is
                // selected so the figures don't read as a mismatch with the scoped balance/safe-to-spend.
                InsightCardsView(
                    insights: viewModel.insights,
                    caption: viewModel.scope == .combinedAll ? nil : String(localized: "Across all your accounts")
                )
            }
        case .reviewQueue:
            reviewQueueCard
        }
    }

    // MARK: - Review-queue tile (EASE-004)

    /// Surfaces the count of low-confidence transactions awaiting review — the core "reviewable
    /// low-confidence output" mechanism, previously invisible on Home. Renders nothing when the queue is
    /// empty (a card never lies), and taps through to the full review queue.
    @ViewBuilder
    private var reviewQueueCard: some View {
        if reviewPendingCount > 0 {
            HomeCard {
                Button {
                    activeSheet = .reviewQueue
                } label: {
                    HStack(spacing: ThemeTokens.spaceMD) {
                        Image(systemName: "tray.full")
                            .font(.title3)
                            .foregroundStyle(ThemeTokens.brand)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(reviewPendingCount) to review",
                                 comment: "Home tile: count of low-confidence transactions awaiting review")
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.textPrimary)
                            Text("Check imported transactions the parser wasn't sure about")
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                        Spacer()
                        // RTL-1: `.forward` mirrors under RTL (the app convention — see InsightsView.swift
                        // comment); `.right` never did, so this row's chevron pointed the wrong way in Arabic.
                        Image(systemName: "chevron.forward")
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textTertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(
                    Text("\(reviewPendingCount) to review", comment: "Home tile: count of low-confidence transactions awaiting review") +
                    Text(", ") +
                    Text("Check imported transactions the parser wasn't sure about")
                )
                .buttonStyle(.plain)
            }
        }
    }

    /// EASE-004 — cheap count of the low-confidence review backlog (no row materialization). Best-effort:
    /// leaves the last value on error and skips entirely in the preview/test seam (no repository).
    ///
    /// LP-5 — adds the staged-partial-parse count (design decision A): those never become a `Transaction`
    /// until completed, so the low-confidence query alone would make them invisible on this tile.
    private func loadReviewPendingCount() async {
        guard !isDecoy, let repo = transactionRepository else { return }
        let lowConfidence = (try? await repo.count(query: TransactionQuery(maxConfidenceLevel: Confidence.reviewQueueLevel)))
        guard let lowConfidence else { return }
        reviewPendingCount = lowConfidence + PendingParseStore.load().count
    }

    // MARK: - Pilot info-tile metrics

    /// The scannable "Key metrics" grid: a titled section over `MetricGrid`. Each tile leads with its
    /// number; tapping one opens its bilingual "What is this?" explainer. Renders nothing when there's no
    /// spend to summarise (never an empty card). The tiles carry their own card backgrounds, so the section
    /// is a plain titled stack, mirroring the Insights section.
    /// The tiles shown in the Key-metrics grid. Computed OUTSIDE the ViewBuilder so the list mutation is
    /// legal. Drops the "Total spend" tile when the hero already shows "Spent this month" (the identical
    /// figure), and appends the premium budget-runway tile only when a balance + recent daily average
    /// exist (the VM returns nil otherwise), so it never shows a placeholder.
    private var keyMetricTiles: [MetricTileModel] {
        var tiles = self.tiles.contains(.balance) && env.appearance.heroMetric == .spentThisMonth
            ? viewModel.metricTiles.filter { $0.id != MetricID.totalSpend.rawValue }
            : viewModel.metricTiles
        if let runway = viewModel.budgetRunwayTile {
            tiles.append(runway)
        }
        return tiles
    }

    @ViewBuilder
    private var keyMetricsSection: some View {
        let tiles = keyMetricTiles
        if !tiles.isEmpty {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                Text("Key metrics")
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                MetricGrid(models: tiles) { model in
                    if let mid = MetricID(rawValue: model.id) { activeSheet = .metricExplainer(mid) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Safe-to-spend card (F16)

    /// "Safe to spend" for the rest of the month. Shows a real figure once there's enough history; before
    /// that it shows a calm "not enough data yet" line instead of a misleading number. Renders nothing
    /// when there's no balance to base it on (so the tile never lies).
    @ViewBuilder
    private var safeToSpendCard: some View {
        if let sts = viewModel.safeToSpend {
            HomeCard {
                // Tappable to its bilingual "What is this?" explainer, matching the Key-metric tiles.
                Button {
                    activeSheet = .metricExplainer(.safeToSpend)
                } label: {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                        Text("Safe to spend")
                            .font(ThemeTokens.fontSubheadline)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        if viewModel.safeToSpendHasEnoughData {
                            if sts.plainMinor < 0 {
                                // J2-09 — the plain figure is genuinely negative (spending has outpaced
                                // the balance this month); `billAware`/`plain` floor at 0.000, which used
                                // to render as an ordinary "OMR 0.000" — indistinguishable from "exactly
                                // nothing left" and silently hiding that the pace is actually over budget.
                                Text(String(localized: "home.safeToSpend.overPace.title", defaultValue: "Spending has outpaced your balance"))
                                    .font(ThemeTokens.fontTitle3)
                                    .foregroundStyle(ThemeTokens.selectedDebit)
                                Text(String(localized: "home.safeToSpend.overPace.detail", defaultValue: "At your recent pace there's nothing left to safely spend this month."))
                                    .font(ThemeTokens.fontCaption)
                                    .foregroundStyle(ThemeTokens.textSecondary)
                            } else {
                                CurrencyAmount(sts.billAware, hidden: stealth || viewModel.isBalanceHidden, symbolHeight: 20 * ThemeTokens.amountSymbolScale)
                                    .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle2, stepped: ThemeTokens.fontTitle1))
                                    .foregroundStyle(ThemeTokens.textPrimary)
                                    .monospacedDigit()
                                Text("Estimated for the rest of this month, at your recent pace.")
                                    .font(ThemeTokens.fontCaption)
                                    .foregroundStyle(ThemeTokens.textSecondary)
                            }
                        } else {
                            Text("Track a few more days of spending and your safe-to-spend estimate will appear here.")
                                .font(ThemeTokens.fontCallout)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Shows how this is calculated"))
                if viewModel.safeToSpendHasEnoughData && !viewModel.isBalanceHidden && !isDecoy {
                    DisclosureGroup("home.forecast.details") {
                        LabeledContent("home.forecast.projected", value: sts.projectedRemainingOutflow.displayString())
                        LabeledContent("home.bills.reserved", value: sts.committed.displayString())
                        ForEach(sts.commitments) { bill in
                            VStack(alignment: .leading) {
                                LabeledContent(bill.name, value: bill.amount.displayString())
                                Text(bill.dueDate, style: .date)
                                    .font(ThemeTokens.fontCaption)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        Text("home.forecast.unassigned").font(ThemeTokens.fontCaption)
                    }
                }
            }
        } else if viewModel.balance.totals.count > 1 {
            Text("home.forecast.chooseScope").font(ThemeTokens.fontCallout)
        }
    }

    // MARK: - S4 configurable hero metric

    /// The hero shown in the `.balance` tile slot, chosen by the persisted `AppearanceSettings.heroMetric`.
    /// Default `.balance` preserves today's behavior. `.spentToday` reuses the existing today card; the
    /// two month metrics get the calm single-figure `monthHeroCard`.
    @ViewBuilder
    private var heroCard: some View {
        switch env.appearance.heroMetric {
        case .balance:
            balanceCard
        case .spentToday:
            todaySummary
        case .spentThisMonth:
            monthHeroCard(
                title: String(localized: "Spent this month"),
                totals: viewModel.monthTotals.spent,
                isEmpty: viewModel.monthTotals.spentIsEmpty,
                emptyText: String(localized: "Nothing spent yet this month."),
                primaryColor: ThemeTokens.selectedDebit,
                subtitle: String(localized: "\(viewModel.monthTotals.spentCount) transactions")
            )
        case .netThisMonth:
            monthHeroCard(
                title: String(localized: "Net this month"),
                totals: viewModel.monthTotals.net,
                isEmpty: viewModel.monthTotals.netIsEmpty,
                emptyText: String(localized: "No activity yet this month."),
                primaryColor: netPrimaryColor,
                subtitle: String(localized: "Income minus spending")
            )
        }
    }

    /// A negative net (spent more than earned this month) reads in the debit/expense color; otherwise the
    /// neutral primary. Mirrors `balancePrimaryColor`.
    private var netPrimaryColor: Color {
        (viewModel.monthTotals.net.first?.isNegative ?? false) ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary
    }

    /// Generic calm hero card for a this-month figure (S4). Flat, left-aligned, brand-consistent — same
    /// shell as the other hero cards; respects stealth-balance mode. No tap routing (these are read-only
    /// summaries; the balance/today cards keep their existing routing).
    @ViewBuilder
    private func monthHeroCard(title: String, totals: [Money], isEmpty: Bool, emptyText: String, primaryColor: Color, subtitle: String) -> some View {
        HomeCard {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                Text(title)
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                if isEmpty {
                    Text(emptyText)
                        .font(ThemeTokens.fontTitle3)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    AmountStack(totals: totals, primaryColor: primaryColor, rates: viewModel.rates, hidden: stealth || viewModel.isBalanceHidden)
                    Text(subtitle)
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
        }
    }

    // MARK: - Balance card

    private var balanceCard: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            if viewModel.balance.isEmpty {
                Text("Add an account to see your balance.")
                    .font(ThemeTokens.fontCallout)
            } else {
                Button {
                    onSwitchTab?(.accounts)
                } label: {
                    AmountStack(totals: heroOrderedBalanceTotals, primaryColor: balancePrimaryColor,
                                rates: viewModel.rates, hidden: stealth || viewModel.isBalanceHidden, featured: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Accounts"))
            }
            if viewModel.balanceUncertainty != nil, !viewModel.isBalanceHidden {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        scopeMenu.fixedSize()
                        Spacer()
                        uncertaintyButton.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        scopeMenu
                        uncertaintyButton
                    }
                }
            } else {
                scopeMenu
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var uncertaintyButton: some View {
        Button { activeSheet = .balanceConfirm } label: {
            Label("Does this look right?", systemImage: "questionmark.circle")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textPrimary)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }

    /// J2-02 — the same hero ordering `balanceCard` renders (home-currency first, then largest absolute
    /// balance), so the headline figure and its color always key off the SAME element.
    private var heroOrderedBalanceTotals: [Money] {
        BalanceService.heroOrdered(viewModel.balance.totals)
    }

    /// A negative net (e.g. a credit-card scope showing what's owed) reads in the debit/expense color.
    private var balancePrimaryColor: Color {
        (heroOrderedBalanceTotals.first?.isNegative ?? false) ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary
    }

    private var scopeMenu: some View {
        Menu {
            Button { viewModel.select(.combinedAll) } label: {
                Label("All accounts", systemImage: "square.stack.3d.up.fill")
            }
            if hasActiveCashAccount {
                Button { viewModel.select(.combinedCash) } label: {
                    Label("Cash", systemImage: "dollarsign.circle")
                }
            }
            // H1: exclude cash-type accounts here — they're already represented by the synthetic "Cash"
            // scope above, so listing them again made "Cash" appear twice.
            let individualAccounts = viewModel.accounts.filter { $0.type != .cash }
            if !individualAccounts.isEmpty {
                Divider()
                ForEach(individualAccounts) { account in
                    Button { viewModel.select(.account(account.id)) } label: {
                        Label(account.localizedDisplayName, systemImage: account.type.systemImage)
                    }
                }
            }
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ThemeTokens.spaceXS) {
                    Text("Balance")
                    Text(verbatim: "·")
                    Text(viewModel.scope.displayLabel(accounts: viewModel.accounts))
                    Image(systemName: "chevron.down").font(.caption).accessibilityHidden(true)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text("Balance")
                    HStack {
                        Text(viewModel.scope.displayLabel(accounts: viewModel.accounts))
                        Image(systemName: "chevron.down").font(.caption).accessibilityHidden(true)
                    }
                }
                .multilineTextAlignment(.leading)
            }
            .font(ThemeTokens.fontSubheadline.weight(.medium))
            .foregroundStyle(ThemeTokens.textPrimary)
            .frame(minHeight: 44)
            .accessibilityHint(Text(viewModel.scope.scopeDescription(accounts: viewModel.accounts)))
        }
        .accessibilityIdentifier("home.balanceScope")
    }

    private var hasActiveCashAccount: Bool {
        viewModel.accounts.contains { $0.type == .cash && !$0.isArchived }
    }

    // MARK: - Today card

    private var todayCard: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            todaySummary
            purchasePreview
        }
    }

    private var todaySummary: some View {
        Button {
            onShowToday?()
        } label: {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: ThemeTokens.spaceSM) {
                        Text("Spent today").font(ThemeTokens.fontTitle2)
                        Spacer(minLength: 0)
                        todayValue.fixedSize(horizontal: true, vertical: false)
                        Image(systemName: "chevron.forward").font(.footnote).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Text("Spent today").font(ThemeTokens.fontTitle2)
                        todayValue
                    }
                }
                if viewModel.scope != .combinedAll {
                    Text("Across all your accounts")
                        .font(.footnote).foregroundStyle(ThemeTokens.textSecondary)
                }
                if viewModel.todaySpend.count > 3 && !viewModel.isBalanceHidden {
                    Text(todayCountText).font(.footnote).foregroundStyle(ThemeTokens.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onShowToday == nil)
    }

    @ViewBuilder private var todayValue: some View {
        if viewModel.todaySpend.isEmpty {
            Text("Nothing spent yet today.").font(.callout).foregroundStyle(ThemeTokens.textSecondary)
        } else {
            AmountStack(totals: viewModel.todaySpend.totals, primaryColor: ThemeTokens.textPrimary,
                        rates: viewModel.rates, hidden: stealth || viewModel.isBalanceHidden, compact: true)
        }
    }

    @ViewBuilder private var purchasePreview: some View {
        if !isDecoy && !demoMode && !stealth && !viewModel.isBalanceHidden && !viewModel.purchases.isEmpty {
            HomePurchases(purchases: viewModel.purchases, categories: categories, hidden: env.hiddenAccounts,
                          locks: env.categoryLocks, lock: env.appLock) { id in
                if !env.appLock.isLocked && !isDecoy && !stealth { openedPurchase = id }
            }
        }
    }

    private var todayCountText: String {
        String(localized: "\(viewModel.todaySpend.count) transactions")
    }

    // MARK: - NF-065 "What's left this period" card

    /// A single calm budgeting number = what's left in the active envelope period. Flat brand green, no
    /// gauge/ring/glow (brand: no gauges). Hidden entirely when no period is active, so it never lies or
    /// shows a placeholder. Respects stealth-balance mode like the other hero figures. FREE feature
    /// (envelopes are free); no gating needed.
    @ViewBuilder
    private var whatsLeftCard: some View {
        if let metric = viewModel.whatsLeft {
            HomeCard {
                // Tappable to its bilingual "What is this?" explainer, matching the Key-metric tiles.
                Button {
                    activeSheet = .metricExplainer(.whatsLeft)
                } label: {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                        Text("Left this period")
                            .font(ThemeTokens.fontSubheadline)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        CurrencyAmount(
                            metric.remaining,
                            hidden: stealth || viewModel.isBalanceHidden,
                            symbolHeight: 22 * ThemeTokens.amountSymbolScale
                        )
                        .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle1, stepped: ThemeTokens.fontLargeTitle))
                        .foregroundStyle(metric.isOverBudget ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
                        .monospacedDigit()
                        Text(whatsLeftSubtitle(metric))
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Shows how this is calculated"))
            }
        }
    }

    private func whatsLeftSubtitle(_ metric: WhatsLeftMetric) -> String {
        metric.isOverBudget
            ? String(localized: "Over budget · \(metric.label)")
            : String(localized: "Budget left · \(metric.label)")
    }

    // MARK: - UI-O "What I owe" tile

    /// UI-O — the "What do I owe" Home tile: one home-currency figure (falling back to the largest
    /// per-currency total when nothing is in the home currency, mirroring `primarySpendingTotal`'s same
    /// choice for the balance hero) plus, at most, the soonest-due item's name and due date. No progress
    /// ring, no alarm color — owing money is a fact, not an emergency (design guidance). Reuses the SAME
    /// "What I owe" title `ToolsHubView`'s Debts row already uses, so no new string is needed for the
    /// concept. Renders nothing when there's nothing owed, and is entirely withheld during a decoy/duress
    /// session — see `showsLiveStoreTiles`.
    @ViewBuilder
    private var owedCard: some View {
        if Self.showsLiveStoreTiles(isDecoy: isDecoy) {
            let unsettled = LiabilityCalculator.unsettled(env.liabilityStore.liabilities)
            if !unsettled.isEmpty {
                HomeCard {
                    Button {
                        activeSheet = .owed
                    } label: {
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                            Text("What I owe")
                                .font(ThemeTokens.fontSubheadline)
                                .foregroundStyle(ThemeTokens.textSecondary)
                            AmountStack(totals: LiabilityCalculator.owedTotals(unsettled),
                                        primaryColor: ThemeTokens.textPrimary, rates: viewModel.rates,
                                        hidden: stealth || viewModel.isBalanceHidden)
                            if let next = Self.nextDueLiability(unsettled) {
                                Text("\(next.name) · \(Self.dueSoonText(next.dueDate ?? Date()))")
                                    .font(ThemeTokens.fontCaption)
                                    .foregroundStyle(ThemeTokens.textSecondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// The unsettled liability due soonest among those with a real due date — an undated liability still
    /// counts toward the headline total but never claims the tile's one secondary line (design guidance:
    /// "at most one secondary line").
    private static func nextDueLiability(_ unsettled: [Liability]) -> Liability? {
        unsettled
            .filter { $0.dueDate != nil }
            .sorted { ($0.dueDate!, $0.name) < ($1.dueDate!, $1.name) }
            .first
    }

    /// "Due today" / "Due tomorrow" / "Due in N days" / "Overdue" — the exact cataloged phrasing
    /// `RecurringRowView.dueDescription` already uses, reused here so neither UI-O tile needs a new
    /// localized string for it. UI1-19: anchored to the report calendar (Asia/Muscat), matching every
    /// other "due soon" surface, so a travelling device's timezone can't flip a date's bucket.
    private static func dueSoonText(_ date: Date, now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> String {
        let start = calendar.startOfDay(for: now)
        let due = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: start, to: due).day ?? 0
        switch days {
        case ..<0:  return String(localized: "Overdue")
        case 0:     return String(localized: "Due today")
        case 1:     return String(localized: "Due tomorrow")
        default:    return String(localized: "Due in \(days) days")
        }
    }

    // MARK: - UI-O "Upcoming" tile

    /// Look-ahead window for the Home "Upcoming" tile — deliberately shorter than
    /// `RecurringListView.windowDays` (30): a Home tile is a glance, not a planner.
    private static let upcomingTileWindowDays = 14

    /// UI-O — the "Upcoming" Home tile: the next 2–3 due bills (name, due date, amount) plus their total
    /// due within the window. Recurring INCOME (`.credit`) is excluded — this tile answers "what's about
    /// to leave," matching its "Upcoming bills" title (not a calendar grid, per design guidance). Renders
    /// nothing when nothing is due in the window, and is withheld during a decoy/duress session for the
    /// same reason `owedCard` is — see `showsLiveStoreTiles`.
    @ViewBuilder
    private var upcomingCard: some View {
        if Self.showsLiveStoreTiles(isDecoy: isDecoy) {
            let dueBills = RecurringCalculator.upcoming(env.recurringStore.items, within: Self.upcomingTileWindowDays)
                .filter { $0.direction == .debit }
            if !dueBills.isEmpty {
                let totals = RecurringCalculator.dueTotals(dueBills)
                HomeCard {
                    Button {
                        activeSheet = .upcoming
                    } label: {
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                            Text("Upcoming bills")
                                .font(ThemeTokens.fontSubheadline)
                                .foregroundStyle(ThemeTokens.textSecondary)
                            ForEach(dueBills.prefix(3)) { item in
                                HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceSM) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                            .font(ThemeTokens.fontBodyMedium)
                                            .foregroundStyle(ThemeTokens.textPrimary)
                                            .lineLimit(1)
                                        Text(Self.dueSoonText(item.nextDueDate))
                                            .font(ThemeTokens.fontCaption)
                                            .foregroundStyle(ThemeTokens.textSecondary)
                                    }
                                    Spacer(minLength: ThemeTokens.spaceSM)
                                    // RTL-pinned like every other read-only amount in the app.
                                    Text(item.amount.displayString(showCode: false))
                                        .font(ThemeTokens.fontCaption)
                                        .foregroundStyle(ThemeTokens.textSecondary)
                                        .monospacedDigit()
                                        .environment(\.layoutDirection, .leftToRight)
                                }
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Due in the next \(Self.upcomingTileWindowDays) days")
                                    .font(ThemeTokens.fontCaption)
                                    .foregroundStyle(ThemeTokens.textSecondary)
                                ForEach(totals, id: \.currency.code) { amount in
                                    Text(amount.displayString(showCode: true))
                                        .font(ThemeTokens.fontCaption)
                                        .foregroundStyle(ThemeTokens.textSecondary)
                                        .monospacedDigit()
                                        .environment(\.layoutDirection, .leftToRight)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - SH-014 decoy withholding (UI-O)

    /// Pure + static so `DecoyDataIsolationTests` can pin the rule without constructing the view — mirrors
    /// `SettingsHubView.showsMoreHub(isDecoy:)` exactly. `owedCard`/`upcomingCard` read `LiabilityStore`/
    /// `RecurringStore` directly; neither store has a decoy counterpart (`DecoyScope` has no liability or
    /// recurring variant), so both tiles must be withheld whenever a decoy/duress session is active — the
    /// same rule `RootTabView` already applies to `env.liabilityStore` for `AccountListView`.
    static func showsLiveStoreTiles(isDecoy: Bool) -> Bool { !isDecoy }
}

// MARK: - Building blocks

/// A calm, rounded surface card used for each dashboard section. Full-width, left-aligned.
private struct HomeCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(ThemeTokens.spaceMD)
            .muscatCard()
    }
}

/// A vertical stack of per-currency money amounts: the first reads large (the headline figure), the
/// rest are smaller and muted. Used by both hero cards so single- and multi-currency render uniformly.
private struct AmountStack: View {
    let totals: [Money]
    let primaryColor: Color
    let rates: FXRateBook
    /// v0.10.2 — when true, figures render as a masked placeholder (stealth balance mode).
    var hidden: Bool = false
    var featured = false
    var compact = false

    @ScaledMetric(relativeTo: .largeTitle) private var featuredSize: CGFloat = 40

    private func spokenAmount(_ money: Money) -> Text {
        let value = hidden ? String(localized: "Amount hidden") : money.displayString(showCode: true)
        guard featured else { return Text(verbatim: value) }
        return Text("Balance") + Text(verbatim: ", " + value)
    }

    private var mainFont: Font {
        if featured {
            return .system(size: featuredSize * ThemeTokens.amountSymbolScale, weight: .bold, design: .rounded)
        }
        if compact {
            return ThemeTokens.amountFont(base: ThemeTokens.fontTitle3, stepped: ThemeTokens.fontTitle2)
        }
        return ThemeTokens.amountFont(base: ThemeTokens.fontTitle1, stepped: ThemeTokens.fontLargeTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            let home = HomeCurrency.current()
            let result = BalanceService().homeCurrencyTotal(of: BalanceResult(totals: totals), book: rates, homeCurrency: home)
            let presented = result.isComplete ? [result.converted] : totals
            ForEach(Array(presented.enumerated()), id: \.element.currency.code) { index, money in
                CurrencyAmount(
                    money,
                    hidden: hidden,
                    symbolHeight: (index == 0 ? (featured ? 23 : compact ? 13 : 18) : 13) * ThemeTokens.amountSymbolScale
                )
                    .accessibilityLabel(spokenAmount(money))
                    .font(index == 0
                          ? mainFont
                          : ThemeTokens.amountFont(base: ThemeTokens.fontTitle3, stepped: ThemeTokens.fontTitle2))
                    .foregroundStyle(index == 0 ? primaryColor : ThemeTokens.amountSecondary)
                    .monospacedDigit()
            }
            if !hidden {
                if !result.isComplete {
                    Text("home.fx.incomplete")
                        .font(ThemeTokens.fontCaption)
                } else {
                    ForEach(totals.filter { $0.currency.code != home.code }, id: \.currency.code) { money in
                        if let quote = rates.resolve(base: money.currency.code, quote: home.code) {
                            HStack {
                                Text(verbatim: money.currency.code)
                                Text(quote.rate.source == .manual ? String(localized: "home.fx.manual") : String(localized: "home.fx.refreshed"))
                                Text(quote.observedAsOf, style: .date)
                            }
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - FB1-33 balance confirm sheet

/// "Yes, my real balance is X." Prefilled with the computed figure; on confirm, the parsed amount is
/// written as a user anchor. The amount field uses `Money`'s digit-folding parse (so Arabic-Indic input
/// works) and the decimal pad. Cancel ("Not now") snoozes the prompt.
private struct BalanceConfirmSheet: View {
    let currency: Currency
    let prefill: Money?
    let onConfirm: (Money) -> Void
    let onCancel: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var parsed: Money? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? Money(decimalString: trimmed, currency: currency)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text(currency.code)
                            .font(ThemeTokens.fontCallout)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        TextField("Your real balance", text: $text)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("Confirm your balance")
                } footer: {
                    Text("We saw activity that doesn't add up. Tell us your actual balance and we'll re-anchor from here.")
                }
            }
            .navigationTitle("Does this look right?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") { onCancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Confirm") {
                        if let parsed { onConfirm(parsed); dismiss() }
                    }
                    .disabled(parsed == nil)
                }
            }
            .keyboardDismissToolbar()
            .onAppear {
                if text.isEmpty, let prefill { text = prefill.formatted(showCode: false) }
            }
        }
    }
}

// MARK: - Previews

@MainActor private func sampleHomeViewModel() -> HomeViewModel {
    // SampleData's transactions are all dated 1+ days ago, so add a couple of today's debits to make
    // the "Spent today" card meaningful in the preview.
    let today = Date()
    let todays = [
        Transaction(
            accountId: SampleData.bankMuscatDebitId,
            amount: Money(amountMinor: 1_500, currency: .omr), // OMR 1.500
            direction: .debit,
            date: today,
            merchantName: "Coffee Shop",
            categoryId: SampleData.catFoodId
        ),
        Transaction(
            accountId: SampleData.bankMuscatDebitId,
            amount: Money(amountMinor: 6_750, currency: .omr), // OMR 6.750
            direction: .debit,
            date: today,
            merchantName: "Lulu",
            categoryId: SampleData.catGroceryId
        ),
    ]
    return HomeViewModel(
        fetchAccounts: { SampleData.accounts },
        fetchTransactions: { SampleData.transactions + todays },
        categories: SampleData.categories
    )
}

#Preview("Light") {
    HomeView(viewModel: sampleHomeViewModel())
        .environmentObject(OnboardingState())
        .environmentObject(AppEnvironment.preview())
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    HomeView(viewModel: sampleHomeViewModel())
        .environmentObject(OnboardingState())
        .environmentObject(AppEnvironment.preview())
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    HomeView(viewModel: HomeViewModel(fetchAccounts: { [] }, fetchTransactions: { [] }))
        .environmentObject(OnboardingState())
        .environmentObject(AppEnvironment.preview())
}
