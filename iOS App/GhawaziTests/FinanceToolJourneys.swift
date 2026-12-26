import Foundation
import SwiftData
import XCTest
@testable import Ghawazi

@MainActor
final class FinanceToolJourneys: XCTestCase {
    private let calendar = ReportingService.reportCalendar
    private let account = Account(name: "Fixture", bankName: "Synthetic", type: .debit, currency: .omr)

    private func day(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
    }

    private func money(_ value: Int64) -> Money { Money(amountMinor: value, currency: .omr) }

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "test.finance.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func openContainer() throws -> ModelContainer {
        let url = directory.appendingPathComponent("ledger.store")
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
    }

    private func ledger() async throws -> ModelContainer {
        let root = directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let previous = TransactionStore.mutationStateFileURLOverride
        let checkpoint = BalanceCheckpointStore.fileURLOverride
        let balances = BalanceLedgerStore.fileURLOverride
        TransactionStore.mutationStateFileURLOverride = root.appendingPathComponent("mutation.json")
        BalanceCheckpointStore.fileURLOverride = root.appendingPathComponent("checkpoint.json")
        BalanceLedgerStore.fileURLOverride = root.appendingPathComponent("balances.json")
        addTeardownBlock {
            TransactionStore.mutationStateFileURLOverride = previous
            BalanceCheckpointStore.fileURLOverride = checkpoint
            BalanceLedgerStore.fileURLOverride = balances
            try FileManager.default.removeItem(at: root)
        }
        let container = try openContainer()
        try await AccountStore(modelContainer: container).insert(account)
        return container
    }

    private func reopenedRows() async throws -> [Transaction] {
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ledger.store").path))
        return try await TransactionStore(modelContainer: openContainer()).fetchAll()
    }

    func testDEBT_InstallmentPaymentPostsOnceAndAdvancesSchedule() async throws {
        let defaults = try isolatedDefaults()
        let container = try await ledger()
        let repository = TransactionStore(modelContainer: container)
        var draft = LiabilityDraft(name: "Fixture", type: .installment, totalText: "90",
                                   hasDueDate: true, dueDate: day(3, 31))
        draft.termText = "0"
        XCTAssertFalse(draft.isValid)
        draft.termText = "٩"
        let plan = try draft.makeLiability().get()
        LiabilityStore(defaults: defaults).upsert(plan)
        let store = LiabilityStore(defaults: defaults)
        let saved = try XCTUnwrap(store.liabilities.first)
        XCTAssertEqual(saved.termMonths, 9)
        let schedule = InstallmentScheduleView.schedule(for: saved)
        XCTAssertEqual(schedule.months, 9)
        XCTAssertEqual(schedule.entries.first?.dueDate, day(3, 31))
        XCTAssertEqual(schedule.entries.last?.dueDate, day(11, 30))
        let absent = Account(name: "Absent", bankName: "Synthetic", type: .debit, currency: .omr)
        do {
            try await LogPaymentSheet.record(money(10_000), on: saved, store: store,
                                             repository: repository, account: absent, categories: [])
            XCTFail("Unverified account accepted")
        } catch TransactionStoreError.stalePosting {}
        XCTAssertEqual(store.liabilities.first, saved)
        try await LogPaymentSheet.record(money(10_000), on: saved, store: store,
                                         repository: repository, account: account, categories: [])
        let reopened = try XCTUnwrap(LiabilityStore(defaults: defaults).liabilities.first)
        XCTAssertEqual(reopened.remainingAmount, money(80_000))
        XCTAssertEqual(reopened.dueDate, day(4, 30))
        let remaining = InstallmentScheduleView.schedule(for: reopened)
        XCTAssertEqual(remaining.months, 8)
        XCTAssertEqual(remaining.totalPaid, money(80_000))
        XCTAssertEqual(remaining.entries.first?.dueDate, reopened.dueDate)
        var partial = reopened
        partial.remainingAmount = money(76_000)
        let adjusted = InstallmentScheduleView.schedule(for: partial)
        XCTAssertEqual(adjusted.entries.first?.payment, money(6_000))
        XCTAssertEqual(adjusted.entries.last?.payment, money(10_000))
        do {
            try await LogPaymentSheet.record(money(10_000), on: saved, store: store,
                                             repository: repository, account: account, categories: [])
            XCTFail("Replayed stale confirmation")
        } catch TransactionStoreError.stalePosting {}
        let rows = try await reopenedRows()
        XCTAssertEqual(rows.map(\.accountId), [account.id])
        XCTAssertEqual(rows.map(\.signedAmountMinor), [-10_000])
    }

    func testGOAL_IncomeCapAndRoundUpExcludeTransfersAcrossReload() async throws {
        let defaults = try isolatedDefaults()
        let container = try await ledger()
        let second = Account(name: "Other", bankName: "Synthetic", type: .savings, currency: .omr)
        try await AccountStore(modelContainer: container).insert(second)
        let date = day(5, 4)
        let income = Transaction(accountId: account.id, amount: money(200_000), direction: .credit, date: date)
        let spend = Transaction(accountId: account.id, amount: money(7_125), direction: .debit, date: date)
        var out = Transaction(accountId: account.id, amount: money(35_450), direction: .debit, date: date)
        var incoming = Transaction(accountId: second.id, amount: out.amount, direction: .credit, date: date)
        let repo = TransactionStore(modelContainer: container)
        try await repo.insert([income, spend, out, incoming])
        let originalOut = out, originalIn = incoming
        out.linkedTransferId = incoming.id
        incoming.linkedTransferId = out.id
        try await repo.updatePair(out, incoming, ifUnchangedFrom: originalOut, and: originalIn)
        let budget = Budget(name: "Linked", capMinor: 0, incomePercent: 25)
        XCTAssertTrue(BudgetStore(defaults: defaults).upsert(budget))
        let goals = GoalStore(defaults: defaults)
        let goal = Goal(name: "Reserve", targetMinor: 50_000)
        XCTAssertTrue(goals.upsert(goal))
        let rows = try await reopenedRows()
        let saved = try XCTUnwrap(BudgetStore(defaults: defaults).active.first)
        let engine = BudgetEngine()
        let window = engine.periodWindow(containing: date, reset: saved.reset)
        XCTAssertEqual(engine.periodIncome(in: window, currency: .omr, transactions: rows), money(200_000))
        XCTAssertEqual(engine.cap(for: saved, in: window, transactions: rows), money(50_000))
        XCTAssertEqual(engine.spent(in: window, currency: .omr, transactions: rows), money(7_125))
        XCTAssertEqual(engine.cap(for: saved, in: window, transactions: [spend]), money(0))
        XCTAssertEqual(goals.sweepRoundUps(for: goal.id, transactions: rows)?.savedMinor, 875)
        let reopened = GoalStore(defaults: defaults)
        XCTAssertNil(reopened.sweepRoundUps(for: goal.id, transactions: rows))
        XCTAssertEqual(GoalStore(defaults: defaults).goals.first?.entries.map(\.id), [spend.id])
    }

    private final class DeniedCalendar: CalendarWriting, @unchecked Sendable {
        private(set) var writes = 0
        func requestAccess() async -> Bool { false }
        func upsert(_ plan: CalendarEventPlan) throws { writes += 1 }
    }

    func testBILLS_HijriRollForwardMatchesSubscriptionsAndDeniedCalendar() async throws {
        let defaults = try isolatedDefaults()
        let date = day(1, 5)
        let bill = RecurringItem(name: "Fixture", amount: money(12_000), frequency: .monthly,
                                 nextDueDate: date, hijriRecurrence: .hijriMonthly, createdAt: date)
        let store = RecurringStore(defaults: defaults)
        XCTAssertTrue(store.upsert(bill))
        let expected = try XCTUnwrap(HawlClock.hijriCalendar.date(byAdding: .month, value: 1, to: date))
        XCTAssertNotEqual(expected, day(2, 5))
        XCTAssertEqual(store.markOccurrencePaid(id: bill.id)?.nextDueDate, expected)
        let saved = try XCTUnwrap(RecurringStore(defaults: defaults).item(id: bill.id))
        let interval = DateInterval(start: date.addingTimeInterval(1), end: expected.addingTimeInterval(1))
        XCTAssertEqual(SubscriptionSummaryService.occurrenceDates(of: bill, in: interval, calendar: calendar),
                       [saved.nextDueDate])
        let sources = CalendarSyncSettingsRow.sources(from: [saved])
        XCTAssertEqual(sources.map(\.dueDate), [expected])
        let writer = DeniedCalendar()
        do {
            _ = try await CalendarSyncService(writer: writer).sync(sources: sources, now: date)
            XCTFail("Denied sync reported success")
        } catch CalendarSyncError.accessDenied {}
        XCTAssertEqual(writer.writes, 0)
        XCTAssertEqual(RecurringStore(defaults: defaults).item(id: bill.id), saved)
    }

    func testISLAMIC_BalanceRetryIncludesHoldingsAndPersistsContribution() async throws {
        let defaults = try isolatedDefaults()
        let container = try await ledger()
        let repository = TransactionStore(modelContainer: container)
        try await repository.insert(Transaction(accountId: account.id, amount: money(100_000),
                                                 direction: .credit, date: day(1, 1)))
        let store = IslamicFinanceStore(defaults: defaults)
        let gold = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: .omr)
        XCTAssertTrue(store.setPrice(gold))
        XCTAssertTrue(store.upsertHolding(MetalHolding(metal: .gold, weightMilligrams: 100_000)))
        let read = LedgerReadState<[Currency: Money]>()
        let scope = LedgerReadScope(generation: 1)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let damaged = Data("{".utf8)
        try damaged.write(to: file)
        let reloaded = try openContainer()
        let load: @MainActor () async throws -> [Currency: Money] = {
            let accounts = try await AccountStore(modelContainer: reloaded).fetchAll(includeArchived: false)
            let rows = try await TransactionStore(modelContainer: reloaded).fetchAll()
            let result = BalanceService().balance(for: .combinedAll, accounts: accounts.filter { $0.type != .credit },
                                                  transactions: rows, snapshots: try LedgerReadFiles.balanceSnapshots(
                                                    fileURL: file, defaults: defaults))
            return Dictionary(uniqueKeysWithValues: result.totals.map { ($0.currency, $0) })
        }
        let failed = await read.reload(scope: scope, isEmpty: \.isEmpty, read: load)
        XCTAssertNil(failed)
        XCTAssertEqual(read.phase, .failed)
        XCTAssertNil(read.current)
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        try JSONEncoder().encode(BalanceLedger()).write(to: file, options: .atomic)
        let liquid = await read.reload(scope: scope, isEmpty: \.isEmpty, read: load)
        XCTAssertEqual(read.phase, .ready)
        let cash = try XCTUnwrap(liquid?[.omr])
        XCTAssertEqual(cash, money(100_000))
        let reopened = IslamicFinanceStore(defaults: defaults)
        let calc = ZakatCalculator()
        let metals = calc.metalsValueMinor(holdings: reopened.metalHoldings, prices: reopened.metalPrices, currency: .omr)
        let nisab = try XCTUnwrap(gold.nisabValue(milligrams: 85_000))
        let result = calc.compute(ZakatInput(currency: .omr, cashAndEquivalentsMinor: cash.amountMinor,
                                             metalsValueMinor: metals, nisabValueMinor: nisab.amountMinor))
        XCTAssertEqual(result.netZakatableBase, money(2_600_000))
        XCTAssertEqual(result.zakatDue, money(65_000))
        XCTAssertTrue(reopened.addSadaqah(SadaqahEntry(kind: .zakat, amount: result.zakatDue, date: day(3, 1))))
        let paid = IslamicFinanceStore(defaults: defaults).sadaqah
        XCTAssertEqual(SadaqahService().zakatPaid(entries: paid, currency: .omr), result.zakatDue)
        XCTAssertEqual(paid.map(\.kind), [.zakat])
    }

    func testTRAVEL_ReceiptAndBookedFeeSurviveReloadWithoutRepricing() async throws {
        let defaults = try isolatedDefaults()
        let container = try await ledger()
        let date = day(4, 2)
        let trip = Trip(name: "Fixture", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                        startDate: day(4, 1), endDate: day(4, 4), budgetMinor: 40_000)
        let model = TravelViewModel(defaults: defaults)
        model.saveTrip(trip)
        XCTAssertTrue(model.recordRate(base: "USD", quote: "OMR", decimal: "0.5", asOf: date))
        let receipt = Transaction(accountId: account.id, amount: Money(amountMinor: 12_000, currency: .usd),
                                  direction: .debit, date: date)
        let posted = try XCTUnwrap(receipt.booking(money(46_000), on: account))
        let repo = TransactionStore(modelContainer: container)
        try await repo.insertManual(posted, expectedAccount: account)
        let rows = try await reopenedRows()
        let reopened = TravelViewModel(defaults: defaults)
        reopened.reloadStores()
        let saved = try XCTUnwrap(reopened.trips.all.first)
        reopened.setTransactions(rows, homeCurrencyCode: "OMR")
        let progress = reopened.budgetProgress(for: saved, now: date)
        XCTAssertEqual(progress.spent, receipt.amount)
        XCTAssertEqual(progress.dailyAllowance?.amountMinor, 10_000)
        XCTAssertEqual(progress.remaining?.amountMinor, 28_000)
        XCTAssertFalse(progress.isOverDailyPace)
        let fee = try XCTUnwrap(reopened.feeSummaries(homeCurrency: .omr, now: date).first)
        XCTAssertEqual(fee.foreignTotal, receipt.amount)
        XCTAssertEqual(fee.homeEquivalent, posted.amount)
        XCTAssertEqual(fee.estimatedFee, money(1_380))
        let homeTrip = Trip(name: "Home budget", tripCurrencyCode: "OMR", homeCurrencyCode: "OMR",
                            startDate: trip.startDate, endDate: trip.endDate, budgetMinor: 80_000)
        let home = reopened.budgetProgress(for: homeTrip, now: date)
        XCTAssertEqual(home.dailyAllowance, money(20_000))
        XCTAssertEqual(home.spent, posted.amount)
        XCTAssertTrue(home.isOverDailyPace)
        let foreign = Transaction(accountId: UUID(), amount: Money(amountMinor: 2_000, currency: .usd),
                                  direction: .debit, date: date)
        reopened.setTransactions(rows + [foreign], homeCurrencyCode: "OMR")
        let mixed = try XCTUnwrap(reopened.feeSummaries(homeCurrency: .omr, now: date).first)
        XCTAssertEqual(mixed.homeEquivalent, money(56_000))
        XCTAssertEqual(mixed.estimatedFee, money(1_680))
    }

    func testVAT_BusinessOnlyQuarterAndExpenseCSVReopen() async throws {
        let container = try await ledger()
        let repo = TransactionStore(modelContainer: container)
        let period = try XCTUnwrap(VATFilingPeriod.containing(day(2, 1), timeZone: calendar.timeZone))
        let boundary = calendar.startOfDay(for: day(4, 1))
        func row(_ merchant: String, _ date: Date, business: Bool) -> Transaction {
            Transaction(accountId: account.id, amount: money(105_000), direction: .debit, date: date,
                        merchantName: merchant, isBusiness: business)
        }
        let purchase = row("Fixture expense", boundary.addingTimeInterval(-0.5), business: false)
        var transfer = row("Transfer", day(2, 2), business: true)
        transfer.linkedTransferId = UUID()
        try await repo.insert([purchase, transfer, row("Personal", day(1, 2), business: false),
                               row("Next quarter", boundary, business: true)])
        var draft = TransactionEditDraft(transaction: purchase)
        draft.isBusiness = true
        try await repo.update(try draft.makeTransaction(locale: Locale(identifier: "en_US")).get())
        let rows = try await reopenedRows()
        let report = VATCalculator().makeReturn(for: period, currency: .omr, transactions: rows)
        XCTAssertEqual(report.inputVAT, money(5_000))
        XCTAssertEqual(report.netPurchases, money(100_000))
        let builder = ExpenseReportBuilder()
        let expenses = builder.build(currency: .omr, transactions: rows, in: period.range)
        XCTAssertEqual(expenses.lines.map(\.id), [purchase.id])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(report.csvString.utf8).write(to: file, options: .atomic)
        let boxes = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
        XCTAssertEqual(boxes.count, 6)
        XCTAssertEqual(boxes.last, "5,Net VAT payable,-5.000")
        try Data(builder.csv(expenses).utf8).write(to: file, options: .atomic)
        let csv = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(csv.contains("Fixture expense"))
        XCTAssertFalse(csv.contains("Personal"))
        XCTAssertFalse(csv.contains("Next quarter"))
    }
}
