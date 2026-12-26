import XCTest
@testable import Ghawazi

final class ReportSpendingBarTests: XCTestCase {
    private func omr(_ minor: Int64) -> Money {
        Money(amountMinor: minor, currency: .omr)
    }

    private func snapshot(_ total: Money, parts: [Money]) -> ReportsViewModel.ReportsDerived {
        var result = ReportsViewModel.ReportsDerived()
        result.currency = total.currency
        result.spendSummary = .init(native: [total], home: .init(converted: total, unconverted: []), rates: [])
        let bucket = ReportBucket(start: Date(timeIntervalSince1970: 0), total: total)
        result.figures = ReportFigures(timeReport: TimeReport(period: .monthly, currency: total.currency,
            buckets: [bucket], total: total, average: total), averageLabel: "")
        result.categoryBreakdown = parts.enumerated().map { index, amount in
            CategorySpend(categoryId: index == 0 ? nil : UUID(), total: amount, count: 1)
        }
        return result
    }

    func testExactBaisaMatchIncludesUncategorizedSpend() {
        let report = snapshot(omr(486_250), parts: [omr(217_500), omr(129_750), omr(87_000), omr(52_000)])
        XCTAssertTrue(report.showsSpendingBar)
    }

    func testRejectsMissingOrInconsistentCategories() {
        XCTAssertFalse(snapshot(omr(1_000), parts: []).showsSpendingBar)
        XCTAssertFalse(snapshot(omr(1_000), parts: [omr(999)]).showsSpendingBar)
        XCTAssertFalse(snapshot(omr(1_000), parts: [omr(1_001), omr(-1)]).showsSpendingBar)
        XCTAssertFalse(snapshot(omr(0), parts: [omr(0)]).showsSpendingBar)
        XCTAssertFalse(snapshot(omr(.max), parts: [omr(.max), omr(1)]).showsSpendingBar)
    }

    func testRejectsDifferentCurrencyOrScaleEvenWhenMinorUnitsMatch() {
        let differentScale = Money(amountMinor: 1_000, currency: Currency(code: "OMR", minorUnitScale: 2))
        XCTAssertFalse(snapshot(omr(1_000), parts: [differentScale]).showsSpendingBar)
        var report = snapshot(omr(1_000), parts: [omr(1_000)])
        report.currency = .usd
        XCTAssertFalse(report.showsSpendingBar)
    }

    func testAggregateCoincidenceAndMissingRatesDoNotHideNativeTotalOrDrawBar() {
        let total = omr(1_000)
        let foreign = Money(amountMinor: 1, currency: .usd)
        var report = snapshot(total, parts: [total])
        for missing in [[], [foreign]] {
            let home = HomeCurrencyTotal(converted: total, unconverted: missing)
            let summary = ReportsViewModel.CurrencySummary(native: [total, foreign], home: home, rates: [])
            report.spendSummary = summary
            XCTAssertFalse(summary.represents(total))
            XCTAssertFalse(report.showsSpendingBar)
        }
    }

    func testIncompleteOrStaleSummaryAndPendingSettlementSuppressBar() {
        let total = omr(1_000)
        var report = snapshot(total, parts: [total])
        report.unresolved = true
        XCTAssertFalse(report.showsSpendingBar)
        report.unresolved = false
        report.spendSummary = .init(native: [total], home: .init(converted: total, unconverted: [total]), rates: [])
        XCTAssertFalse(report.showsSpendingBar)
        report.spendSummary = .init(native: [total], home: .init(converted: omr(999), unconverted: []), rates: [])
        XCTAssertFalse(report.showsSpendingBar)
    }
}
