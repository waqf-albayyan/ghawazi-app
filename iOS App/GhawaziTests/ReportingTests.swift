// v0.6.1-alpha — Time-based reports.
// Done-when: selecting a period renders correct totals/averages natively.
// ReportingService is pure, so these exercise it directly; the SwiftUI body can't be tested
// headlessly, so the view-model tests cover load() and the period/currency selection paths.
// A fixed UTC gregorian calendar keeps week/month bucketing deterministic across machines.
import XCTest
@testable import Ghawazi

final class ReportingServiceTests: XCTestCase {

    private let service = ReportingService()

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    private func tx(_ minor: Int64, _ direction: TransactionDirection, currency: Currency = .omr, category: UUID? = nil, account: UUID = UUID(), on date: Date) -> Transaction {
        Transaction(
            accountId: account,
            amount: Money(amountMinor: minor, currency: currency),
            direction: direction,
            date: date,
            categoryId: category
        )
    }

    // MARK: - Monthly bucketing, zero-fill, totals, average

    func testMonthlyBucketsAreContiguousWithZeroFill() {
        let txs = [
            tx(10_000, .debit, on: date(2026, 1, 15)),   // Jan
            tx(5_000,  .debit, on: date(2026, 1, 20)),   // Jan
            tx(100_000, .credit, on: date(2026, 1, 16)), // credit — income, ignored
            tx(20_000, .debit, on: date(2026, 2, 10)),   // Feb
            // (no March activity → must appear as a zero bucket)
            tx(25_000, .debit, on: date(2026, 4, 5)),    // Apr
            tx(9_999,  .debit, currency: .usd, on: date(2026, 2, 12)), // other currency, ignored
        ]

        let report = service.report(period: .monthly, currency: .omr, transactions: txs, calendar: calendar)

        XCTAssertEqual(report.buckets.count, 4, "Jan, Feb, Mar(zero), Apr")
        XCTAssertEqual(report.buckets.map(\.total.amountMinor), [15_000, 20_000, 0, 25_000])
        XCTAssertEqual(report.total.amountMinor, 60_000, "debits only, OMR only")
        // ACC-27: the average divides by months WITH activity (Jan, Feb, Apr = 3), not by the total
        // bucket count — zero-filled gaps (Mar) are for display contiguity and must not dilute the mean.
        XCTAssertEqual(report.average.amountMinor, 20_000, "60.000 / 3 active months")
        XCTAssertEqual(report.currency.code, "OMR")
    }

