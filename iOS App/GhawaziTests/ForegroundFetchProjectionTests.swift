// PF-I — RootTabView.refreshForeground used to run a second unbounded, full-column `fetchAll()` on top of
// the fetch the account/data screens already do, just to feed the receipt-purge sweep and the widget
// snapshot. It now reads the lightweight PERF-31 analytic-row projection (`fetchAnalyticRows`) instead.
//
// These tests pin the thing that fix must never get wrong: that the projection-based path
// (`BalanceService.balance(rows:)`, `HomeViewModel.todaySpend(rows:)`, `WidgetSnapshotWriter.write(rows:)`)
// produces results IDENTICAL to the pre-existing full-`Transaction` path, across the exact cases the
// projection could plausibly disagree on — a declined attempt, a per-transaction report opt-out, a
// transfer-category leg, and a status value not (yet) a defined `TransactionStatus` case (the NF-050
// pending-hold forward-compat slot). A silent divergence here would misstate the Home-Screen widget's
// balance/today-spend or wipe a still-valid receipt image (the retention sweep's id set).
import XCTest
import SwiftData
@testable import Ghawazi

final class ForegroundFetchProjectionTests: XCTestCase {

    // MARK: - Fixtures

    private let calendar = ReportingService.reportCalendar
    private let now = Date(timeIntervalSince1970: 1_700_000_000)   // fixed, deterministic "today"
    private lazy var yesterday: Date = calendar.date(byAdding: .day, value: -1, to: now)!

    private let omrAccountId = UUID()
    private let usdAccountId = UUID()
    private let transferCategoryId = UUID()

    private var accounts: [Account] {
        [
            Account(id: omrAccountId, name: "Current", bankName: "Bank Muscat", type: .debit, currency: .omr),
            Account(id: usdAccountId, name: "USD Card", bankName: "Some Bank", type: .debit, currency: .usd),
        ]
    }

    private var transferCategoryIds: Set<UUID> { [transferCategoryId] }

