// [comp pilot] merge target: iOS App/GhawaziTests/BudgetRunwayServiceTests.swift — implemented
//
// Feature #6 — deterministic budget runway: ideal (cap-paced) line, actual point, pace bucket, and the
// run-rate projection. Pure integer-minor-unit arithmetic; the Gulf-pinned report calendar is used for
// the fixture dates so a half-period `now` lands exactly on the ideal line.
import XCTest
@testable import Ghawazi

final class BudgetRunwayServiceTests: XCTestCase {

    private let svc = BudgetRunwayService()
    private let cal = ReportingService.reportCalendar

    // A whole calendar month: 2026-06-01 → 2026-07-01 (30 days), OMR cap 300.000.
    private let cap: Int64 = 300_000
    private func d(_ y: Int, _ m: Int, _ day: Int) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: day))!
    }
    private var start: Date { d(2026, 6, 1) }
    private var end: Date { d(2026, 7, 1) }
    private var midMonth: Date { d(2026, 6, 16) }   // exactly half the period → ideal = cap/2 = 150.000

    private func model(
        spent: Int64,
        now: Date,
        cap: Int64? = nil,
        start: Date? = nil,
        end: Date? = nil,
        series: [(date: Date, amountMinor: Int64)]? = nil
    ) -> RunwayModel {
        svc.runway(
            effectiveCapMinor: cap ?? self.cap,
            spentToDateMinor: spent,
            periodStart: start ?? self.start,
            periodEnd: end ?? self.end,
            now: now,
            currency: .omr,
            perDaySpendMinor: series
        )
    }

    // MARK: - The ideal line + idealAtToday

    /// At exactly half the period the ideal line reads cap/2, and the line spans (start,0)→(end,cap).
    func testIdealLineAndMidpoint() {
        let m = model(spent: 0, now: midMonth)
        XCTAssertEqual(m.idealAtTodayMinor, 150_000)                // 300_000 × 0.5
        XCTAssertEqual(m.idealLine.count, 2)
        XCTAssertEqual(m.idealLine.first?.amountMinor, 0)
        XCTAssertEqual(m.idealLine.first?.date, start)
        XCTAssertEqual(m.idealLine.last?.amountMinor, cap)
        XCTAssertEqual(m.idealLine.last?.date, end)
    }

    // MARK: - Pace buckets

    /// Under-pace but within the tolerance band → onTrack (148.000 vs ideal 150.000, band = 15.000).
    func testUnderPaceIsOnTrack() {
        let m = model(spent: 148_000, now: midMonth)
        XCTAssertEqual(m.pace, .onTrack)
        XCTAssertFalse(m.pace.isOverspending)
    }

    /// Over-pace → overspending (200.000 > ideal 150.000).
    func testOverPaceIsOverspending() {
        let m = model(spent: 200_000, now: midMonth)
        XCTAssertEqual(m.pace, .overspending)
        XCTAssertTrue(m.pace.isOverspending)
    }

    /// Exactly on the ideal line → onTrack (the overspending boundary is strict: only `spent > ideal`).
    func testExactlyOnIdealIsOnTrack() {
        let m = model(spent: 150_000, now: midMonth)
        XCTAssertEqual(m.idealAtTodayMinor, 150_000)
        XCTAssertEqual(m.pace, .onTrack)
    }

    /// Comfortably below the line (beyond the tolerance band) → aheadOfBudget (100.000 vs ideal 150.000,
    /// gap 50.000 ≥ band 15.000).
    func testComfortablyUnderIsAheadOfBudget() {
        let m = model(spent: 100_000, now: midMonth)
        XCTAssertEqual(m.pace, .aheadOfBudget)
    }

    /// One baisa over the ideal already flips to overspending (strict boundary).
    func testOneBaisaOverFlipsToOverspending() {
        let m = model(spent: 150_001, now: midMonth)
        XCTAssertEqual(m.pace, .overspending)
    }

    // MARK: - Actual point + projection

    /// The actual point is (now, spent) when now is inside the period.
    func testActualPointInsidePeriod() {
        let m = model(spent: 200_000, now: midMonth)
        XCTAssertEqual(m.actualPoint.date, midMonth)
        XCTAssertEqual(m.actualPoint.amountMinor, 200_000)
    }

    /// Mid-period run-rate projection: spent 200.000 at half-elapsed extrapolates to 400.000, which
    /// exceeds the 300.000 cap.
    func testProjectedEndExtrapolatesRunRate() {
        let m = model(spent: 200_000, now: midMonth)
        XCTAssertEqual(m.projectedEndMinor, 400_000)               // 200_000 ÷ 0.5
        XCTAssertTrue(m.projectedToExceedCap)
    }

    // MARK: - End of period

    /// At the period end the ideal line has reached the full cap and the projection equals actual spend
    /// (nothing left to extrapolate). Spend on the cap → onTrack.
    func testEndOfPeriodOnCapIsOnTrack() {
        let m = model(spent: cap, now: end)
        XCTAssertEqual(m.idealAtTodayMinor, cap)
        XCTAssertEqual(m.projectedEndMinor, cap)                   // spent ÷ 1
        XCTAssertEqual(m.pace, .onTrack)
        XCTAssertFalse(m.isOverBudget)
        XCTAssertEqual(m.leftMinor, 0)
        XCTAssertEqual(m.overMinor, 0)
    }

    /// A `now` past the period end clamps to the end; the ideal is still the full cap and the projection
    /// no longer extrapolates. Well under the cap → aheadOfBudget.
    func testNowPastEndClampsAndFinishesUnder() {
        let m = model(spent: 100_000, now: d(2026, 7, 5))
        XCTAssertEqual(m.now, end)                                 // clamped into the window
        XCTAssertEqual(m.actualPoint.date, end)
        XCTAssertEqual(m.idealAtTodayMinor, cap)
        XCTAssertEqual(m.projectedEndMinor, 100_000)              // spent ÷ 1, no extrapolation past end
        XCTAssertEqual(m.pace, .aheadOfBudget)
    }

    /// Over the cap at the end → overspending, with the Left/Over split reflecting the overrun.
    func testEndOfPeriodOverCap() {
        let m = model(spent: 350_000, now: end)
        XCTAssertEqual(m.pace, .overspending)
        XCTAssertTrue(m.isOverBudget)
        XCTAssertEqual(m.leftMinor, 0)
        XCTAssertEqual(m.overMinor, 50_000)                       // 350_000 − 300_000
        XCTAssertEqual(m.remainingMinor, -50_000)                 // signed remaining
    }

    // MARK: - Edge guards

    /// Before the period starts, elapsed fraction is 0: ideal is 0, the point clamps to the start, and a
    /// zero spend can't extrapolate (projection 0) — no divide-by-zero, no crash.
    func testBeforeStartGuards() {
        let m = model(spent: 0, now: d(2026, 5, 20))
        XCTAssertEqual(m.now, start)                              // clamped up to the start
        XCTAssertEqual(m.idealAtTodayMinor, 0)
        XCTAssertEqual(m.projectedEndMinor, 0)                    // frac 0 → projection is just spent
        XCTAssertEqual(m.pace, .onTrack)                          // spent 0 vs ideal 0
    }

    /// A zero cap: ideal is always 0, so any spend is overspending, and the band never spuriously reports
    /// "ahead" for a zero-spend/zero-cap budget.
    func testZeroCap() {
        let over = model(spent: 5_000, now: midMonth, cap: 0)
        XCTAssertEqual(over.effectiveCapMinor, 0)
        XCTAssertEqual(over.idealAtTodayMinor, 0)
        XCTAssertEqual(over.pace, .overspending)
        XCTAssertTrue(over.isOverBudget)
        XCTAssertEqual(over.overMinor, 5_000)

        let empty = model(spent: 0, now: midMonth, cap: 0)
        XCTAssertEqual(empty.pace, .onTrack)                      // 0 vs 0 is on track, not "ahead"
    }

    /// A negative effective cap is floored to 0 (never a negative cap in the model).
    func testNegativeCapFlooredToZero() {
        let m = model(spent: 0, now: midMonth, cap: -100_000)
        XCTAssertEqual(m.effectiveCapMinor, 0)
        XCTAssertEqual(m.idealLine.last?.amountMinor, 0)
    }

    /// A backwards window (end ≤ start) is treated as complete (frac 1, ideal = cap) and the point falls
    /// back to the start — guarded, no crash, no divide-by-zero.
    func testDegenerateWindowIsGuarded() {
        let m = model(spent: 120_000, now: midMonth, start: d(2026, 7, 1), end: d(2026, 6, 1))
        XCTAssertEqual(m.idealAtTodayMinor, cap)                  // treated as fully elapsed
        XCTAssertEqual(m.now, d(2026, 7, 1))                     // clamp falls back to `start`
        XCTAssertEqual(m.projectedEndMinor, 120_000)
    }

    // MARK: - Cumulative actual series (optional per-day param)

    /// No per-day series → empty cumulative curve (the view then draws a straight start→now line).
    func testNoSeriesYieldsEmptyCumulative() {
        let m = model(spent: 90_000, now: midMonth, series: nil)
        XCTAssertTrue(m.cumulativeActual.isEmpty)
    }

    /// Per-day spend is running-summed, in date order, anchored at (start, 0) when the first day is after
    /// the start; the curve is monotonically non-decreasing and ends at the total.
    func testCumulativeSeriesRunningSumWithAnchor() {
        let series: [(date: Date, amountMinor: Int64)] = [
            (d(2026, 6, 8), 30_000),                              // deliberately out of order
            (d(2026, 6, 3), 40_000),
            (d(2026, 6, 16), 20_000),
        ]
        let m = model(spent: 90_000, now: midMonth, series: series)
        let pts = m.cumulativeActual
        XCTAssertEqual(pts.count, 4)                              // 3 days + the (start, 0) anchor
        XCTAssertEqual(pts.first?.date, start)
        XCTAssertEqual(pts.first?.amountMinor, 0)
        XCTAssertEqual(pts.map(\.amountMinor), [0, 40_000, 70_000, 90_000])
        // Monotonic non-decreasing.
        XCTAssertEqual(pts.map(\.amountMinor), pts.map(\.amountMinor).sorted())
    }

    /// When a day already sits on the period start, no duplicate anchor is inserted (no two points share
    /// the same x).
    func testCumulativeSeriesNoDuplicateAnchorAtStart() {
        let series: [(date: Date, amountMinor: Int64)] = [
            (start, 40_000),
            (d(2026, 6, 8), 30_000),
        ]
        let pts = model(spent: 70_000, now: midMonth, series: series).cumulativeActual
        XCTAssertEqual(pts.count, 2)                              // no extra anchor
        XCTAssertEqual(pts.first?.date, start)
        XCTAssertEqual(pts.first?.amountMinor, 40_000)
        XCTAssertEqual(pts.last?.amountMinor, 70_000)
    }

    // MARK: - Numeric helpers (overflow / divide guards)

    /// `safeDivide` clamps instead of trapping when a tiny fraction would scale a value past Int64.
    func testSafeDivideClampsOverflow() {
        XCTAssertEqual(BudgetRunwayService.safeDivide(Int64.max, by: 0.5), Int64.max)
        XCTAssertEqual(BudgetRunwayService.safeDivide(100, by: 0), 100)          // frac 0 → passthrough
        XCTAssertEqual(BudgetRunwayService.safeDivide(50_000, by: 0.5), 100_000) // ordinary case
    }

    /// Money conveniences are all in the model's currency (OMR here) and consistent with the minor fields.
    func testDerivedMoneyMatchesMinorFields() {
        let m = model(spent: 200_000, now: midMonth)
        XCTAssertEqual(m.effectiveCap, Money(amountMinor: 300_000, currency: .omr))
        XCTAssertEqual(m.spentToDate, Money(amountMinor: 200_000, currency: .omr))
        XCTAssertEqual(m.left, Money(amountMinor: 100_000, currency: .omr))
        XCTAssertEqual(m.over, Money(amountMinor: 0, currency: .omr))
        XCTAssertEqual(m.projectedEnd, Money(amountMinor: 400_000, currency: .omr))
    }
}
