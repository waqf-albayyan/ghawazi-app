// v0.6.0-alpha — Home/dashboard.
// Done-when: Home shows today's spend and the chosen balance scope, live from the store.
// The SwiftUI body can't be tested headlessly, so these cover the view model: the pure today's-spend
// core (debits only, today only, per-currency), the repository-backed load() path (live from the
// store), scope switching, and the scope display labels. In-memory doubles live in ProtocolTests.swift.
import XCTest
import SwiftData
@testable import Ghawazi

@MainActor
final class HomeTests: XCTestCase {

    // MARK: - Fixtures

    private let debitId = UUID(uuidString: "C0000001-0000-0000-0000-000000000001")!
    private let cashId  = UUID(uuidString: "C0000001-0000-0000-0000-000000000002")!
    private let usdId   = UUID(uuidString: "C0000001-0000-0000-0000-000000000003")!

    private var accounts: [Account] {
        [
            Account(id: debitId, name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr),
            Account(id: cashId, name: "Cash Wallet", bankName: nil, type: .cash, currency: .omr),
            Account(id: usdId, name: "USD Card", bankName: "Some Bank", type: .debit, currency: .usd),
        ]
    }

    /// Noon on a fixed day, so "today" vs "yesterday/tomorrow" never sits on a midnight boundary.
    private let noon = Calendar.current.date(
        bySettingHour: 12, minute: 0, second: 0,
        of: Date(timeIntervalSinceReferenceDate: 700_000_000)
    )!
    private func sameDay(_ secondsLater: TimeInterval = 0) -> Date { noon.addingTimeInterval(secondsLater) }
    private func yesterday() -> Date { noon.addingTimeInterval(-86_400) }
    private func tomorrow() -> Date { noon.addingTimeInterval(86_400) }