    /// A mixed cohort exercising every rule `BalanceService.balance`/`HomeViewModel.todaySpend` apply:
    /// a plain debit/credit, a `.declined` attempt (must never move balance OR spend), a per-transaction
    /// `excludedFromReports` opt-out (still moves balance, never counts as spend), a transfer-category leg
    /// (still moves balance, excluded from spend as a transfer not a purchase), a `.reversed` status row
    /// (a real, non-`.declined` status — must still count), a foreign-currency (USD) leg, and a
    /// yesterday-dated row (must never count as "today").
    private func makeTransactions() -> [Transaction] {
        [
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 500_000, currency: .omr),
                        direction: .credit, date: now),                                    // salary in
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 12_500, currency: .omr),
                        direction: .debit, date: now),                                     // ordinary spend
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 90_000, currency: .omr),
                        direction: .debit, date: now, status: .declined),                  // attempt only
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 8_000, currency: .omr),
                        direction: .debit, date: now, excludedFromReports: true),          // opted out
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 25_000, currency: .omr),
                        direction: .debit, date: now, categoryId: transferCategoryId),     // ATM transfer
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 4_000, currency: .omr),
                        direction: .debit, date: now, status: .reversed),                  // still counts
            Transaction(accountId: usdAccountId, amount: Money(amountMinor: 3_000, currency: .usd),
                        direction: .debit, date: now),                                     // foreign currency
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 6_000, currency: .omr),
                        direction: .debit, date: yesterday),                               // not today
        ]
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: config)
    }

    /// Inserts `makeTransactions()` into a fresh in-memory store and returns both read shapes side by
    /// side, exactly as `RootTabView.refreshForeground` and the pre-fix `fetchAll()` path would see them.
    private func makeStoreAndFetchBothShapes() async throws -> (store: TransactionStore, transactions: [Transaction], rows: [TransactionAnalyticRow]) {
        let container = try makeContainer()
        let store = TransactionStore(modelContainer: container)
        try await store.insert(makeTransactions())
        let transactions = try await store.fetchAll()
        let rows = try await store.fetchAnalyticRows(query: TransactionQuery())
        return (store, transactions, rows)
    }

    // MARK: - The store conforms to the opt-in analytic-projection refinement

    func testTransactionStoreConformsToAnalyticProjectingRepository() async throws {
        // Erase to the same `any TransactionRepository` existential `env.repository` is typed as, so this
        // exercises the identical conditional cast `RootTabView.refreshForeground` performs (rather than a
        // cast from the concrete `TransactionStore` type, which the compiler can prove always succeeds).
        let repository: any TransactionRepository = TransactionStore(modelContainer: try makeContainer())
        XCTAssertNotNil(repository as? any AnalyticProjectingTransactionRepository,
                        "RootTabView's `as?` cast must resolve for the shipped store")
    }

    // MARK: - Id parity (the receipt-purge sweep's actual need)

    func testRowProjectionCarriesTheSameIdsAsTheFullFetch() async throws {
        let (_, transactions, rows) = try await makeStoreAndFetchBothShapes()
        XCTAssertEqual(Set(rows.map(\.id)), Set(transactions.map(\.id)),
                       "purgeExpiredReceipts(ids:) must see exactly the ids fetchAll() would have")
    }

    // MARK: - BalanceService.balance(rows:) parity

    func testBalanceIsIdenticalBetweenTransactionsAndRowProjection() async throws {
        let (_, transactions, rows) = try await makeStoreAndFetchBothShapes()
        let service = BalanceService()

        let fromTransactions = service.balance(for: .combinedAll, accounts: accounts, transactions: transactions)
        let fromRows = service.balance(for: .combinedAll, accounts: accounts, rows: rows)

        XCTAssertEqual(fromTransactions, fromRows)
        // Hand-computed expected: credit 500.000 − ordinary 12.500 − excluded-from-reports 8.000
        // − transfer 25.000 − reversed 4.000 − yesterday's 6.000 = 444.500. Balance has no "today" date
        // filter (unlike todaySpend), so the yesterday-dated row still counts here. The DECLINED 90.000
        // attempt is the only row that must NOT subtract.
        XCTAssertEqual(fromTransactions.amount(in: .omr).amountMinor, 444_500)
        XCTAssertEqual(fromRows.amount(in: .omr).amountMinor, 444_500)
        XCTAssertEqual(fromTransactions.amount(in: .usd).amountMinor, -3_000)
        XCTAssertEqual(fromRows.amount(in: .usd).amountMinor, -3_000)
    }

    func testDeclinedTransactionExclusionMatchesBetweenBothPaths() async throws {
        // Isolate the declined-only effect: a single declined debit must leave the balance at zero on
        // BOTH paths, proving the row projection actually reads `status`, not merely defaulting the same
        // way as the full path by coincidence.
        let container = try makeContainer()
        let store = TransactionStore(modelContainer: container)
        try await store.insert([
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 40_000, currency: .omr),
                        direction: .debit, date: now, status: .declined)
        ])
        let transactions = try await store.fetchAll()
        let rows = try await store.fetchAnalyticRows(query: TransactionQuery())
        let service = BalanceService()

        let fromTransactions = service.balance(for: .combinedAll, accounts: accounts, transactions: transactions)
        let fromRows = service.balance(for: .combinedAll, accounts: accounts, rows: rows)
        XCTAssertEqual(fromTransactions.amount(in: .omr).amountMinor, 0)
        XCTAssertEqual(fromRows.amount(in: .omr).amountMinor, 0)
    }

    // MARK: - HomeViewModel.todaySpend(rows:) parity

    func testTodaySpendIsIdenticalBetweenTransactionsAndRowProjection() async throws {
        let (_, transactions, rows) = try await makeStoreAndFetchBothShapes()

        let fromTransactions = HomeViewModel.todaySpend(
            transactions: transactions, now: now, calendar: calendar, transferCategoryIds: transferCategoryIds)
        let fromRows = HomeViewModel.todaySpend(
            rows: rows, now: now, calendar: calendar, transferCategoryIds: transferCategoryIds)

        XCTAssertEqual(fromTransactions, fromRows)
        // Hand-computed expected "today" OMR spend: ordinary 12.500 + `.reversed` 4.000 (only `.declined`
        // is excluded from spend, so a `.reversed` debit still counts) = 16.500. Declined (90.000),
        // excluded-from-reports (8.000), transfer (25.000), and yesterday's row (6.000) must all be
        // dropped by BOTH paths. The USD debit (3.000) is a separate currency total. `count` is 3 total
        // qualifying debits today: the two OMR rows plus the one USD row.
        XCTAssertEqual(fromTransactions.totals.first { $0.currency.code == "OMR" }?.amountMinor, 16_500)
        XCTAssertEqual(fromRows.totals.first { $0.currency.code == "OMR" }?.amountMinor, 16_500)
        XCTAssertEqual(fromTransactions.totals.first { $0.currency.code == "USD" }?.amountMinor, 3_000)
        XCTAssertEqual(fromRows.totals.first { $0.currency.code == "USD" }?.amountMinor, 3_000)
        XCTAssertEqual(fromTransactions.count, 3)
        XCTAssertEqual(fromRows.count, 3)
    }

    // MARK: - WidgetSnapshotWriter.write(rows:) parity (end-to-end through the App-Group file)

    /// Backup/restore the real widget snapshot file around this test, mirroring
    /// `DecoyDataIsolationTests`'s isolation pattern — this is the one real on-disk artifact these tests
    /// touch.
    private var snapshotBackup: Data?

    override func setUp() {
        super.setUp()
        snapshotBackup = try? Data(contentsOf: WidgetSnapshotStore.fileURL)
    }

    override func tearDown() {
        let url = WidgetSnapshotStore.fileURL
        if let snapshotBackup {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? snapshotBackup.write(to: url)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        super.tearDown()
    }

    func testWidgetSnapshotIsIdenticalBetweenTransactionsAndRowProjection() async throws {
        let (_, transactions, rows) = try await makeStoreAndFetchBothShapes()

        WidgetSnapshotWriter.write(
            scope: .combinedAll, scopeLabel: "All accounts", accounts: accounts,
            transactions: transactions, snapshots: [], isBalanceHidden: false,
            now: now, calendar: calendar, resolvedTier: .free)
        let fromTransactions = WidgetSnapshotStore.read()
        XCTAssertNotNil(fromTransactions)

        WidgetSnapshotStore.removeSnapshotFile()   // force a real re-write, not the PERF-270 unchanged-skip

        WidgetSnapshotWriter.write(
            scope: .combinedAll, scopeLabel: "All accounts", accounts: accounts,
            rows: rows, snapshots: [], isBalanceHidden: false,
            now: now, calendar: calendar, resolvedTier: .free)
        let fromRows = WidgetSnapshotStore.read()
        XCTAssertNotNil(fromRows)

        XCTAssertEqual(fromTransactions?.balance, fromRows?.balance)
        XCTAssertEqual(fromTransactions?.todaySpend, fromRows?.todaySpend)
        XCTAssertEqual(fromTransactions?.todayCount, fromRows?.todayCount)
        XCTAssertEqual(fromTransactions?.scopeLabel, fromRows?.scopeLabel)
        XCTAssertEqual(fromTransactions?.isBalanceHidden, fromRows?.isBalanceHidden)
        XCTAssertEqual(fromTransactions?.tierRaw, fromRows?.tierRaw)
    }

    // MARK: - notifyForeground's replacement: count(query:) matches a manual filter

    func testLowConfidenceCountMatchesManualFilterOverTheFullFetch() async throws {
        let container = try makeContainer()
        let store = TransactionStore(modelContainer: container)
        try await store.insert([
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 1_000, currency: .omr),
                        direction: .debit, date: now, confidence: Confidence(level: .low, score: 0.2)),
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 2_000, currency: .omr),
                        direction: .debit, date: now, confidence: Confidence(level: .low, score: 0.3)),
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 3_000, currency: .omr),
                        direction: .debit, date: now, confidence: Confidence(level: .medium, score: 0.6)),
            Transaction(accountId: omrAccountId, amount: Money(amountMinor: 4_000, currency: .omr),
                        direction: .debit, date: now, confidence: .high),
        ])
        let manualCount = try await store.fetchAll().filter { $0.confidence.level == .low }.count
        let queriedCount = try await store.count(query: TransactionQuery(maxConfidenceLevel: .low))
        XCTAssertEqual(manualCount, 2)
        XCTAssertEqual(queriedCount, manualCount,
                       "RootTabView.notifyForeground's count(query:) must match the old filter-over-fetchAll count")
    }

    // MARK: - Projection-level DTO parity (the two things the fold logic must get exactly right)

    private func makeDTO(statusRaw: String?, excludedFromReports: Bool?, currencyScale: Int?, currencyCode: String) -> TransactionDTO {
        TransactionDTO(
            id: UUID(), accountId: omrAccountId, amountMinor: 10_000, currencyCode: currencyCode,
            currencyScale: currencyScale, directionRaw: TransactionDirection.debit.rawValue, date: now,
            merchantName: nil, categoryId: nil, confidenceLevelRaw: ConfidenceLevel.high.rawValue,
            confidenceScore: 1.0, statusRaw: statusRaw, note: nil, rawMessage: nil,
            excludedFromReports: excludedFromReports, createdAt: now
        )
    }

    /// NF-050 forward-compat: a status raw value that is not (yet) a defined `TransactionStatus` case —
    /// exactly the "pending hold" slot `BalanceService.isPendingHold`'s doc describes — must resolve
    /// IDENTICALLY on the full domain model and the analytic-row projection (both fall back to `.posted`
    /// today), so a future `.pending`/`.authorized` case never makes the two paths disagree.
    func testUnmappedStatusRawResolvesIdenticallyOnDomainModelAndRow() {
        let dto = makeDTO(statusRaw: "authorized", excludedFromReports: false, currencyScale: 3, currencyCode: "OMR")
        XCTAssertEqual(dto.domainModel.status, dto.analyticRow.status)
        XCTAssertEqual(dto.analyticRow.statusRaw, "authorized")
    }

    /// A real, reachable status (`.reversed`) also round-trips identically — not just the fallback case.
    func testReversedStatusRoundTripsIdenticallyOnDomainModelAndRow() {
        let dto = makeDTO(statusRaw: TransactionStatus.reversed.rawValue, excludedFromReports: false,
                          currencyScale: 3, currencyCode: "OMR")
        XCTAssertEqual(dto.domainModel.status, .reversed)
        XCTAssertEqual(dto.analyticRow.status, .reversed)
    }

    /// DOM-14: a legacy row with no persisted scale AND an unknown currency code is excluded from reports
    /// by `domainModel` (scale can't be safely assumed) — the analytic row must fold in the same
    /// exclusion, not just the raw stored flag, or a projection consumer would silently re-admit a
    /// possibly-mis-scaled amount `fetchAll()` would have excluded.
    func testScaleUnrecoverableExclusionFoldsIntoTheRowProjection() {
        let dto = makeDTO(statusRaw: nil, excludedFromReports: false, currencyScale: nil, currencyCode: "ZZZ")
        XCTAssertTrue(dto.domainModel.excludedFromReports, "precondition: the full path excludes an unrecoverable-scale row")
        XCTAssertTrue(dto.analyticRow.excludedFromReports, "the row projection must exclude it too")
    }

    /// The ordinary case: a known currency with a persisted scale is never excluded by the scale check on
    /// either path, so a ROW's `excludedFromReports` reflects only the genuine per-transaction opt-out.
    func testKnownScaleNeverTriggersTheExclusionFold() {
        let dto = makeDTO(statusRaw: nil, excludedFromReports: false, currencyScale: 3, currencyCode: "OMR")
        XCTAssertFalse(dto.domainModel.excludedFromReports)
        XCTAssertFalse(dto.analyticRow.excludedFromReports)
    }
}
