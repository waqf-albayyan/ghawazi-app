// Task 82 — pure split math: shares must always reconcile to the original total, incl. OMR 3-decimal.
import XCTest
@testable import Ghawazi

final class BillSplitCalculatorTests: XCTestCase {

    private let calc = BillSplitCalculator()
    private func omr(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: .omr) }

    func testEvenSplitReconcilesWithRemainderOMR() {
        // 10.000 OMR / 3 → 3.334 + 3.333 + 3.333 = 10.000 (never loses a baisa).
        let shares = calc.evenSplitMinor(total: omr(10_000), count: 3)
        XCTAssertEqual(shares.map(\.amountMinor), [3_334, 3_333, 3_333])
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, 10_000)
    }

    func testEvenSplitExactDivision() {
        let shares = calc.evenSplitMinor(total: omr(9_000), count: 3)
        XCTAssertEqual(shares.map(\.amountMinor), [3_000, 3_000, 3_000])
    }

    func testEvenSplitZeroCountIsEmpty() {
        XCTAssertTrue(calc.evenSplitMinor(total: omr(5_000), count: 0).isEmpty)
    }

    func testEvenSplitNegativeTotalRefundReconciles() {
        let shares = calc.evenSplitMinor(total: omr(-10_000), count: 3)
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, -10_000)
        XCTAssertTrue(shares.allSatisfy { $0.amountMinor < 0 })
    }

    func testWeightedSplitReconciles() {
        let shares = calc.weightedSplit(total: omr(10_000), weights: [2, 1, 1])
        XCTAssertEqual(shares.map(\.amountMinor), [5_000, 2_500, 2_500])
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, 10_000)
    }

    func testWeightedSplitDistributesRemainderDeterministically() {
        let shares = calc.weightedSplit(total: omr(10_000), weights: [1, 1, 1])
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, 10_000)
        XCTAssertEqual(shares[0].amountMinor, 3_334)   // extra baisa to index 0
    }

    func testWeightedSplitZeroWeightsFallsBackToEven() {
        let shares = calc.weightedSplit(total: omr(6_000), weights: [0, 0])
        XCTAssertEqual(shares.map(\.amountMinor), [3_000, 3_000])
    }

    func testSplitWithTipGrossesUpAndReconciles() {
        let (grand, shares) = calc.splitWithTip(total: omr(10_000), count: 2, tipPercent: 10)
        XCTAssertEqual(grand.amountMinor, 11_000)
        XCTAssertEqual(shares.map(\.amountMinor), [5_500, 5_500])
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, grand.amountMinor)
    }

    func testEvenSplitWithNames() {
        let shares = calc.evenSplit(total: omr(10_000), participants: ["A", "B", "C"])
        XCTAssertEqual(shares.map(\.name), ["A", "B", "C"])
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amount.amountMinor }, 10_000)
    }
}