    private func tx(
        _ accountId: UUID,
        _ minor: Int64,
        _ direction: TransactionDirection,
        currency: Currency = .omr,
        date: Date
    ) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: minor, currency: currency),
            direction: direction,
            date: date
        )
    }

    // MARK: - Pure today's-spend core

    func testTodaySpendSumsTodaysDebitsOnly() {
        let txs = [
            tx(debitId, 1_500, .debit, date: sameDay()),         // counted
            tx(debitId, 6_750, .debit, date: sameDay(3_600)),    // counted (1h later, same day)
            tx(debitId, 450_000, .credit, date: sameDay()),      // credit — income, not spend
            tx(debitId, 9_000, .debit, date: yesterday()),       // a different day
        ]
        let spend = HomeViewModel.todaySpend(transactions: txs, now: noon)
        XCTAssertEqual(spend.count, 2)
        XCTAssertEqual(spend.totals.count, 1)
        XCTAssertEqual(spend.totals.first?.amountMinor, 8_250, "1.500 + 6.750")
        XCTAssertEqual(spend.totals.first?.currency.code, "OMR")
    }

    // MARK: - S4 month aggregates (configurable hero)

    func testMonthTotalsSumsThisMonthOnly() {
        let lastMonth = noon.addingTimeInterval(-40 * 86_400)   // clearly a different month
        let nextMonth = noon.addingTimeInterval(40 * 86_400)
        let txs = [
            tx(debitId, 10_000, .debit, date: noon),                       // spend this month
            tx(debitId, 5_000, .debit, date: noon.addingTimeInterval(86_400)),  // +1 day, same month
            tx(debitId, 50_000, .credit, date: noon),                      // income this month
            tx(debitId, 99_000, .debit, date: lastMonth),                  // other month — excluded
            tx(debitId, 99_000, .debit, date: nextMonth),                  // other month — excluded
        ]
        let m = HomeViewModel.monthTotals(transactions: txs, now: noon)
        XCTAssertEqual(m.spentCount, 2)
        XCTAssertEqual(m.spent.first?.amountMinor, 15_000)
        XCTAssertEqual(m.net.first?.amountMinor, 35_000, "credits 50.000 − debits 15.000")
    }

    func testMonthTotalsExcludesExcludedFromReports() {
        var excluded = tx(debitId, 20_000, .debit, date: noon)
        excluded.excludedFromReports = true
        let m = HomeViewModel.monthTotals(transactions: [tx(debitId, 10_000, .debit, date: noon), excluded], now: noon)
        XCTAssertEqual(m.spentCount, 1)
        XCTAssertEqual(m.spent.first?.amountMinor, 10_000)
    }

    func testMonthTotalsTreatsTransferAsNeutralInNet() {
        // T1: a transfer this month must not move net (or spend) — it's an internal move, not income/spend.
        let txs = [
            tx(debitId, 50_000, .credit, date: noon),
            tx(debitId, 30_000, .transfer, date: noon),   // neutral
            tx(debitId, 10_000, .debit, date: noon),
        ]
        let m = HomeViewModel.monthTotals(transactions: txs, now: noon)
        XCTAssertEqual(m.net.first?.amountMinor, 40_000, "transfer contributes 0; 50.000 − 10.000")
        XCTAssertEqual(m.spentCount, 1, "the transfer is not counted as spend")
        XCTAssertEqual(m.spent.first?.amountMinor, 10_000)
    }

    func testMonthTotalsExcludesTransferCategoryFromNetAndSpend() {
        // B1/F4: an ATM withdrawal's legs carry a transfer CATEGORY but credit/debit directions (so
        // signedAmountMinor is non-zero). They must be excluded from BOTH net and spend, matching
        // Reports/Insights — otherwise the +50 cash leg inflates net/income.
        let transferCat = UUID()
        func catTx(_ minor: Int64, _ direction: TransactionDirection, category: UUID?) -> Transaction {
            Transaction(accountId: debitId, amount: Money(amountMinor: minor, currency: .omr),
                        direction: direction, date: noon, categoryId: category)
        }
        let txs = [
            catTx(450_000, .credit, category: nil),            // salary — real income
            catTx(50_000, .credit, category: transferCat),     // ATM cash leg — transfer category
            catTx(50_000, .debit, category: transferCat),      // ATM bank leg — transfer category
            catTx(10_000, .debit, category: nil),              // real spend
        ]
        let m = HomeViewModel.monthTotals(transactions: txs, now: noon, transferCategoryIds: [transferCat])
        XCTAssertEqual(m.spentCount, 1, "only the real 10.000 debit counts as spend")
        XCTAssertEqual(m.spent.first?.amountMinor, 10_000)
        XCTAssertEqual(m.net.first?.amountMinor, 440_000, "450.000 income − 10.000 spend; transfer legs excluded")
    }

    func testMonthTotalsEmptyWhenNoActivity() {
        let m = HomeViewModel.monthTotals(transactions: [], now: noon)
        XCTAssertTrue(m.spentIsEmpty)
        XCTAssertTrue(m.netIsEmpty)
        XCTAssertEqual(m, .none)
    }

    func testTodaySpendIsEmptyWhenNoDebitsToday() {
        let txs = [
            tx(debitId, 1_000, .credit, date: sameDay()),     // a credit today
            tx(debitId, 2_000, .debit, date: tomorrow()),     // a debit, but not today
        ]
        let spend = HomeViewModel.todaySpend(transactions: txs, now: noon)
        XCTAssertTrue(spend.isEmpty)
        XCTAssertEqual(spend.count, 0)
        XCTAssertEqual(spend, .none)
    }

    /// J2-05 — a declined attempt never moved money, and a transfer-category debit (ATM/CDM leg) is an
    /// internal move, not spend; neither should ever count toward "Spent today" — matching every other
    /// spend surface (`monthTotals`, Reports, Insights).
    func testTodaySpendExcludesDeclinedAndTransferCategoryDebits() {
        let transferCat = UUID()
        func catTx(_ minor: Int64, status: TransactionStatus = .posted, category: UUID? = nil) -> Transaction {
            Transaction(accountId: debitId, amount: Money(amountMinor: minor, currency: .omr),
                        direction: .debit, date: sameDay(), categoryId: category, status: status)
        }
        let txs = [
            catTx(1_500),                                     // counted — ordinary debit today
            catTx(9_000, status: .declined),                   // declined — no money moved, excluded
            catTx(5_000, category: transferCat),               // ATM/transfer-category leg, excluded
        ]
        let spend = HomeViewModel.todaySpend(transactions: txs, now: noon, transferCategoryIds: [transferCat])
        XCTAssertEqual(spend.count, 1)
        XCTAssertEqual(spend.totals.first?.amountMinor, 1_500)
    }

    /// J2-05 — `monthTotals` must also drop `.declined` rows from both spend and net.
    func testMonthTotalsExcludesDeclined() {
        var declined = tx(debitId, 20_000, .debit, date: noon)
        declined.status = .declined
        let txs = [tx(debitId, 10_000, .debit, date: noon), declined]
        let m = HomeViewModel.monthTotals(transactions: txs, now: noon)
        XCTAssertEqual(m.spentCount, 1, "the declined attempt never moved money")
        XCTAssertEqual(m.spent.first?.amountMinor, 10_000)
        XCTAssertEqual(m.net.first?.amountMinor, -10_000)
    }

    func testTodaySpendGroupsByCurrencySortedByCode() {
        let txs = [
            tx(usdId, 5_000, .debit, currency: .usd, date: sameDay()),  // USD 50.00
            tx(debitId, 1_500, .debit, date: sameDay()),                // OMR 1.500
        ]
        let spend = HomeViewModel.todaySpend(transactions: txs, now: noon)
        XCTAssertEqual(spend.count, 2)
        XCTAssertEqual(spend.totals.map(\.currency.code), ["OMR", "USD"], "sorted by code, no implicit FX")
        XCTAssertEqual(spend.totals[0].amountMinor, 1_500)
        XCTAssertEqual(spend.totals[1].amountMinor, 5_000)
    }

    // MARK: - Load path (live from injected sources)

    func testLoadComputesBalanceForDefaultScopeAndTodaySpend() async {
        let txs = [
            tx(debitId, 100_000, .credit, date: yesterday()),   // +100.000 to balance
            tx(debitId, 30_000, .debit, date: yesterday()),     // -30.000 to balance
            tx(cashId, 25_000, .credit, date: yesterday()),     // +25.000 to balance
            tx(debitId, 1_500, .debit, date: sameDay()),        // today's spend
        ]
        let viewModel = HomeViewModel(
            fetchAccounts: { self.accounts },
            fetchTransactions: { txs },
            now: { self.noon }
        )
        XCTAssertFalse(viewModel.hasLoaded)

        await viewModel.load()

        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertEqual(viewModel.scope, .combinedAll, "defaults to the all-accounts scope")
        // combinedAll across all three OMR-balancing accounts: 100.000 - 30.000 - 1.500 (debit today) + 25.000
        XCTAssertEqual(viewModel.balance.amount(in: .omr).amountMinor, 93_500)
        XCTAssertEqual(viewModel.todaySpend.totals.first?.amountMinor, 1_500, "today's debit only")
        XCTAssertEqual(viewModel.todaySpend.count, 1)
    }

    func testSelectScopeRecomputesBalanceFromLoadedData() async {
        let txs = [
            tx(debitId, 100_000, .credit, date: yesterday()),
            tx(cashId, 25_000, .credit, date: yesterday()),
        ]
        let viewModel = HomeViewModel(
            fetchAccounts: { self.accounts },
            fetchTransactions: { txs },
            now: { self.noon }
        )
        await viewModel.load()
        XCTAssertEqual(viewModel.balance.amount(in: .omr).amountMinor, 125_000, "combinedAll")

        viewModel.select(.account(cashId))

        XCTAssertEqual(viewModel.scope, .account(cashId))
        XCTAssertEqual(viewModel.balance.amount(in: .omr).amountMinor, 25_000, "now only the cash account")
        XCTAssertEqual(viewModel.todaySpend.count, 0, "scope change does not touch today's spend")
    }

    func testSelectCombinedCashScope() async {
        let txs = [
            tx(debitId, 100_000, .credit, date: yesterday()),
            tx(cashId, 25_000, .credit, date: yesterday()),
        ]
        let viewModel = HomeViewModel(
            fetchAccounts: { self.accounts },
            fetchTransactions: { txs },
            now: { self.noon }
        )
        await viewModel.load()

        viewModel.select(.combinedCash)
        XCTAssertEqual(viewModel.balance.amount(in: .omr).amountMinor, 25_000, "only cash accounts")
    }

    func testLoadWithNoAccountsLeavesBalanceEmpty() async {
        let viewModel = HomeViewModel(
            fetchAccounts: { [] },
            fetchTransactions: { [] },
            now: { self.noon }
        )
        await viewModel.load()
        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertTrue(viewModel.balance.isEmpty)
        XCTAssertTrue(viewModel.todaySpend.isEmpty)
    }

    // MARK: - Repository-backed (the done-when: live from the store)

    func testRepositoryBackedLoadIsLiveFromTheStore() async throws {
        let container = try makeSharedContainer()
        let accountStore = AccountStore(modelContainer: container)
        let transactionStore = TransactionStore(modelContainer: container)

        // PF-H: isolate the mutation-state + checkpoint files so this test's epoch/storeUUID/checkpoint
        // never collide with another test (or a parallel run) sharing the real on-device defaults.
        let mutationStateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("home-tests-mutation-state-\(UUID().uuidString).json")
        let checkpointURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("home-tests-checkpoint-\(UUID().uuidString).json")
        TransactionStore.mutationStateFileURLOverride = mutationStateURL
        BalanceCheckpointStore.fileURLOverride = checkpointURL
        defer {
            TransactionStore.mutationStateFileURLOverride = nil
            BalanceCheckpointStore.fileURLOverride = nil
            try? FileManager.default.removeItem(at: mutationStateURL)
            try? FileManager.default.removeItem(at: checkpointURL)
        }

        try await accountStore.insert(Account(id: debitId, name: "Current", bankName: "Bank Muscat", type: .debit, currency: .omr))
        // A debit dated *now* must show up as today's spend; a credit lifts the balance.
        try await transactionStore.insert(tx(debitId, 200_000, .credit, date: Date().addingTimeInterval(-3_600)))
        try await transactionStore.insert(tx(debitId, 12_000, .debit, date: Date()))

        let viewModel = HomeViewModel(transactionRepository: transactionStore, accountRepository: accountStore)
        await viewModel.load()

        XCTAssertEqual(viewModel.balance.amount(in: .omr).amountMinor, 188_000, "200.000 - 12.000 live from the store")
        XCTAssertEqual(viewModel.todaySpend.totals.first?.amountMinor, 12_000)
        XCTAssertEqual(viewModel.todaySpend.count, 1)

        // PF-H — the SAME store/data through the checkpoint-enabled path (still OFF by default above) must
        // produce the IDENTICAL balance: first on a cache-miss (falls back to a full recompute that also
        // self-heals the checkpoint), then again on a cache-hit (the fast path, same epoch), and again
        // after a mutation bumps the epoch (must never serve the now-stale cached total).
        let suite = "home-tests-checkpoint-flag-\(UUID().uuidString)"
        let checkpointDefaults = UserDefaults(suiteName: suite)!
        defer { checkpointDefaults.removePersistentDomain(forName: suite) }
        checkpointDefaults.set(true, forKey: "ghawazi.balanceCheckpointEnabled")

        let checkpointViewModel = HomeViewModel(
            transactionRepository: transactionStore, accountRepository: accountStore, defaults: checkpointDefaults
        )
        await checkpointViewModel.load()
        XCTAssertEqual(checkpointViewModel.balance.amount(in: .omr).amountMinor, 188_000,
                       "checkpoint cache-miss fallback matches the full recompute")

        await checkpointViewModel.load()
        XCTAssertEqual(checkpointViewModel.balance.amount(in: .omr).amountMinor, 188_000,
                       "checkpoint cache-hit (unchanged epoch) still agrees")

        try await transactionStore.insert(tx(debitId, 5_000, .debit, date: Date()))
        await checkpointViewModel.load()
        XCTAssertEqual(checkpointViewModel.balance.amount(in: .omr).amountMinor, 183_000,
                       "an epoch bump invalidates the stale checkpoint — never served stale")
    }

    private func makeSharedContainer() throws -> ModelContainer {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: config)
    }

    // MARK: - Scope display labels

    func testScopeDisplayLabels() {
        XCTAssertEqual(BalanceScope.combinedAll.displayLabel(accounts: accounts), LocalizedTestString.string("All accounts"))
        XCTAssertEqual(BalanceScope.combinedCash.displayLabel(accounts: accounts), LocalizedTestString.string("Cash"))
        XCTAssertEqual(BalanceScope.account(cashId).displayLabel(accounts: accounts), "Cash Wallet")
        XCTAssertEqual(BalanceScope.account(UUID()).displayLabel(accounts: accounts), LocalizedTestString.string("Account"), "unknown id falls back")
        XCTAssertEqual(BalanceScope.custom([debitId]).displayLabel(accounts: accounts), LocalizedTestString.string("Custom"))
    }

    // MARK: - Scope descriptions (v0.12.3 — balance must read clearly)

    func testScopeDescriptionsSpellOutWhatTheBalanceCovers() {
        XCTAssertEqual(BalanceScope.combinedAll.scopeDescription(accounts: accounts), LocalizedTestString.string("Across all your accounts"))
        XCTAssertEqual(BalanceScope.combinedCash.scopeDescription(accounts: accounts), LocalizedTestString.string("Cash accounts only"))
        // Bank account names its bank; a cash account (no bank) just names itself.
        XCTAssertEqual(BalanceScope.account(debitId).scopeDescription(accounts: accounts), "Bank Muscat · Bank Muscat Current")
        XCTAssertEqual(BalanceScope.account(cashId).scopeDescription(accounts: accounts), "Cash Wallet")
        XCTAssertEqual(BalanceScope.account(UUID()).scopeDescription(accounts: accounts), LocalizedTestString.string("One account"))
        XCTAssertEqual(BalanceScope.custom([debitId]).scopeDescription(accounts: accounts), LocalizedTestString.string("A custom selection of accounts"))
    }

    // MARK: - B2 key-metric tile trends (period-over-period)

    /// A fixed UTC gregorian calendar (mirrors InsightGeneratorTests) so "this month"/"the same window
    /// last month" is deterministic regardless of the machine's local timezone.
    private var utcCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    func testMetricTilesShowUpTrendWhenSpendRoseVsSamePriorWindow() {
        // "Now" is the 10th of March: the prior comparison window is Feb 1–10 (same elapsed length),
        // not the whole of February — so a doubled spend reads as a clean +100%, not diluted by days
        // that haven't happened yet this month.
        let now = date(2024, 3, 10)
        let txs = [
            tx(debitId, 20_000, .debit, date: date(2024, 3, 5)),   // this month: OMR 20.000
            tx(debitId, 10_000, .debit, date: date(2024, 2, 5)),   // same window last month: OMR 10.000
        ]
        let tiles = HomeViewModel.metricTiles(transactions: txs, now: now, calendar: utcCalendar)

        let totalSpend = tiles.first { $0.id == MetricID.totalSpend.rawValue }
        XCTAssertEqual(totalSpend?.trend?.direction, .up)
        XCTAssertEqual(totalSpend?.trend?.deltaPercent, 100, "20.000 vs 10.000 is a 100% rise")
        XCTAssertEqual(totalSpend?.trend?.higherIsBetter, false, "spend: a rise is unfavorable")

        let dailyAverage = tiles.first { $0.id == MetricID.dailyAverage.rawValue }
        XCTAssertEqual(dailyAverage?.trend?.direction, .up, "2.000/day vs 1.000/day over the same 10-day window")

        let largest = tiles.first { $0.id == MetricID.largestExpense.rawValue }
        XCTAssertEqual(largest?.trend?.direction, .up)

        // Both windows have exactly one transaction — an unchanged count reads as flat, not a fabricated
        // percentage.
        let count = tiles.first { $0.id == MetricID.transactionCount.rawValue }
        XCTAssertEqual(count?.trend?.direction, .flat)
    }

    func testMetricTilesOmitTrendWhenNoPriorPeriodData() {
        let now = date(2024, 3, 10)
        let txs = [tx(debitId, 20_000, .debit, date: date(2024, 3, 5))]   // nothing in February at all
        let tiles = HomeViewModel.metricTiles(transactions: txs, now: now, calendar: utcCalendar)

        XCTAssertFalse(tiles.isEmpty)
        for tile in tiles {
            XCTAssertNil(tile.trend, "\(tile.id) must not fabricate a trend with no prior-period baseline")
        }
    }

    func testMetricTilesEomProjectionComparesAgainstFullPriorMonthNotTheTruncatedWindow() {
        // February has spend both inside AND outside the first-10-days window; eomProjection's baseline
        // must be the WHOLE of February (a completed month), unlike the other tiles' truncated window.
        let now = date(2024, 3, 10)
        let txs = [
            tx(debitId, 20_000, .debit, date: date(2024, 3, 5)),
            tx(debitId, 10_000, .debit, date: date(2024, 2, 5)),    // inside the truncated window
            tx(debitId, 10_000, .debit, date: date(2024, 2, 20)),   // outside it, but inside all of February
        ]
        let tiles = HomeViewModel.metricTiles(transactions: txs, now: now, calendar: utcCalendar)
        let eom = tiles.first { $0.id == MetricID.eomProjection.rawValue }
        // Projection: 20.000 MTD ÷ 10 days elapsed × 31 days in March = 62.000. Against the full February
        // total (20.000) that's +210%; against the truncated 10.000 window it would wrongly read +520%.
        XCTAssertEqual(eom?.trend?.direction, .up)
        XCTAssertEqual(eom?.trend?.deltaPercent, 210, "must compare against the full prior month, not the truncated window")
    }
}

