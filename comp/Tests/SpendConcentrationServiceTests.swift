// [comp pilot] merge target: iOS App/GhawaziTests/SpendConcentrationServiceTests.swift — implemented
// Pins the pure SpendConcentrationService (Pareto math + spend-filtering discipline). A fixed UTC
// gregorian calendar + a mid-month "now" keep the .thisMonth scoping deterministic; most cases use
// .allTime to isolate the concentration arithmetic from date bucketing.
import XCTest
@testable import Ghawazi

final class SpendConcentrationServiceTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    /// Mid-month so neither this-month nor last-month sits on a boundary.
    private var now: Date { date(2026, 6, 15) }

    private func tx(
        _ minor: Int64,
        _ direction: TransactionDirection = .debit,
        currency: Currency = .omr,
        category: UUID? = nil,
        merchant: String? = nil,
        excluded: Bool = false,
        status: TransactionStatus = .posted,
        on date: Date
    ) -> Transaction {
        Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: minor, currency: currency),
            direction: direction,
            date: date,
            merchantName: merchant,
            categoryId: category,
            status: status,
            excludedFromReports: excluded
        )
    }

    private func concentration(
        _ txs: [Transaction],
        topCount: Int = SpendConcentrationService.defaultTopCount,
        transferCategoryIds: Set<UUID> = [],
        period: ConcentrationPeriod = .allTime
    ) -> ConcentrationResult? {
        SpendConcentrationService.concentration(
            transactions: txs,
            topCount: topCount,
            now: now,
            calendar: calendar,
            transferCategoryIds: transferCategoryIds,
            period: period
        )
    }

    func testThisMonthExcludesFutureAndUnsettledDebits() throws {
        let transactions = [tx(1000, on: date(2026, 6, 14)),
                            tx(45000, status: .unpaid, on: date(2026, 6, 14)),
                            tx(16000, status: .declined, on: date(2026, 6, 14)),
                            tx(9000, on: date(2026, 6, 24))]
        let result = try XCTUnwrap(concentration(transactions, period: .thisMonth))
        XCTAssertEqual(result.totalMinor, 1000)
        XCTAssertEqual(result.transactionCount, 1)
    }

    // MARK: - Empty / degenerate

    func testEmptyReturnsNil() {
        XCTAssertNil(concentration([]))
    }

    func testCreditsOnlyReturnsNil() {
        // No debits at all → no dominant spending currency → nothing to concentrate.
        let txs = [tx(100_000, .credit, on: date(2026, 6, 5))]
        XCTAssertNil(concentration(txs))
    }

    func testAllSpendExcludedReturnsNil() {
        // A debit exists (so a dominant currency resolves) but it is opted out of reports → no spend.
        let txs = [tx(50_000, .debit, excluded: true, on: date(2026, 6, 5))]
        XCTAssertNil(concentration(txs))
    }

    // MARK: - Single transaction → 100%

    func testSingleTransactionIsHundredPercent() {
        let txs = [tx(42_000, .debit, on: date(2026, 6, 5))]
        let r = try! XCTUnwrap(concentration(txs))

        XCTAssertEqual(r.currency, .omr)
        XCTAssertEqual(r.totalMinor, 42_000)
        XCTAssertEqual(r.topCount, 1)                 // capped at what exists, though default is 5
        XCTAssertEqual(r.topMinor, 42_000)
        XCTAssertEqual(r.remainingMinor, 0)
        XCTAssertEqual(r.remainingCount, 0)
        XCTAssertEqual(r.transactionCount, 1)
        XCTAssertEqual(r.topSharePercent, 100, accuracy: 0.0001)
        XCTAssertEqual(r.largestSharePercent, 100, accuracy: 0.0001)
        XCTAssertEqual(r.topShare(count: 1), 100, accuracy: 0.0001)
        XCTAssertEqual(r.topTransactions.count, 1)
    }

    // MARK: - Pareto math over several transactions

    func testParetoMathTopTwoOfFour() {
        // Amounts 100 / 50 / 30 / 20 (OMR major) → total 200. Top 2 = 150 (75%); single largest 100 (50%).
        let txs = [
            tx(100_000, .debit, merchant: "A", on: date(2026, 6, 2)),
            tx(50_000, .debit, merchant: "B", on: date(2026, 6, 4)),
            tx(30_000, .debit, merchant: "C", on: date(2026, 6, 6)),
            tx(20_000, .debit, merchant: "D", on: date(2026, 6, 8)),
        ]
        let r = try! XCTUnwrap(concentration(txs, topCount: 2))

        XCTAssertEqual(r.totalMinor, 200_000)
        XCTAssertEqual(r.transactionCount, 4)
        XCTAssertEqual(r.topCount, 2)
        XCTAssertEqual(r.topMinor, 150_000)
        XCTAssertEqual(r.remainingMinor, 50_000)
        XCTAssertEqual(r.remainingCount, 2)
        XCTAssertEqual(r.topSharePercent, 75, accuracy: 0.0001)

        // Largest-first ordering.
        XCTAssertEqual(r.topTransactions.map { $0.merchantName }, ["A", "B"])
        XCTAssertEqual(r.largest?.merchantName, "A")

        // Arbitrary-count shares are self-consistent and clamp at both ends.
        XCTAssertEqual(r.topShare(count: 0), 0, accuracy: 0.0001)
        XCTAssertEqual(r.largestSharePercent, 50, accuracy: 0.0001)       // top 1 → 100/200
        XCTAssertEqual(r.topShare(count: 1), 50, accuracy: 0.0001)
        XCTAssertEqual(r.topShare(count: 3), 90, accuracy: 0.0001)        // (100+50+30)/200
        XCTAssertEqual(r.topShare(count: 4), 100, accuracy: 0.0001)
        XCTAssertEqual(r.topShare(count: 99), 100, accuracy: 0.0001)      // clamped to transactionCount
        // topShare(count: topCount) reproduces the headline share exactly.
        XCTAssertEqual(r.topShare(count: r.topCount), r.topSharePercent, accuracy: 0.0001)
    }

    // MARK: - Transfers excluded

    func testTransferCategoryDebitsExcluded() {
        let transferId = UUID()
        let foodId = UUID()
        let txs = [
            tx(100_000, .debit, category: foodId, merchant: "Groceries", on: date(2026, 6, 3)),
            tx(500_000, .debit, category: transferId, merchant: "ATM", on: date(2026, 6, 4)),  // moved, not spent
        ]
        let r = try! XCTUnwrap(concentration(txs, transferCategoryIds: [transferId]))

        // The 500k transfer must not enter the total nor dominate the top.
        XCTAssertEqual(r.totalMinor, 100_000)
        XCTAssertEqual(r.transactionCount, 1)
        XCTAssertEqual(r.largest?.merchantName, "Groceries")
        XCTAssertEqual(r.topSharePercent, 100, accuracy: 0.0001)
    }

    // MARK: - Mixed currency uses the dominant only

    func testMixedCurrencyUsesDominantCurrencyOnly() {
        // OMR sorts before USD by code, so OMR is dominant; the USD debit is a different report entirely.
        let txs = [
            tx(100_000, .debit, currency: .omr, merchant: "Muscat", on: date(2026, 6, 5)),
            tx(999_00, .debit, currency: .usd, merchant: "NYC", on: date(2026, 6, 6)),
        ]
        let r = try! XCTUnwrap(concentration(txs))

        XCTAssertEqual(r.currency, .omr)
        XCTAssertEqual(r.totalMinor, 100_000)               // USD amount is not summed in (no implicit FX)
        XCTAssertEqual(r.transactionCount, 1)
        XCTAssertEqual(r.topTransactions.map { $0.merchantName }, ["Muscat"])
    }

    // MARK: - Deterministic tie-break

    func testEqualAmountsBreakTieByNewestDate() {
        // Two identical amounts: the newer transaction ranks first, matching ReportingService.largestDebit.
        let older = tx(50_000, .debit, merchant: "Older", on: date(2026, 6, 5))
        let newer = tx(50_000, .debit, merchant: "Newer", on: date(2026, 6, 12))
        let r = try! XCTUnwrap(concentration([older, newer], topCount: 1))

        XCTAssertEqual(r.topTransactions.count, 1)
        XCTAssertEqual(r.largest?.merchantName, "Newer")
        XCTAssertEqual(r.totalMinor, 100_000)
        XCTAssertEqual(r.topSharePercent, 50, accuracy: 0.0001)
    }

    // MARK: - Declined charges excluded (match ReportingService.largestDebit)

    func testDeclinedDebitExcludedAndLargestMatchesReporting() {
        // A large DECLINED card attempt never moved money, so it must not count as spend or dominate the
        // top block; only the smaller POSTED debit is real spend. Same currency isolates the status filter.
        let txs = [
            tx(900_000, .debit, currency: .omr, merchant: "Declined", status: .declined, on: date(2026, 6, 4)),
            tx(120_000, .debit, currency: .omr, merchant: "Posted", status: .posted, on: date(2026, 6, 6)),
        ]
        let r = try! XCTUnwrap(concentration(txs))

        // The declined amount is excluded from the total and from the transaction count.
        XCTAssertEqual(r.totalMinor, 120_000)
        XCTAssertEqual(r.transactionCount, 1)
        XCTAssertEqual(r.topSharePercent, 100, accuracy: 0.0001)

        // The largest / top-first is the POSTED debit, not the bigger declined one.
        XCTAssertEqual(r.largest?.merchantName, "Posted")
        XCTAssertEqual(r.topTransactions.first?.merchantName, "Posted")

        // Invariant: the concentration's largest equals ReportingService.largestDebit (which also drops
        // declined) — the two agree exactly on the same input.
        let largestDebit = ReportingService().largestDebit(currency: .omr, transactions: txs)
        XCTAssertEqual(largestDebit?.merchantName, "Posted")
        XCTAssertEqual(r.largest?.id, largestDebit?.id)
    }

    // MARK: - Period scoping

    func testThisMonthExcludesOtherMonths() {
        let txs = [
            tx(30_000, .debit, merchant: "June", on: date(2026, 6, 10)),   // this month
            tx(90_000, .debit, merchant: "May", on: date(2026, 5, 20)),    // last month — excluded
        ]
        let r = try! XCTUnwrap(concentration(txs, period: .thisMonth))

        XCTAssertEqual(r.totalMinor, 30_000)
        XCTAssertEqual(r.transactionCount, 1)
        XCTAssertEqual(r.largest?.merchantName, "June")
    }
}