    func testBucketsAreChronologicalOldestFirst() {
        let txs = [
            tx(25_000, .debit, on: date(2026, 4, 5)),
            tx(10_000, .debit, on: date(2026, 1, 15)),
            tx(20_000, .debit, on: date(2026, 2, 10)),
        ]
        let report = service.report(period: .monthly, currency: .omr, transactions: txs, calendar: calendar)
        let starts = report.buckets.map(\.start)
        XCTAssertEqual(starts, starts.sorted(), "oldest → newest regardless of input order")
        XCTAssertEqual(
            report.buckets.first?.start,
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)),
            "first bucket starts at the first instant of January"
        )
    }

    // MARK: - Weekly bucketing

    func testWeeklyMergesSameWeek() {
        let day = date(2026, 6, 10)
        let txs = [tx(4_000, .debit, on: day), tx(3_500, .debit, on: day)]
        let report = service.report(period: .weekly, currency: .omr, transactions: txs, calendar: calendar)
        XCTAssertEqual(report.buckets.count, 1)
        XCTAssertEqual(report.total.amountMinor, 7_500)
        XCTAssertEqual(report.average.amountMinor, 7_500)
    }

    func testWeeklySplitsAdjacentWeeks() {
        let txs = [
            tx(10_000, .debit, on: date(2026, 6, 10)),       // one week
            tx(6_000,  .debit, on: date(2026, 6, 17)),       // exactly 7 days later → next week
        ]
        let report = service.report(period: .weekly, currency: .omr, transactions: txs, calendar: calendar)
        XCTAssertEqual(report.buckets.count, 2, "adjacent weeks, no gap")
        XCTAssertEqual(report.total.amountMinor, 16_000)
        XCTAssertEqual(report.average.amountMinor, 8_000)
    }

    // MARK: - Currency discipline (no implicit FX)

    func testReportIsScopedToOneCurrency() {
        let txs = [
            tx(10_000, .debit, on: date(2026, 6, 10)),                 // OMR
            tx(5_000,  .debit, currency: .usd, on: date(2026, 6, 11)), // USD
        ]
        let omr = service.report(period: .monthly, currency: .omr, transactions: txs, calendar: calendar)
        let usd = service.report(period: .monthly, currency: .usd, transactions: txs, calendar: calendar)
        XCTAssertEqual(omr.total.amountMinor, 10_000)
        XCTAssertEqual(usd.total.amountMinor, 5_000)
        XCTAssertEqual(usd.currency.code, "USD")
    }

    func testSpendingCurrenciesAreUniqueAndSorted() {
        let txs = [
            tx(1_000, .debit, currency: .usd, on: date(2026, 6, 1)),
            tx(1_000, .debit, currency: .omr, on: date(2026, 6, 1)),
            tx(1_000, .debit, currency: .omr, on: date(2026, 6, 2)),
            tx(1_000, .credit, currency: .aed, on: date(2026, 6, 2)), // credit, not spending
        ]
        XCTAssertEqual(service.spendingCurrencies(in: txs).map(\.code), ["OMR", "USD"])
    }

    // MARK: - J2-01: dominantSpendingCurrency (volume-ranked, not alphabetical)

    /// The bug this replaces: `spendingCurrencies(in:).first` sorted alphabetically, so ONE small foreign
    /// debit made every key metric compute in that currency while real spending in another vanished.
    func testDominantSpendingCurrencyOneForeignDebitDoesNotHijack() {
        let now = Date()
        let txs = [
            tx(500_000, .debit, currency: .omr, on: now),                 // large real OMR spending
            tx(2_000,   .debit, currency: .aed, on: now.addingTimeInterval(-3600)), // one small AED debit
        ]
        XCTAssertEqual(
            service.dominantSpendingCurrency(in: txs)?.code, "OMR",
            "alphabetically AED < OMR, but OMR has the real volume — it must win"
        )
    }

    func testDominantSpendingCurrencyVolumeWins() {
        let now = Date()
        let txs = [
            tx(10_000, .debit, currency: .usd, on: now),
            tx(50_000, .debit, currency: .aed, on: now.addingTimeInterval(-100)),
        ]
        XCTAssertEqual(service.dominantSpendingCurrency(in: txs)?.code, "AED", "AED has the larger debit volume")
    }

    func testDominantSpendingCurrencyHomeCurrencyTieBreak() {
        let now = Date()
        // `dominantSpendingCurrency` always reads `HomeCurrency.current()` (UserDefaults.standard — its
        // signature takes no `defaults:` override), so the tie-break is exercised by staging that key on
        // `.standard` directly and restoring whatever was there afterward.
        let previousHomeCurrency = UserDefaults.standard.string(forKey: HomeCurrency.defaultsKey)
        defer {
            if let previousHomeCurrency {
                UserDefaults.standard.set(previousHomeCurrency, forKey: HomeCurrency.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: HomeCurrency.defaultsKey)
            }
        }
        UserDefaults.standard.set("USD", forKey: HomeCurrency.defaultsKey)

        // KWD and USD tie in volume; alphabetically KWD < USD, but the home currency (USD) must win.
        let txs = [
            tx(10_000, .debit, currency: .usd, on: now),
            tx(10_000, .debit, currency: Currency(code: "KWD"), on: now.addingTimeInterval(-60)),
        ]
        XCTAssertEqual(service.dominantSpendingCurrency(in: txs)?.code, "USD")
    }

    func testDominantSpendingCurrencyOMRTieBreakWhenHomeCurrencyNotInvolved() {
        let now = Date()
        let previousHomeCurrency = UserDefaults.standard.string(forKey: HomeCurrency.defaultsKey)
        defer {
            if let previousHomeCurrency {
                UserDefaults.standard.set(previousHomeCurrency, forKey: HomeCurrency.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: HomeCurrency.defaultsKey)
            }
        }
        // Home currency is USD, not tied here, so the SECOND tie-break tier (prefer OMR) is what's
        // actually exercised. Alphabetically AED < OMR, so a plain lowest-code rule would wrongly pick AED.
        UserDefaults.standard.set("USD", forKey: HomeCurrency.defaultsKey)
        let txs = [
            tx(10_000, .debit, currency: .omr, on: now),
            tx(10_000, .debit, currency: .aed, on: now.addingTimeInterval(-60)),
        ]
        XCTAssertEqual(service.dominantSpendingCurrency(in: txs)?.code, "OMR")
    }

    func testDominantSpendingCurrencyExcludesDeclinedAndTransfers() {
        let now = Date()
        let transferCategory = UUID()
        let txs = [
            tx(5_000, .debit, currency: .omr, category: transferCategory, on: now),   // ATM — not spending
            Transaction(accountId: UUID(), amount: Money(amountMinor: 9_999_000, currency: .usd),
                       direction: .debit, date: now, status: .declined),              // declined — not spending
            tx(1_000, .debit, currency: .aed, on: now),
        ]
        XCTAssertEqual(
            service.dominantSpendingCurrency(in: txs, transferCategoryIds: [transferCategory])?.code, "AED",
            "the transfer and the declined debit must not count as spend volume"
        )
    }

    func testDominantSpendingCurrencyFallsBackToAllTimeWhenWindowEmpty() {
        let old = date(2020, 1, 1)
        let txs = [tx(20_000, .debit, currency: .aed, on: old)]
        XCTAssertEqual(
            service.dominantSpendingCurrency(in: txs)?.code, "AED",
            "no debits in the trailing 90 days — falls back to all-time volume rather than nil"
        )
    }

    func testDominantSpendingCurrencyNilWithoutAnyDebits() {
        XCTAssertNil(service.dominantSpendingCurrency(in: [tx(1_000, .credit, on: date(2026, 6, 1))]))
    }

    // MARK: - J3-04: weekendWeekdaySplit — transfer exclusion + date-range scoping

    func testWeekendWeekdaySplitExcludesTransferCategoryDebits() {
        let transferCategory = UUID()
        let txs = [
            tx(10_000, .debit, category: nil, on: date(2026, 6, 20)),                // Saturday, weekend
            tx(6_000,  .debit, category: transferCategory, on: date(2026, 6, 20)),   // ATM withdrawal
        ]
        let split = service.weekendWeekdaySplit(
            currency: .omr, transactions: txs, weekendDays: [6, 7],
            transferCategoryIds: [transferCategory]
        )
        XCTAssertEqual(split.weekendTotal.amountMinor, 10_000, "the transfer-category debit is not spending")
    }

    func testWeekendWeekdaySplitScopesToDateRange() {
        let txs = [
            tx(10_000, .debit, on: date(2026, 6, 20)),   // inside range (Saturday, weekend)
            tx(9_000,  .debit, on: date(2026, 8, 1)),    // outside range
        ]
        let range = date(2026, 6, 1)...date(2026, 6, 30)
        let split = service.weekendWeekdaySplit(currency: .omr, transactions: txs, weekendDays: [6, 7], in: range)
        XCTAssertEqual(split.weekendTotal.amountMinor, 10_000, "only the June debit is in range")
    }

    // MARK: - Empty

    func testNoSpendingYieldsEmptyReport() {
        let txs = [tx(100_000, .credit, on: date(2026, 6, 1))] // only income
        let report = service.report(period: .monthly, currency: .omr, transactions: txs, calendar: calendar)
        XCTAssertTrue(report.isEmpty)
        XCTAssertEqual(report.total, .zero(in: .omr))
        XCTAssertEqual(report.average, .zero(in: .omr))
        XCTAssertEqual(report.peakMinor, 0)
    }

    // MARK: - Category breakdown (v0.6.2)

    func testCategoryBreakdownGroupsDebitsByCategoryLargestFirst() {
        let food = UUID()
        let grocery = UUID()
        let txs = [
            tx(10_000, .debit, category: food, on: date(2026, 6, 1)),
            tx(5_000,  .debit, category: food, on: date(2026, 6, 2)),
            tx(20_000, .debit, category: grocery, on: date(2026, 6, 3)),
            tx(3_000,  .debit, category: nil, on: date(2026, 6, 4)),       // uncategorized
            tx(99_000, .credit, category: food, on: date(2026, 6, 1)),     // credit — ignored
            tx(7_000,  .debit, currency: .usd, category: food, on: date(2026, 6, 1)), // other currency — ignored
        ]

        let breakdown = service.categoryBreakdown(currency: .omr, transactions: txs)

        XCTAssertEqual(breakdown.map(\.categoryId), [grocery, food, nil], "largest spend first; uncategorized last")
        XCTAssertEqual(breakdown.map(\.total.amountMinor), [20_000, 15_000, 3_000])
        XCTAssertEqual(breakdown.map(\.count), [1, 2, 1])
        XCTAssertEqual(breakdown.last?.isUncategorized, true)
        XCTAssertEqual(breakdown.first?.total.currency.code, "OMR")
    }

    func testCategoryBreakdownIsEmptyWithoutDebits() {
        let txs = [tx(100_000, .credit, category: UUID(), on: date(2026, 6, 1))]
        XCTAssertTrue(service.categoryBreakdown(currency: .omr, transactions: txs).isEmpty)
    }

    func testCategoryBreakdownPeakIsFirstEntry() {
        let a = UUID(), b = UUID()
        let txs = [
            tx(4_000, .debit, category: a, on: date(2026, 6, 1)),
            tx(9_000, .debit, category: b, on: date(2026, 6, 2)),
        ]
        let breakdown = service.categoryBreakdown(currency: .omr, transactions: txs)
        XCTAssertEqual(breakdown.first?.total.amountMinor, 9_000, "first entry is the peak, used to scale bars")
    }

    // MARK: - B5: Account breakdown ("where does this card's money go")

    func testAccountBreakdownGroupsDebitsByAccountLargestFirst() {
        let bankMuscat = UUID()
        let cashWallet = UUID()
        let txs = [
            tx(10_000, .debit, account: bankMuscat, on: date(2026, 6, 1)),
            tx(5_000,  .debit, account: bankMuscat, on: date(2026, 6, 2)),
            tx(20_000, .debit, account: cashWallet, on: date(2026, 6, 3)),
            tx(99_000, .credit, account: bankMuscat, on: date(2026, 6, 1)),               // credit — ignored
            tx(7_000,  .debit, currency: .usd, account: bankMuscat, on: date(2026, 6, 1)), // other currency — ignored
        ]

        let breakdown = service.accountBreakdown(currency: .omr, transactions: txs, knownAccountIds: [bankMuscat, cashWallet])

        XCTAssertEqual(breakdown.map(\.accountId), [cashWallet, bankMuscat], "largest spend first")
        XCTAssertEqual(breakdown.map(\.total.amountMinor), [20_000, 15_000])
        XCTAssertEqual(breakdown.map(\.count), [1, 2])
        XCTAssertEqual(breakdown.first?.total.currency.code, "OMR")
    }

    func testAccountBreakdownScopesToDateRange() {
        let account = UUID()
        let txs = [
            tx(10_000, .debit, account: account, on: date(2026, 6, 10)),   // inside range
            tx(6_000,  .debit, account: account, on: date(2026, 6, 17)),   // inside range
            tx(9_000,  .debit, account: account, on: date(2026, 8, 1)),    // outside range
        ]
        let range = date(2026, 6, 1)...date(2026, 6, 30)

        let breakdown = service.accountBreakdown(currency: .omr, transactions: txs, in: range, knownAccountIds: [account])

        XCTAssertEqual(breakdown.map(\.total.amountMinor), [16_000], "only the June transactions are in range")
    }

    func testAccountBreakdownExcludesTransferCategoryDebits() {
        let account = UUID()
        let transferCategory = UUID()
        let txs = [
            tx(10_000, .debit, category: nil, account: account, on: date(2026, 6, 1)),
            tx(6_000,  .debit, category: transferCategory, account: account, on: date(2026, 6, 2)), // ATM withdrawal
        ]

        let breakdown = service.accountBreakdown(
            currency: .omr, transactions: txs, transferCategoryIds: [transferCategory], knownAccountIds: [account]
        )

        XCTAssertEqual(breakdown.map(\.total.amountMinor), [10_000], "the transfer-category debit is not spending")
    }

    func testAccountBreakdownCollapsesUnknownAccountsIntoOneUnassignedBucket() {
        let known = UUID()
        let orphanA = UUID()
        let orphanB = UUID()
        let txs = [
            tx(10_000, .debit, account: known, on: date(2026, 6, 1)),
            tx(3_000,  .debit, account: orphanA, on: date(2026, 6, 2)),  // not a known account
            tx(2_000,  .debit, account: orphanB, on: date(2026, 6, 3)),  // a DIFFERENT unknown account
        ]

        let breakdown = service.accountBreakdown(currency: .omr, transactions: txs, knownAccountIds: [known])

        XCTAssertEqual(breakdown.count, 2, "the two orphaned ids collapse into ONE unassigned row, not two")
        XCTAssertEqual(breakdown.map(\.accountId), [known, nil], "known account (10.000) outranks the unassigned bucket (5.000)")
        XCTAssertEqual(breakdown.map(\.total.amountMinor), [10_000, 5_000])
        XCTAssertEqual(breakdown.last?.isUnassigned, true)
        XCTAssertEqual(breakdown.last?.count, 2, "both orphaned debits counted into the one bucket")
    }

    func testAccountBreakdownDefaultKnownAccountsTreatsEveryTransactionAsUnassigned() {
        let txs = [tx(5_000, .debit, on: date(2026, 6, 1))]
        let breakdown = service.accountBreakdown(currency: .omr, transactions: txs)
        XCTAssertEqual(breakdown.map(\.accountId), [nil], "no known-account set means nothing can be distinguished as real")
        XCTAssertEqual(breakdown.first?.isUnassigned, true)
    }

    func testAccountBreakdownIsEmptyWithoutDebits() {
        let txs = [tx(100_000, .credit, on: date(2026, 6, 1))]
        XCTAssertTrue(service.accountBreakdown(currency: .omr, transactions: txs).isEmpty)
    }

    // MARK: - B3: quarterly / yearly (CoarseReportPeriod) bucketing

    func testQuarterlyBucketsGroupThreeMonthsAndZeroFillGaps() {
        let txs = [
            tx(10_000, .debit, on: date(2026, 1, 15)),   // Q1
            tx(5_000,  .debit, on: date(2026, 3, 20)),   // Q1 (same quarter)
            // Q2 has no spend → must appear as a zero bucket.
            tx(20_000, .debit, on: date(2026, 7, 5)),    // Q3
        ]
        let report = service.report(period: .quarterly, currency: .omr, transactions: txs, calendar: calendar)

        XCTAssertEqual(report.buckets.count, 3, "Q1, Q2(zero), Q3")
        XCTAssertEqual(report.buckets.map(\.total.amountMinor), [15_000, 0, 20_000])
        XCTAssertEqual(report.total.amountMinor, 35_000)
        // ACC-27-style: average divides by ACTIVE buckets (Q1, Q3 = 2), not the zero-filled span (3).
        XCTAssertEqual(report.average.amountMinor, 17_500)
        XCTAssertEqual(
            report.buckets.first?.start,
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)),
            "Q1 bucket starts Jan 1"
        )
        XCTAssertEqual(
            report.buckets.last?.start,
            calendar.date(from: DateComponents(year: 2026, month: 7, day: 1)),
            "Q3 bucket starts Jul 1"
        )
    }

    func testYearlyBucketsGroupTwelveMonths() {
        let txs = [
            tx(10_000, .debit, on: date(2025, 3, 1)),
            tx(5_000,  .debit, on: date(2025, 11, 1)),
            tx(8_000,  .debit, on: date(2026, 2, 1)),
        ]
        let report = service.report(period: .yearly, currency: .omr, transactions: txs, calendar: calendar)

        XCTAssertEqual(report.buckets.count, 2, "2025, 2026")
        XCTAssertEqual(report.buckets.map(\.total.amountMinor), [15_000, 8_000])
        XCTAssertEqual(report.total.amountMinor, 23_000)
    }

    func testCoarseReportIsEmptyWithoutDebits() {
        let txs = [tx(100_000, .credit, on: date(2026, 6, 1))]
        let report = service.report(period: .quarterly, currency: .omr, transactions: txs, calendar: calendar)
        XCTAssertTrue(report.isEmpty)
        XCTAssertEqual(report.total, .zero(in: .omr))
        XCTAssertEqual(report.peakMinor, 0)
    }

    func testCoarseReportRespectsCurrencyAndTransfers() {
        let transferCategory = UUID()
        let txs = [
            tx(10_000, .debit, on: date(2026, 1, 10)),
            tx(4_000,  .debit, currency: .usd, on: date(2026, 1, 10)),         // other currency, ignored
            tx(6_000,  .debit, category: transferCategory, on: date(2026, 1, 11)), // transfer, excluded
        ]
        let report = service.report(
            period: .quarterly, currency: .omr, transactions: txs, calendar: calendar,
            transferCategoryIds: [transferCategory]
        )
        XCTAssertEqual(report.total.amountMinor, 10_000, "USD debit and the transfer-category debit are excluded")
    }
}

