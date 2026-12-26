// B2 — period-over-period trend on Home metric tiles.
// Done-when: MetricTrend.periodOverPeriod turns a current/prior pair into the right direction, magnitude,
// and favorable/unfavorable polarity, and never fabricates a percentage when there's no honest baseline.
import XCTest
@testable import Ghawazi

final class MetricTrendPeriodOverPeriodTests: XCTestCase {

    func testRiseComputesUpWithMagnitude() {
        let trend = MetricTrend.periodOverPeriod(current: 112, prior: 100)
        XCTAssertEqual(trend?.direction, .up)
        XCTAssertEqual(trend?.deltaPercent, 12)
    }

    func testFallComputesDownWithMagnitude() {
        let trend = MetricTrend.periodOverPeriod(current: 88, prior: 100)
        XCTAssertEqual(trend?.direction, .down)
        XCTAssertEqual(trend?.deltaPercent, 12)
    }

    func testWithinFlatThresholdRoundsToFlatWithZeroMagnitude() {
        // 1% move — at the default flat threshold, so it reads "about the same" rather than "Up 1%".
        let trend = MetricTrend.periodOverPeriod(current: 101, prior: 100)
        XCTAssertEqual(trend?.direction, .flat)
        XCTAssertEqual(trend?.deltaPercent, 0)
    }

    func testJustOverFlatThresholdIsNotFlat() {
        let trend = MetricTrend.periodOverPeriod(current: 102, prior: 100)
        XCTAssertEqual(trend?.direction, .up)
        XCTAssertEqual(trend?.deltaPercent, 2)
    }

    func testZeroPriorReturnsNilRatherThanDivideByZero() {
        XCTAssertNil(MetricTrend.periodOverPeriod(current: 500, prior: 0))
    }

    func testNegativePriorReturnsNil() {
        // Prior baselines here are always non-negative magnitudes (money, counts, percentages); a
        // negative prior has no honest percentage, so this must not fabricate one.
        XCTAssertNil(MetricTrend.periodOverPeriod(current: 500, prior: -10))
    }

    func testCurrentDroppingToZeroIsAHonestMinusOneHundredPercent() {
        let trend = MetricTrend.periodOverPeriod(current: 0, prior: 100)
        XCTAssertEqual(trend?.direction, .down)
        XCTAssertEqual(trend?.deltaPercent, 100)
    }

    func testHigherIsBetterIsCarriedThrough() {
        let trend = MetricTrend.periodOverPeriod(current: 120, prior: 100, higherIsBetter: true)
        XCTAssertEqual(trend?.direction, .up)
        XCTAssertEqual(trend?.higherIsBetter, true)
    }

    func testDefaultHigherIsBetterIsFalse() {
        let trend = MetricTrend.periodOverPeriod(current: 120, prior: 100)
        XCTAssertEqual(trend?.higherIsBetter, false)
    }
}
