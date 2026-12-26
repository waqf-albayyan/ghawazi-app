// v0.6.3-alpha — Advanced charts (advanced mode).
// Done-when: advanced charts appear only when advancedMode is on.
// The Swift Charts body can't be tested headlessly, so these pin the pure gate that decides whether
// the section renders: AdvancedChartsView.state(advancedMode:report:breakdown:).
import XCTest
@testable import Ghawazi

final class AdvancedChartsTests: XCTestCase {

    private let service = ReportingService()

    private func tx(_ minor: Int64, _ direction: TransactionDirection, category: UUID? = nil) -> Transaction {
        Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: minor, currency: .omr),
            direction: direction,
            date: Date(timeIntervalSinceReferenceDate: 700_000_000),
            categoryId: category
        )
    }

    /// A report with real spending.
    private func readyReport() -> TimeReport {
        service.report(period: .monthly, currency: .omr, transactions: [tx(10_000, .debit)])
    }

    /// A report with no spending (only income → empty).
    private func emptyReport() -> TimeReport {
        service.report(period: .monthly, currency: .omr, transactions: [tx(10_000, .credit)])
    }

    private func someBreakdown() -> [CategorySpend] {
        service.categoryBreakdown(currency: .omr, transactions: [tx(10_000, .debit, category: UUID())])
    }

    // MARK: - The gate

    func testHiddenWhenAdvancedModeOffEvenWithData() {
        XCTAssertEqual(
            AdvancedChartsView.state(advancedMode: false, report: readyReport(), breakdown: someBreakdown()),
            .hidden,
            "beginners (advanced off) see nothing, regardless of data"
        )
    }

    func testReadyWhenOnWithTrend() {
        XCTAssertEqual(
            AdvancedChartsView.state(advancedMode: true, report: readyReport(), breakdown: []),
            .ready
        )
    }

    func testReadyWhenOnWithCategoriesOnly() {
        XCTAssertEqual(
            AdvancedChartsView.state(advancedMode: true, report: emptyReport(), breakdown: someBreakdown()),
            .ready,
            "a category breakdown alone is enough to chart"
        )
    }

    func testEmptyWhenOnButNoData() {
        XCTAssertEqual(AdvancedChartsView.state(advancedMode: true, report: emptyReport(), breakdown: []), .empty)
        XCTAssertEqual(AdvancedChartsView.state(advancedMode: true, report: nil, breakdown: []), .empty)
    }
}