@MainActor
final class ReportsViewModelTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    private func tx(_ minor: Int64, _ direction: TransactionDirection, currency: Currency = .omr, category: UUID? = nil, account: UUID = UUID(), on date: Date) -> Transaction {
        Transaction(accountId: account, amount: Money(amountMinor: minor, currency: currency), direction: direction, date: date, categoryId: category)
    }

    /// 10.000 (Jun 10) + 6.000 (Jun 17, next week) OMR spend, a big OMR credit (ignored), one USD debit.
    private var fixture: [Transaction] {
        [
            tx(10_000, .debit, on: date(2026, 6, 10)),
            tx(6_000,  .debit, on: date(2026, 6, 17)),
            tx(100_000, .credit, on: date(2026, 6, 10)),
            tx(5_000,  .debit, currency: .usd, on: date(2026, 6, 10)),
        ]
    }

    private func makeViewModel(scope: ReportScope = .monthly) -> ReportsViewModel {
        ReportsViewModel(scope: scope, fetchTransactions: { self.fixture }, calendar: calendar)
    }

    func testLoadComputesMonthlyReportInDefaultCurrency() async {
        let vm = makeViewModel()
        XCTAssertFalse(vm.hasLoaded)

        await vm.load()

        XCTAssertTrue(vm.hasLoaded)
        XCTAssertEqual(vm.scope, .monthly)
        XCTAssertEqual(vm.currency?.code, "OMR", "OMR sorts first and becomes the default")
        XCTAssertEqual(vm.availableCurrencies.map(\.code), ["OMR", "USD"])
        // Both OMR debits fall in June → one monthly bucket of 16.000.
        XCTAssertEqual(vm.report?.buckets.count, 1)
        XCTAssertEqual(vm.report?.total.amountMinor, 16_000)
        XCTAssertEqual(vm.report?.average.amountMinor, 16_000)
        XCTAssertEqual(vm.figures?.total.amountMinor, 16_000, "figures mirrors the TimeReport for weekly/monthly")
    }

    func testSelectScopeRecomputesWithoutRefetch() async {
        let vm = makeViewModel(scope: .monthly)
        await vm.load()

        vm.select(scope: .weekly)
        await vm.waitForReport()

        XCTAssertEqual(vm.scope, .weekly)
        // Jun 10 and Jun 17 are different weeks → two buckets, average halves.
        XCTAssertEqual(vm.report?.buckets.count, 2)
        XCTAssertEqual(vm.report?.total.amountMinor, 16_000)
        XCTAssertEqual(vm.report?.average.amountMinor, 8_000)
    }

    // MARK: - B3: quarterly / yearly / custom range

    func testSelectQuarterlyScopeHasFiguresButNoTimeReport() async {
        let vm = makeViewModel(scope: .monthly)
        await vm.load()

        vm.select(scope: .quarterly)
        await vm.waitForReport()

        XCTAssertEqual(vm.scope, .quarterly)
        XCTAssertNil(vm.report, "no real TimeReport exists for quarterly — AdvancedChartsView's trend chart is skipped")
        XCTAssertEqual(vm.figures?.total.amountMinor, 16_000, "figures still summarizes the OMR spend")
        XCTAssertEqual(vm.figures?.buckets.count, 1, "Jun 10 + Jun 17 fall in the same quarter (Q2)")
    }

    func testSelectYearlyScopeBucketsByCalendarYear() async {
        let vm = makeViewModel(scope: .monthly)
        await vm.load()

        vm.select(scope: .yearly)
        await vm.waitForReport()

        XCTAssertEqual(vm.figures?.buckets.count, 1)
        XCTAssertEqual(vm.figures?.total.amountMinor, 16_000)
    }

    func testCustomRangeOverridesScopeAndScopesBreakdown() async {
        let food = UUID()
        let txs = [
            tx(10_000, .debit, category: food, on: date(2026, 6, 10)),   // inside the custom range
            tx(6_000,  .debit, category: food, on: date(2026, 6, 17)),   // inside the custom range
            tx(9_000,  .debit, category: food, on: date(2026, 8, 1)),    // outside the custom range
        ]
        let vm = ReportsViewModel(scope: .monthly, fetchTransactions: { txs }, calendar: calendar)
        await vm.load()

        vm.selectCustomRange(from: date(2026, 6, 1), to: date(2026, 6, 30))
        await vm.waitForReport()

        XCTAssertNotNil(vm.customRange)
        XCTAssertEqual(vm.figures?.total.amountMinor, 16_000, "only the June transactions are in range")
        XCTAssertEqual(vm.categoryBreakdown.map(\.total.amountMinor), [16_000], "breakdown scoped to the same range (ACC-28)")

        vm.clearCustomRange()
        await vm.waitForReport()
        XCTAssertNil(vm.customRange)
        XCTAssertEqual(vm.figures?.total.amountMinor, 25_000, "back to the full monthly scope (all three debits)")
    }

    func testSelectingScopeExitsCustomRangeMode() async {
        let vm = makeViewModel(scope: .monthly)
        await vm.load()
        vm.selectCustomRange(from: date(2026, 6, 1), to: date(2026, 6, 30))
        await vm.waitForReport()
        XCTAssertNotNil(vm.customRange)

        vm.select(scope: .monthly)
        await vm.waitForReport()

        XCTAssertNil(vm.customRange, "picking a scope from the picker exits custom-range mode")
    }

    func testSelectCurrencyRecomputes() async {
        let vm = makeViewModel()
        await vm.load()

        vm.select(currency: .usd)
        await vm.waitForReport()

        XCTAssertEqual(vm.currency?.code, "USD")
        XCTAssertEqual(vm.report?.total.amountMinor, 5_000, "only the USD debit")
        XCTAssertEqual(vm.report?.buckets.count, 1)
    }

    func testEmptyTransactionsLeaveNoReport() async {
        let vm = ReportsViewModel(fetchTransactions: { [] }, calendar: calendar)
        await vm.load()
        XCTAssertTrue(vm.hasLoaded)
        XCTAssertTrue(vm.availableCurrencies.isEmpty)
        XCTAssertNil(vm.currency)
        XCTAssertNil(vm.report, "no spending currency → no report to show")
    }

    func testRepositoryBackedLoad() async throws {
        let repo = InMemoryTransactionRepository()
        try await repo.insert(tx(12_000, .debit, on: date(2026, 6, 10)))
        try await repo.insert(tx(8_000, .debit, on: date(2026, 6, 11)))

        let vm = ReportsViewModel(repository: repo)   // default .current calendar is fine for a single-month sum
        await vm.load()

        XCTAssertEqual(vm.report?.total.amountMinor, 20_000, "live from the store")
    }

    // MARK: - Category breakdown + drill-down (v0.6.2)

    func testCategoryBreakdownComputedOnLoad() async {
        let food = UUID()
        let grocery = UUID()
        let txs = [
            tx(10_000, .debit, category: food, on: date(2026, 6, 1)),
            tx(20_000, .debit, category: grocery, on: date(2026, 6, 2)),
            tx(3_000,  .debit, category: nil, on: date(2026, 6, 3)),
            tx(500_000, .credit, category: food, on: date(2026, 6, 1)),  // income — excluded
        ]
        let vm = ReportsViewModel(fetchTransactions: { txs }, calendar: calendar)

        await vm.load()

        XCTAssertEqual(vm.categoryBreakdown.map(\.categoryId), [grocery, food, nil])
        XCTAssertEqual(vm.categoryBreakdown.map(\.total.amountMinor), [20_000, 10_000, 3_000])
    }

    /// The done-when: tapping a category filters to its transactions.
    func testTransactionsForCategoryFiltersByCategoryAndCurrency() async {
        let food = UUID()
        let omrFood       = tx(10_000, .debit, category: food, on: date(2026, 6, 1))
        let omrFoodNewer  = tx(2_000,  .debit, category: food, on: date(2026, 6, 5))
        let usdFood       = tx(9_000,  .debit, currency: .usd, category: food, on: date(2026, 6, 1)) // wrong currency
        let omrFoodCredit = tx(4_000,  .credit, category: food, on: date(2026, 6, 1))                // not spend
        let omrGrocery    = tx(1_000,  .debit, category: UUID(), on: date(2026, 6, 1))               // wrong category
        let vm = ReportsViewModel(fetchTransactions: { [omrFood, omrFoodNewer, usdFood, omrFoodCredit, omrGrocery] }, calendar: calendar)

        await vm.load()

        let result = vm.transactions(forCategory: food, currency: .omr)
        XCTAssertEqual(result.map(\.id), [omrFoodNewer.id, omrFood.id], "only OMR food debits, newest first")
    }

    func testTransactionsForUncategorizedReturnsNilCategoryDebits() async {
        let uncategorized = tx(6_000, .debit, category: nil, on: date(2026, 6, 1))
        let categorized   = tx(6_000, .debit, category: UUID(), on: date(2026, 6, 1))
        let vm = ReportsViewModel(fetchTransactions: { [uncategorized, categorized] }, calendar: calendar)

        await vm.load()

        let result = vm.transactions(forCategory: nil, currency: .omr)
        XCTAssertEqual(result.map(\.id), [uncategorized.id])
    }

    // MARK: - B6: money-story link gate

    func testHasSpendingHistoryTrueWhenAnyReportableTransactionExists() async {
        let vm = makeViewModel()
        await vm.load()
        XCTAssertTrue(vm.hasSpendingHistory, "the fixture has OMR spend somewhere in history")
    }

    func testHasSpendingHistoryFalseWithoutAnyTransactions() async {
        let vm = ReportsViewModel(fetchTransactions: { [] }, calendar: calendar)
        await vm.load()
        XCTAssertFalse(vm.hasSpendingHistory)
    }

    // MARK: - B5: Account breakdown wiring + drill-down

    func testAccountBreakdownComputedOnLoad() async {
        let bankMuscat = UUID()
        let cashWallet = UUID()
        let txs = [
            tx(10_000, .debit, account: bankMuscat, on: date(2026, 6, 1)),
            tx(20_000, .debit, account: cashWallet, on: date(2026, 6, 2)),
            tx(500_000, .credit, account: bankMuscat, on: date(2026, 6, 1)),  // income — excluded
        ]
        let accounts = [
            Account(id: bankMuscat, name: "Bank Muscat", type: .credit, currency: .omr),
            Account(id: cashWallet, name: "Wallet", type: .cash, currency: .omr),
        ]
        let vm = ReportsViewModel(fetchTransactions: { txs }, calendar: calendar, accounts: accounts)

        await vm.load()

        XCTAssertEqual(vm.accountBreakdown.map(\.accountId), [cashWallet, bankMuscat], "largest spend first")
        XCTAssertEqual(vm.accountBreakdown.map(\.total.amountMinor), [20_000, 10_000])
        XCTAssertTrue(vm.showAccountBreakdown, "two accounts with spend")
    }

    func testShowAccountBreakdownFalseWithOnlyOneAccountBucket() async {
        let onlyAccount = UUID()
        let txs = [tx(10_000, .debit, account: onlyAccount, on: date(2026, 6, 1))]
        let accounts = [Account(id: onlyAccount, name: "Wallet", type: .cash, currency: .omr)]
        let vm = ReportsViewModel(fetchTransactions: { txs }, calendar: calendar, accounts: accounts)

        await vm.load()

        XCTAssertEqual(vm.accountBreakdown.count, 1)
        XCTAssertFalse(vm.showAccountBreakdown, "a single-account user's own one account tells them nothing")
    }

    func testShowAccountBreakdownFalseWithNoKnownAccounts() async {
        // Every transaction collapses into the SAME unassigned bucket when no accounts are injected —
        // still just one bucket, so the section stays hidden rather than showing one lonely row.
        let vm = makeViewModel()   // fixture has spend, but no accounts passed in
        await vm.load()

        XCTAssertEqual(vm.accountBreakdown.count, 1)
        XCTAssertTrue(vm.accountBreakdown.first?.isUnassigned ?? false)
        XCTAssertFalse(vm.showAccountBreakdown)
    }

    func testAccountBreakdownScopedByCustomRange() async {
        let account = UUID()
        let txs = [
            tx(10_000, .debit, account: account, on: date(2026, 6, 10)),   // inside the custom range
            tx(6_000,  .debit, account: account, on: date(2026, 6, 17)),   // inside the custom range
            tx(9_000,  .debit, account: account, on: date(2026, 8, 1)),    // outside the custom range
        ]
        let vm = ReportsViewModel(
            scope: .monthly, fetchTransactions: { txs }, calendar: calendar,
            accounts: [Account(id: account, name: "Card", type: .credit, currency: .omr)]
        )
        await vm.load()

        vm.selectCustomRange(from: date(2026, 6, 1), to: date(2026, 6, 30))
        await vm.waitForReport()

        XCTAssertEqual(
            vm.accountBreakdown.map(\.total.amountMinor), [16_000],
            "account breakdown scoped to the same range as the category breakdown (ACC-28)"
        )
    }

    /// The done-when for the drill-down: tapping an account shows THAT account's own category
    /// breakdown ("where does the Bank Muscat card's money go"), not the whole ledger's.
    func testCategoryBreakdownForAccountFiltersToThatAccountsOwnCategories() async {
        let bankMuscat = UUID()
        let cashWallet = UUID()
        let food = UUID()
        let fuel = UUID()
        let txs = [
            tx(10_000, .debit, category: food, account: bankMuscat, on: date(2026, 6, 1)),
            tx(4_000,  .debit, category: fuel, account: bankMuscat, on: date(2026, 6, 2)),
            tx(20_000, .debit, category: food, account: cashWallet, on: date(2026, 6, 3)),
        ]
        let accounts = [
            Account(id: bankMuscat, name: "Bank Muscat", type: .credit, currency: .omr),
            Account(id: cashWallet, name: "Wallet", type: .cash, currency: .omr),
        ]
        let vm = ReportsViewModel(fetchTransactions: { txs }, calendar: calendar, accounts: accounts)
        await vm.load()

        let breakdown = vm.categoryBreakdown(forAccount: bankMuscat, currency: .omr)

        XCTAssertEqual(breakdown.map(\.categoryId), [food, fuel], "only Bank Muscat's own spend, largest first")
        XCTAssertEqual(breakdown.map(\.total.amountMinor), [10_000, 4_000])
    }

    func testTransactionsForCategoryAccountFiltersByBothDimensions() async {
        let bankMuscat = UUID()
        let cashWallet = UUID()
        let food = UUID()
        let bankFood = tx(10_000, .debit, category: food, account: bankMuscat, on: date(2026, 6, 1))
        let cashFood = tx(20_000, .debit, category: food, account: cashWallet, on: date(2026, 6, 2))
        let accounts = [
            Account(id: bankMuscat, name: "Bank Muscat", type: .credit, currency: .omr),
            Account(id: cashWallet, name: "Wallet", type: .cash, currency: .omr),
        ]
        let vm = ReportsViewModel(fetchTransactions: { [bankFood, cashFood] }, calendar: calendar, accounts: accounts)
        await vm.load()

        let result = vm.transactions(forCategory: food, currency: .omr, accountId: bankMuscat)

        XCTAssertEqual(result.map(\.id), [bankFood.id], "only Bank Muscat's food debit, not the cash wallet's")
    }

    // MARK: - J3-06: advanced-section aggregations cached on the view model

    func testUpdateAdvancedSettingsComputesWeekendSplitAndPayCycle() async {
        let vm = makeViewModel()
        await vm.load()
        // J3-06: `recomputeAdvanced()` seeds its first pass with `FeatureFlags`' own Gulf-convention
        // default weekend (Fri/Sat) so the very first render — before the view has had a chance to call
        // `updateAdvancedSettings` — is already sensible, not blank. Only `payCycleReport` stays nil
        // because there is no sensible default payday to guess.
        XCTAssertNotNil(vm.weekendSplit, "computed with the default Gulf-convention weekend before the view supplies its own")
        XCTAssertNil(vm.payCycleReport, "no payday configured yet")

        vm.updateAdvancedSettings(weekendDays: [6, 7], payday: 25)
        await vm.waitForReport()

        // Jun 10, 2026 is a Wednesday (weekday) and Jun 17 is a Wednesday too — both weekdays under a
        // Fri/Sat weekend, so the whole 16.000 OMR fixture spend lands in `weekdayTotal`.
        XCTAssertEqual(vm.weekendSplit?.weekdayTotal.amountMinor, 16_000)
        XCTAssertNotNil(vm.payCycleReport, "a payday was supplied")
        // Both cached to the SELECTED currency (OMR, the default): currentSpend is OMR debits only (the
        // fixture's USD debit is excluded); currentFlow additionally includes the OMR credit.
        XCTAssertEqual(vm.currentSpend.count, 2, "the two OMR debits")
        XCTAssertEqual(vm.currentFlow.count, 3, "the two OMR debits + the OMR credit")
    }

    func testUpdateAdvancedSettingsIsANoOpWhenUnchanged() async {
        let vm = makeViewModel()
        await vm.load()
        vm.updateAdvancedSettings(weekendDays: [6, 7], payday: nil)
        await vm.waitForReport()
        let firstSplit = vm.weekendSplit
        vm.updateAdvancedSettings(weekendDays: [6, 7], payday: nil)   // identical settings — no-op
        await vm.waitForReport()
        XCTAssertEqual(vm.weekendSplit, firstSplit)
    }

    // MARK: - J3-07: loadFailed distinguishes a store error from genuinely-empty

    func testLoadFailedSetWhenFetchThrows() async {
        struct FetchError: Error {}
        let vm = ReportsViewModel(fetchTransactions: { throw FetchError() }, calendar: calendar)

        await vm.load()

        XCTAssertTrue(vm.hasLoaded)
        XCTAssertTrue(vm.loadFailed)
    }

    func testLoadFailedClearsOnASuccessfulRetry() async {
        struct FetchError: Error {}
        final class Toggle: @unchecked Sendable { var shouldFail = true }
        let toggle = Toggle()
        let data = fixture
        let vm = ReportsViewModel(fetchTransactions: {
            if toggle.shouldFail { throw FetchError() }
            return data
        }, calendar: calendar)

        await vm.load()
        XCTAssertTrue(vm.loadFailed)

        toggle.shouldFail = false
        await vm.load()
        XCTAssertFalse(vm.loadFailed, "a subsequent successful load clears the failure flag")
        XCTAssertNotNil(vm.report, "the retried load's data now populates the report")
    }
}