extension HomeTests {
    func testForecastOnlyChargesTheSelectedAccountsBills() async {
        let model = HomeViewModel(scope: .account(debitId), fetchAccounts: { self.accounts },
                                  fetchTransactions: { [self.tx(self.debitId, 100_000, .credit, date: self.yesterday())] },
                                  now: { self.noon })
        await model.load()
        let bills = [cashId, debitId].enumerated().map { index, id in
            RecurringItem(name: "Bill", amount: Money(amountMinor: index == 0 ? 9_000 : 400, currency: .omr),
                          frequency: .monthly, accountId: id, nextDueDate: noon)
        }
        model.updateRecurringItems(bills)
        XCTAssertEqual(model.safeToSpend?.committedMinor, 400)
        model.select(.combinedAll)
        XCTAssertEqual(model.safeToSpend?.committedMinor, 9_400)
    }

    func testFailedRefreshPreservesLastCompleteSnapshot() async {
        var offline = false
        let model = HomeViewModel(fetchAccounts: { self.accounts }, fetchTransactions: {
            if offline { throw CocoaError(.fileReadUnknown) }
            return [self.tx(self.debitId, 2_500, .debit, date: self.noon)]
        }, now: { self.noon })
        await model.load()
        offline = true
        await model.load()
        XCTAssertTrue(model.loadFailed)
        XCTAssertEqual(model.todaySpend.count, 1)
        XCTAssertEqual(model.balance.amount(in: .omr).amountMinor, -2_500)
        offline = false
        await model.load()
        XCTAssertFalse(model.loadFailed)
    }
}
