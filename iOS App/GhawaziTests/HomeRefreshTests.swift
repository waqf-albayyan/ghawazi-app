import XCTest

@testable import Ghawazi

@MainActor
final class HomeRefreshTests: XCTestCase {
    func testCancelledRefreshCannotReplaceLastSnapshotOrReportFailure() async throws {
        let suite = "home-refresh.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #if DEBUG
        let previous = BalanceLedgerStore.fileURLOverride
        BalanceLedgerStore.fileURLOverride = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { BalanceLedgerStore.fileURLOverride = previous }
        #else
        guard !FileManager.default.fileExists(atPath: BalanceLedgerStore.defaultFileURL.path) else {
            return XCTFail("Requires an isolated test host without balance anchors")
        }
        #endif
        let account = Account(name: "Fixture", type: .cash, currency: .omr)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let id = UUID()
        var reads = 0
        let model = HomeViewModel(
            fetchAccounts: { [account] },
            fetchTransactions: {
                reads += 1
                if reads == 2 || reads == 3 {
                    withUnsafeCurrentTask { $0?.cancel() }
                    if reads == 3 { throw CancellationError() }
                }
                return [
                    Transaction(
                        id: id, accountId: account.id, amount: Money(amountMinor: Int64(reads), currency: .omr),
                        direction: .debit, date: now, isSampleData: true)
                ]
            }, now: { now }, defaults: defaults)

        await model.load()
        for _ in 0..<2 {
            await Task { await model.load() }.value
            XCTAssertFalse(model.loadFailed)
            XCTAssertEqual(model.balance.amount(in: .omr).amountMinor, -1)
            XCTAssertEqual(model.todaySpend.totals.map(\.amountMinor), [1])
        }
        await model.load()
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(model.balance.amount(in: .omr).amountMinor, -4)
        XCTAssertEqual(model.purchases.map { $0.row.amount.amountMinor }, [4])
    }

    func testSparseHistoryStaysOutOfMonthlyPassesAndRetainsAnchorEvidence() async throws {
        let account = Account(name: "Fixture", type: .cash, currency: .omr)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let old = now.addingTimeInterval(-400 * 86_400)
        let rows = (0..<2048).map { index in
            Transaction(
                accountId: account.id, amount: Money(amountMinor: 100, currency: .omr),
                direction: index.isMultiple(of: 2) ? .credit : .debit,
                date: old.addingTimeInterval(Double(index)), isSampleData: true)
        }
        let declined = Transaction(
            accountId: account.id, amount: Money(amountMinor: 50, currency: .omr),
            direction: .debit, date: now, status: .declined, isSampleData: true)
        let input = try HomeRefreshInputs(
            transactions: rows + [declined], currencies: [account.id: .omr], transferIds: [],
            now: now, calendar: ReportingService.reportCalendar)
        XCTAssertEqual(input.activityIndex, [account.id: 2047])
        XCTAssertEqual(input.window.map(\.id), [rows[1].id])
        XCTAssertEqual(input.insightDebits.map(\.id), [rows[1].id])
        XCTAssertTrue(input.recentDebits.isEmpty)
    }

    func testWindowMatchesFullHistoryAcrossMonthAndCurrencyBoundaries() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Muscat"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 1, hour: 1)))
        let month = try XCTUnwrap(calendar.dateInterval(of: .month, for: now))
        let day = 86_400.0
        let bank = UUID()
        let cash = UUID()
        let transfer = UUID()
        let currencies: [UUID: Currency] = [bank: .omr, cash: .usd]
        func row(
            _ date: Date, _ amount: Int64, _ account: UUID, _ direction: TransactionDirection = .debit,
            status: TransactionStatus = .posted, category: UUID? = nil
        ) -> Transaction {
            Transaction(
                accountId: account, amount: Money(amountMinor: amount, currency: account == bank ? .omr : .usd),
                direction: direction, date: date, categoryId: category, status: status, isSampleData: true)
        }
        let old = now.addingTimeInterval(-400 * day)
        let prior = month.start.addingTimeInterval(-1)
        let common = [
            row(month.end, 9, cash), row(now.addingTimeInterval(-31 * day), 10, cash),
            row(prior, 120, cash), row(month.start, 700, cash), row(now, 17, cash, .credit),
            row(now, 2, cash, status: .reversed), row(now, 55, cash, category: transfer),
            row(now, 800, cash, status: .unpaid), row(now.addingTimeInterval(1), 80, cash),
        ]
        for rows in [
            common, common + [row(old, 10, bank)],
            common + [row(old, 1, bank), row(old, 50_000, bank), row(now, 3, bank)],
        ] {
            let input = try HomeRefreshInputs(
                transactions: rows, currencies: currencies, transferIds: [transfer], now: now, calendar: calendar)
            let full = rows.filter {
                ReportingService.movement($0, transferCategoryIds: [transfer], accountCurrencies: currencies)
                    .contributesToFlow
            }
            func insights(_ transactions: [Transaction]) -> [Insight] {
                InsightGenerator.insights(
                    transactions: transactions, categoryName: { _ in "Fixture" }, now: now, calendar: calendar,
                    transferCategoryIds: [transfer])
            }
            XCTAssertEqual(insights(input.insightDebits), insights(full))
            XCTAssertEqual(
                HomeViewModel.metricTiles(transactions: input.window, now: now, calendar: calendar),
                HomeViewModel.metricTiles(transactions: full, now: now, calendar: calendar))
            XCTAssertEqual(
                HomeViewModel.monthTotals(transactions: input.window, now: now, calendar: calendar),
                HomeViewModel.monthTotals(transactions: full, now: now, calendar: calendar))
            XCTAssertEqual(
                HomeViewModel.todaySpend(transactions: input.window, now: now, calendar: calendar),
                HomeViewModel.todaySpend(transactions: full, now: now, calendar: calendar))
            let recent = full.filter { $0.date >= now.addingTimeInterval(-31 * day) && $0.date <= now }
            XCTAssertEqual(input.recentDebits, recent.filter { $0.direction == .debit })
        }
    }
}
