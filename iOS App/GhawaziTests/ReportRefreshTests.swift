import XCTest
@testable import Ghawazi

final class ReportRefreshTests: XCTestCase {
    func testUnorderedDatesAndExactBucketEndsUseTheConfiguredCalendar() throws {
        let calendar = ReportingService.calendar(forTimeZone: "America/New_York")
        let march = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        for period in [ReportPeriod.weekly, .monthly] {
            let interval = try XCTUnwrap(calendar.dateInterval(of: period.calendarComponent, for: march))
            let dates = [march, interval.start, interval.end, interval.end.addingTimeInterval(-1), interval.end]
            let rows = dates.map {
                Transaction(accountId: UUID(), amount: Money(amountMinor: 10, currency: .omr),
                            direction: .debit, date: $0)
            }
            let report = ReportingService().report(period: period, currency: .omr, transactions: rows, calendar: calendar)
            XCTAssertEqual(report.buckets.map(\.start), [interval.start, interval.end])
            XCTAssertEqual(report.buckets.map(\.total.amountMinor), [30, 20])
        }
    }

    @MainActor
    func testRollingNudgesMatchFreshCalculationsAcrossCutoffsAndClockReversal() async throws {
        let calendar = ReportingService.calendar(forTimeZone: "America/New_York")
        let anchor = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 4, day: 1, hour: 12)))
        var clock = anchor.addingTimeInterval(-1)
        let rows = try [(-75, 100), (-60, 200), (-40, 100), (-30, 500), (-3, 100)].map { day, value in
            Transaction(accountId: UUID(), amount: Money(amountMinor: Int64(value), currency: .omr),
                        direction: .debit, date: try XCTUnwrap(calendar.date(byAdding: .day, value: day, to: anchor)),
                        merchantName: "Coffee")
        }
        let model = ReportsViewModel(fetchTransactions: { rows }, calendar: calendar, now: { clock })
        await model.load()
        XCTAssertFalse(model.spendNudges.isEmpty)
        for seconds in [0.0, 1.0, 2.0, -1.0, 86_400.0] {
            clock = anchor.addingTimeInterval(seconds)
            model.select(scope: model.scope == .monthly ? .weekly : .monthly)
            await model.waitForReport()
            XCTAssertEqual(model.spendNudges, MerchantInsights().spendNudges(
                currency: .omr, in: rows, now: clock, calendar: calendar))
            XCTAssertEqual(model.cashFlowProjection, CashFlowService().monthEndProjection(
                currency: .omr, transactions: rows, now: clock, calendar: calendar))
        }
    }

    @MainActor
    func testRebucketingSharesEvidenceAndRefreshesClockSensitiveValues() async throws {
        let calendar = ReportingService.calendar(forTimeZone: "Asia/Muscat")
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 14, hour: 12)))
        var clock = noon
        let account = Account(name: "Cash", type: .cash, currency: .omr)
        let category = UUID()
        func purchase(_ day: Int, _ amount: Int64, seconds: Double = 0) throws -> Transaction {
            let date = try XCTUnwrap(calendar.date(byAdding: .day, value: day, to: noon))
            return Transaction(accountId: account.id, amount: Money(amountMinor: amount, currency: .omr),
                               direction: .debit, date: date.addingTimeInterval(seconds),
                               merchantName: "Coffee", categoryId: category)
        }
        let spend = try [purchase(0, 500, seconds: 2), purchase(-40, 100), purchase(-70, 100)]
        let foreign = Transaction(accountId: UUID(), amount: Money(amountMinor: 100, currency: .usd),
                                  direction: .credit, date: noon)
        let book = FXRateBook([ExchangeRate(base: "OMR", quote: "USD", rateMicros: 2_500_000, asOf: noon)])
        let model = ReportsViewModel(fetchTransactions: { [spend[2], foreign, spend[0], spend[1]] },
                                     calendar: calendar, now: { clock }, accounts: [account],
                                     readContext: { .init(home: .omr, rates: book) })
        await model.load()
        let initial = model.result
        XCTAssertEqual(initial.currentSpend, spend)
        XCTAssertTrue(initial.spendNudges.isEmpty)
        XCTAssertEqual(initial.cashFlowProjection?.actualNetMinor, 0)

        for scope in [ReportScope.weekly, .quarterly, .yearly, .monthly] {
            clock = clock.addingTimeInterval(1)
            model.select(scope: scope)
            await model.waitForReport()
            // Both arrays remain alive. A rebuilt sorted ledger cannot share the original buffer.
            let rows = model.transactions(forCategory: category, currency: .omr, accountId: account.id)
            let original = try XCTUnwrap(initial.accountCategoryTransactions[account.id]?[category])
            original.withUnsafeBufferPointer { before in
                rows.withUnsafeBufferPointer { after in
                    XCTAssertTrue(before.baseAddress == after.baseAddress, "Period changes rebuilt drill-down rows")
                }
            }
            XCTAssertEqual(rows, spend)
            let expectedPeriod: ReportPeriod? = scope == .weekly ? .weekly : scope == .monthly ? .monthly : nil
            XCTAssertEqual(model.report?.period, expectedPeriod)
            XCTAssertEqual(model.figures?.total.amountMinor, 700)
            XCTAssertEqual(model.result.inflowSummary?.rates.first?.rate.asOf, clock)
            XCTAssertEqual(model.cashFlowProjection?.actualNetMinor, clock < spend[0].date ? 0 : -500)
            XCTAssertEqual(model.spendNudges, MerchantInsights().spendNudges(
                currency: .omr, in: spend, now: clock, calendar: calendar))
        }
        XCTAssertEqual(model.spendNudges.first?.recentTotal.amountMinor, 500)
    }

    @MainActor
    func testRebucketingAfterRangeSettingsAndReloadUsesOnlyLatestRows() async throws {
        let calendar = ReportingService.calendar(forTimeZone: "America/New_York")
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let next = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
        let rows = [day, next].map {
            Transaction(accountId: UUID(), amount: Money(amountMinor: 250, currency: .omr),
                        direction: .debit, date: $0)
        }
        var ledger = rows
        let model = ReportsViewModel(fetchTransactions: { ledger }, calendar: calendar, now: { next })
        await model.load()
        model.selectCustomRange(from: day, to: day)
        await model.waitForReport()
        XCTAssertEqual(model.currentSpend, [rows[0]])
        model.updateAdvancedSettings(weekendDays: [1], payday: 15)
        model.select(scope: .weekly)
        await model.waitForReport()
        XCTAssertEqual(model.currentSpend, Array(rows.reversed()))
        XCTAssertEqual(model.payCycleReport?.total.amountMinor, 500)
        XCTAssertEqual(model.report, ReportingService().report(
            period: .weekly, currency: .omr, transactions: rows, calendar: calendar))
        XCTAssertEqual(model.weekendSplit?.weekendCount, 1)
        model.updateAdvancedSettings(weekendDays: [6, 7], payday: nil)
        model.select(scope: .yearly)
        await model.waitForReport()
        XCTAssertEqual(model.weekendSplit?.weekendCount, 0)
        XCTAssertNil(model.payCycleReport)

        ledger = [rows[1]]
        await model.load()
        model.select(scope: .weekly)
        model.select(scope: .monthly)
        await model.waitForReport()
        XCTAssertEqual(model.report?.period, .monthly)
        XCTAssertEqual(model.transactions(forCategory: nil, currency: .omr), ledger)
        XCTAssertEqual(model.figures?.total.amountMinor, 250)
    }
}
