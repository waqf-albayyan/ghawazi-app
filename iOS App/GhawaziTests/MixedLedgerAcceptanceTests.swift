import XCTest
@testable import Ghawazi

/// Synthetic, fixed Muscat dates. Use real ledger projections and report APIs.
@MainActor
final class MixedLedgerAcceptanceTests: XCTestCase {
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(identifier: "Asia/Muscat")!
        return result
    }

    private func date(_ month: Int, _ day: Int) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12)))
    }

    private func omr(_ minor: Int64) -> Money {
        Money(amountMinor: minor, currency: .omr)
    }

    func testLinkedWithdrawalPurchaseReplayAndDecline() async throws {
        let day = try date(1, 15)
        let bank = Account(name: "Bank", type: .debit, currency: .omr,
                           openingBalance: omr(100_000), openingBalanceAsOf: try date(1, 1))
        let cash = Account(name: "Cash", type: .cash, currency: .omr)
        let accounts = [bank, cash]
        let debitID = UUID(), creditID = UUID()
        let withdrawal = Transaction(id: debitID, accountId: bank.id, amount: omr(20_000),
                                     direction: .debit, date: day, merchantName: "ATM",
                                     excludedFromReports: true, linkedTransferId: creditID)
        let deposit = Transaction(id: creditID, accountId: cash.id, amount: omr(20_000),
                                  direction: .credit, date: day,
                                  excludedFromReports: true, linkedTransferId: debitID)
        let declined = Transaction(accountId: bank.id, amount: omr(7_000), direction: .debit,
                                   date: day, status: .declined)
        let repository = InMemoryTransactionRepository()
        for row in [withdrawal, deposit, declined] { try await repository.insert(row) }

        // Distinct IDs ensure an upsert cannot conceal a duplicate-detector regression.
        var claims = DuplicateLedger()
        var accepted = 0
        for _ in 0..<2 {
            let purchase = Transaction(accountId: cash.id, amount: omr(3_125), direction: .debit, date: day)
            if claims.registerIfNew(rawMessage: "Synthetic cash purchase OMR 3.125") {
                try await repository.insert(purchase)
                accepted += 1
            }
        }
        XCTAssertEqual(accepted, 1)
        let rows = try await repository.fetchAll()
        XCTAssertEqual(rows.count, 4)
        let balances = BalanceService()
        let analytic = rows.map { TransactionDTO(transaction: $0).analyticRow }
        let scopes: [(BalanceScope, Int64)] = [
            (.account(bank.id), 80_000), (.account(cash.id), 16_875), (.combinedAll, 96_875)
        ]
        for (scope, expected) in scopes {
            let full = balances.balance(for: scope, accounts: accounts, transactions: rows)
            let projected = balances.balance(for: scope, accounts: accounts, rows: analytic)
            XCTAssertEqual(full.amount(in: .omr), omr(expected))
            XCTAssertEqual(projected.amount(in: .omr), omr(expected))
        }
        let reports = ReportingService()
        let monthly = reports.report(period: .monthly, currency: .omr, transactions: rows, calendar: calendar)
        XCTAssertEqual(monthly.buckets.map(\.total.amountMinor), [3_125])
        XCTAssertTrue(reports.incomeSourceBreakdown(currency: .omr, transactions: rows).isEmpty)
        let breakdown = reports.accountBreakdown(currency: .omr, transactions: rows,
                                                knownAccountIds: [bank.id, cash.id])
        XCTAssertEqual(breakdown, [AccountSpend(accountId: cash.id, total: omr(3_125), count: 1)])
        let home = HomeViewModel.monthTotals(transactions: rows, now: day, calendar: calendar)
        XCTAssertEqual(home.spent, [omr(3_125)])
        XCTAssertEqual(home.net, [omr(-3_125)])
    }

    func testFebruaryFirstBillCountsOnlyInFebruary() throws {
        let february = try date(2, 1)
        let bill = RecurringItem(name: "Synthetic", amount: omr(5_000), frequency: .monthly,
                                 direction: .debit, nextDueDate: february)
        func commitment(_ day: Date) throws -> Int64 {
            try XCTUnwrap(CashFlowService().safeToSpend(
                currency: .omr, balance: omr(96_875), transactions: [],
                recurringItems: [bill], now: day, calendar: calendar
            )).committedMinor
        }
        XCTAssertEqual(try commitment(date(1, 31)), 0)
        XCTAssertEqual(try commitment(february), 5_000)
    }

    func testLateReportResponseCannotReplaceNewerResult() async throws {
        let day = try date(1, 15)
        let account = UUID()
        let stale = Transaction(accountId: account, amount: omr(7_000), direction: .debit, date: day)
        let current = Transaction(accountId: account, amount: omr(3_125), direction: .debit, date: day)
        // Complete a second read inside the first suspended fetch. No sleeps or scheduling race.
        var calls = 0
        weak var reentrant: ReportsViewModel?
        let model = ReportsViewModel(fetchTransactions: {
            calls += 1
            guard calls == 1 else { return [current] }
            await reentrant?.load()
            return [stale]
        }, calendar: calendar)
        reentrant = model
        await model.load()
        XCTAssertEqual(calls, 2)
        XCTAssertFalse(model.loadFailed)
        XCTAssertEqual(model.report?.total, omr(3_125))
    }
}
