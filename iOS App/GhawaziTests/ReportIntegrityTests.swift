import XCTest
@testable import Ghawazi

final class ReportIntegrityTests: XCTestCase {
    private let calendar = ReportingService.calendar(forTimeZone: "Asia/Muscat")

    @MainActor
    func testEvidenceIncludesOnlySelectedBookedSpend() async throws {
        let account = Account(name: "Cash", type: .cash, currency: .omr)
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29)))
        let end = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
        let unknown = UUID()
        func entry(_ date: Date, accountId: UUID, category: UUID? = nil, currency: Currency = .omr) -> Transaction {
            Transaction(accountId: accountId, amount: Money(amountMinor: 3125, currency: currency),
                        direction: .debit, date: date, categoryId: category)
        }
        let known = Transaction(accountId: account.id, amount: Money(amountMinor: 3125, currency: .omr),
                                originalAmount: Money(amountMinor: 810, currency: .usd), direction: .debit, date: day)
        let orphan = entry(end.addingTimeInterval(-0.0001), accountId: UUID(), category: unknown)
        var excluded = entry(day, accountId: account.id)
        excluded.excludedFromReports = true
        var declined = entry(day, accountId: account.id)
        declined.status = .declined
        let rows = [known, orphan, excluded, declined, entry(day, accountId: account.id, currency: .usd),
                    entry(end, accountId: account.id), entry(day.addingTimeInterval(-1), accountId: account.id),
                    entry(day, accountId: account.id, category: SampleData.catATMId)]
        let model = ReportsViewModel(fetchTransactions: { rows }, calendar: calendar, accounts: [account])
        await model.load()
        model.selectCustomRange(from: day, to: day)
        await model.waitForReport()
        XCTAssertTrue(model.result.unresolved)
        XCTAssertEqual(model.currentSpend.first(where: { $0.id == known.id })?.originalAmount, known.originalAmount)
        XCTAssertEqual(model.availableCurrencies, [.omr])
        let budget = BudgetEngine(accountCurrencies: [account.id: .omr])
        let period = budget.periodWindow(containing: day, reset: .calendarMonth, calendar: calendar)
        XCTAssertFalse(period.contains(end))
        XCTAssertEqual(budget.spent(in: period, currency: .omr, transactions: [orphan]).amountMinor, 3125)
        XCTAssertEqual(budget.spent(in: period, currency: .usd, transactions: rows).amountMinor, 0)
        XCTAssertEqual(model.figures?.total.amountMinor, 6250)
        XCTAssertEqual(model.transactions(forCategory: nil, currency: .omr).map(\.id), [known.id])
        XCTAssertEqual(model.transactions(forCategory: unknown, currency: .omr, accountId: nil).map(\.id), [orphan.id])
        for account in model.accountBreakdown {
            let grouped = model.categoryBreakdown(forAccount: account.accountId, currency: .omr)
            let rows = grouped.flatMap { model.transactions(forCategory: $0.categoryId, currency: .omr, accountId: account.accountId) }
            XCTAssertEqual(rows.count, account.count)
            XCTAssertEqual(rows.reduce(Int64(0)) { $0 + $1.amount.amountMinor }, account.total.amountMinor)
        }
    }

    func testInternalMovementSurvivesRecategorizationWithoutCreatingSpend() {
        let now = Date()
        let bank = UUID(), wallet = UUID(), counterpart = UUID()
        let debit = Transaction(accountId: bank, amount: Money(amountMinor: 20000, currency: .omr),
                                direction: .debit, date: now, categoryId: UUID(), linkedTransferId: counterpart)
        let credit = Transaction(id: counterpart, accountId: wallet, amount: debit.amount,
                                 direction: .credit, date: now, linkedTransferId: debit.id)
        let purchase = Transaction(accountId: wallet, amount: Money(amountMinor: 3125, currency: .omr),
                                   direction: .debit, date: now)
        let rows = [debit, credit, purchase]
        XCTAssertEqual(100000 + debit.signedAmountMinor, 80000)
        XCTAssertEqual(credit.signedAmountMinor + purchase.signedAmountMinor, 16875)
        XCTAssertEqual(BudgetEngine().spent(in: now...now, currency: .omr, transactions: rows).amountMinor, 3125)
        XCTAssertEqual(BudgetEngine().periodIncome(in: now...now, currency: .omr, transactions: rows).amountMinor, 0)
        XCTAssertEqual(CashFlowService().dailyCashFlow(currency: .omr, transactions: rows).first?.outflow.amountMinor, 3125)
        XCTAssertEqual(ReportingService().categoryBreakdown(currency: .omr, transactions: rows).map(\.count), [1])
    }

    func testMonthEndExcludesNextMidnightAndKeepsLaterOccurrenceOfOverdueBill() throws {
        let end = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 1)))
        let now = end.addingTimeInterval(-3600)
        let bill = RecurringItem(name: "Weekly", amount: Money(amountMinor: 125, currency: .omr),
                                 frequency: .weekly, nextDueDate: end.addingTimeInterval(-7 * 86400 - 1))
        let next = RecurringItem(name: "Next", amount: Money(amountMinor: 900, currency: .omr),
                                 frequency: .monthly, nextDueDate: end)
        let result = try XCTUnwrap(CashFlowService().safeToSpend(currency: .omr,
            balance: Money(amountMinor: 1000, currency: .omr), transactions: [],
            recurringItems: [bill, next], now: now, calendar: calendar))
        XCTAssertEqual(result.committedMinor, 125)
        XCTAssertEqual(result.billAwareMinor, 875)
        XCTAssertEqual(result.commitments.map(\.dueDate), [end.addingTimeInterval(-1)])
    }

    func testPaidCalendarAndLedgerShareTwentyFourReloadedOccurrences() throws {
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 1, day: 31)))
        let account = UUID()
        var ledger = BalanceLedger()
        ledger.userConfirm(accountId: account, balance: Money(amountMinor: 100000, currency: .omr), date: start)
        for zone in ["Asia/Muscat", "America/New_York"] {
            let cal = ReportingService.calendar(forTimeZone: zone)
            let schedules: [HijriRecurrence?] = [.hijriMonthly, .hijriYearly, nil]
            for override in schedules {
                let item = RecurringItem(name: "Bill", amount: Money(amountMinor: 100, currency: .omr),
                    frequency: .monthly, accountId: account, nextDueDate: start.addingTimeInterval(3600),
                    hijriRecurrence: override)
                var paid = try JSONDecoder().decode(RecurringItem.self, from: JSONEncoder().encode(item))
                let expected = (0..<24).map { _ -> Date in
                    defer { paid = paid.advancedToNextOccurrence(calendar: cal) }
                    return paid.nextDueDate
                }
                let days = override == .hijriYearly ? 9000 : 760
                let bills = BillIntelligenceService().billCalendar(items: [item], within: days, from: start, calendar: cal)
                let projected = try XCTUnwrap(ledger.projectedBalance(accountId: account, items: [item], days: days, from: start, calendar: cal))
                XCTAssertEqual(bills.prefix(24).map(\.dueDate), expected)
                XCTAssertEqual(projected.points.prefix(24).map(\.date), expected)
            }
        }
    }

    @MainActor
    func testReversedCompletionAndBurstPublishOnlyLatestEvidence() async throws {
        let day = Date()
        let old = Transaction(accountId: UUID(), amount: Money(amountMinor: 99, currency: .omr),
                              direction: .debit, date: day)
        let fresh = Transaction(accountId: UUID(), amount: Money(amountMinor: 100, currency: .usd),
                                direction: .debit, date: day)
        let started = expectation(description: "First load entered the repository")
        var blocked: CheckedContinuation<[Transaction], Never>?
        let model = ReportsViewModel(fetchTransactions: {
            if blocked == nil {
                return await withCheckedContinuation {
                    blocked = $0
                    started.fulfill()
                }
            }
            return [old, fresh]
        })
        let earlier = Task { await model.load() }
        await fulfillment(of: [started], timeout: 3)
        guard let continuation = blocked else { earlier.cancel(); return }
        await model.load()
        model.select(currency: .usd)
        model.select(scope: .quarterly)
        model.selectCustomRange(from: day, to: day)
        model.updateAdvancedSettings(weekendDays: [1, 7], payday: 20)
        continuation.resume(returning: [old])
        await earlier.value
        await model.waitForReport()
        XCTAssertFalse(model.updating)
        XCTAssertEqual(model.currency, .usd)
        XCTAssertEqual(model.currentSpend.map(\.id), [fresh.id])
        XCTAssertEqual(model.payCycleReport?.total.amountMinor, 100)
        XCTAssertEqual(model.report?.period, .monthly)
        XCTAssertEqual(model.figures?.total, fresh.amount)
        model.select(scope: .weekly)
        model.invalidate()
        await model.waitForReport()
        XCTAssertTrue(model.loadedTransactions.isEmpty)
        XCTAssertNil(model.report)
    }

    @MainActor
    func testFailureDuringRefreshSuppressesPriorReportUntilRetry() async {
        var failing = false
        let row = Transaction(accountId: UUID(), amount: Money(amountMinor: 314, currency: .omr),
                              direction: .debit, date: Date())
        let model = ReportsViewModel(fetchTransactions: {
            if failing { throw CocoaError(.fileReadCorruptFile) }
            return [row]
        })
        await model.load()
        XCTAssertNotNil(model.report)
        failing = true
        await model.load()
        XCTAssertTrue(model.loadFailed)
        XCTAssertNotNil(model.lastSuccess)
        XCTAssertNil(model.report)
        XCTAssertTrue(model.loadedTransactions.isEmpty)
        failing = false
        await model.load()
        XCTAssertEqual(model.report?.total, row.amount)
    }

    @MainActor
    func testIncomeOnlyNativeCoverageAndManualInverseOverride() async throws {
        let now = Date()
        let yen = Currency(code: "JPY", minorUnitScale: 0)
        let aed = Currency(code: "AED")
        let amounts = [Money(amountMinor: 1000, currency: .omr), Money(amountMinor: 100, currency: .usd),
                       Money(amountMinor: 100, currency: yen), Money(amountMinor: 100, currency: aed)]
        let rows = amounts.map { Transaction(accountId: UUID(), amount: $0, direction: .credit, date: now) }
        let manual = ExchangeRate(base: "OMR", quote: "USD", rateMicros: 2_500_000, asOf: now)
        let book = FXRateBook([manual, ExchangeRate(base: "USD", quote: "OMR", rateMicros: 500_000,
            asOf: now.addingTimeInterval(1), source: .refreshed),
            ExchangeRate(base: "JPY", quote: "OMR", rateMicros: 2500, asOf: now)])
        let model = ReportsViewModel(fetchTransactions: { rows }, readContext: { .init(home: .omr, rates: book) })
        await model.load()
        XCTAssertEqual(model.currency, .omr)
        XCTAssertEqual(Set(model.availableCurrencies), Set(amounts.map(\.currency)))
        XCTAssertNil(model.result.spendSummary)
        let summary = try XCTUnwrap(model.result.inflowSummary)
        XCTAssertFalse(summary.home.isComplete)
        XCTAssertEqual(summary.home.unconverted, [amounts[3]])
        XCTAssertEqual(summary.home.converted.amountMinor, 1650)
        XCTAssertEqual(summary.rates.first(where: \.isInverseOnly)?.observedAsOf, now)
        model.select(currency: yen)
        await model.waitForReport()
        XCTAssertEqual(model.currentFlow.map(\.amount), [amounts[2]])
        XCTAssertEqual(model.loadedTransactions.map(\.amount), amounts)
    }

    func testSparseDatesBoundEmptyBucketsAndPreserveBothPurchases() throws {
        let dates = try [1600, 2200].map { year in
            try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: 1, day: 1)))
        }
        let rows = dates.map { Transaction(accountId: UUID(), amount: Money(amountMinor: 500, currency: .omr),
                                           direction: .debit, date: $0) }
        let report = ReportingService().report(period: .weekly, currency: .omr, transactions: rows, calendar: calendar)
        XCTAssertEqual(report.buckets.count, 2)
        XCTAssertEqual(report.total.amountMinor, 1000)
        XCTAssertEqual(CashFlowService().dailyCashFlow(currency: .omr, transactions: rows, calendar: calendar).count, 2)
    }

    func testUnpairingRestoresOnlyExternalFlowAndRefundDoesNotFundBudget() {
        let day = Date()
        var withdrawal = Transaction(accountId: UUID(), amount: Money(amountMinor: 1000, currency: .omr),
                                     direction: .debit, date: day, categoryId: SampleData.catATMId, linkedTransferId: UUID())
        withdrawal.linkedTransferId = nil
        let refund = Transaction(accountId: UUID(), amount: withdrawal.amount, direction: .credit, date: day, status: .reversed)
        let rows = [withdrawal, refund]
        let cashFlow = CashFlowService()
        let series = cashFlow.dailyCashFlow(currency: .omr, transactions: rows)
        XCTAssertEqual(series.first?.inflow, refund.amount)
        XCTAssertEqual(series.first?.outflow.amountMinor, 0)
        XCTAssertEqual(cashFlow.forecastGate(currency: .omr, transactions: rows, now: day).spendDays, 0)
        XCTAssertEqual(BudgetEngine().periodIncome(in: day...day, currency: .omr, transactions: rows).amountMinor, 0)
    }

    func testSparseMerchantBaselineSkipsMissingWindowsWithoutLosingBoundaryRows() throws {
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 30)))
        let rows = try [(-36000, 400), (-60, 100), (-30, 300), (0, 900)].map { days, minor in
            Transaction(accountId: UUID(), amount: Money(amountMinor: Int64(minor), currency: .omr),
                        direction: .debit, date: try XCTUnwrap(calendar.date(byAdding: .day, value: days, to: now)),
                        merchantName: "Coffee")
        }
        let nudges = MerchantInsights().spendNudges(currency: .omr, in: rows, now: now, calendar: calendar)
        XCTAssertEqual(nudges.first?.baseline.amountMinor, 200)
        XCTAssertEqual(nudges.first?.recentTotal.amountMinor, 900)
    }
}
