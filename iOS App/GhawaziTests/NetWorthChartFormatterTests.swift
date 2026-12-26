// B4 — net-worth-over-time trend chart. These pin the pure, non-SwiftUI pieces: the chart's
// bucketing/downsampling rule (`NetWorthChartFormatter`), its empty/single/trend state gate
// (`NetWorthTrendState`), and the liability-grouping helper that feeds a recorded snapshot
// (`NetWorthService.liabilitiesByAccount`). The Swift Charts body itself can't be tested headlessly —
// same split `AdvancedChartsTests` uses for its pure gate.
import XCTest
@testable import Ghawazi

final class NetWorthChartFormatterTests: XCTestCase {

    private func point(daysAgo: Int, assetsMinor: Int64, liabilitiesMinor: Int64 = 0,
                       currencyCode: String = "OMR", now: Date = Date()) -> NetWorthPoint {
        let calendar = Calendar(identifier: .gregorian)
        let date = calendar.date(byAdding: .day, value: -daysAgo, to: now) ?? now
        return NetWorthPoint(date: date, assetsMinor: assetsMinor, liabilitiesMinor: liabilitiesMinor,
                             currencyCode: currencyCode)
    }

    // MARK: - chartPoints: empty / unbucketed / bucketed

    func testChartPointsEmptyWhenNoHistory() {
        XCTAssertEqual(NetWorthChartFormatter.chartPoints(from: []), [])
    }

    func testChartPointsBelowThresholdPlotEveryReading() {
        let points = (0..<10).map { point(daysAgo: $0 * 7, assetsMinor: 100_000 + Int64($0) * 1_000) }
        let chartPoints = NetWorthChartFormatter.chartPoints(from: points)
        XCTAssertEqual(chartPoints.count, points.count, "under the bucket threshold, every reading plots")
        XCTAssertEqual(chartPoints.map(\.date), points.map(\.date), "order and dates are preserved")
    }

    func testChartPointsComputeNetWorthAsAssetsMinusLiabilities() {
        let p = point(daysAgo: 0, assetsMinor: 500_000, liabilitiesMinor: 120_000)
        let chartPoints = NetWorthChartFormatter.chartPoints(from: [p])
        XCTAssertEqual(chartPoints.first?.netWorthMinor, 380_000)
    }

    func testChartPointsAboveThresholdBucketToOnePerMonthKeepingLatest() {
        // 90 daily points spanning ~3 months — comfortably over `monthlyBucketThreshold` (60).
        let calendar = Calendar(identifier: .gregorian)
        let anchor = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        var points: [NetWorthPoint] = []
        for day in 0..<90 {
            let date = calendar.date(byAdding: .day, value: day, to: anchor)!
            points.append(NetWorthPoint(date: date, assetsMinor: 100_000 + Int64(day) * 1_000,
                                        liabilitiesMinor: 0, currencyCode: "OMR"))
        }
        let chartPoints = NetWorthChartFormatter.chartPoints(from: points, calendar: calendar)
        // Jan (days 0–30), Feb (31–58), Mar (59–89) 2026 → exactly 3 monthly buckets.
        XCTAssertEqual(chartPoints.count, 3, "90 daily points bucket down to one per calendar month")
        // Each bucket must keep the LATEST reading seen in that month (day 30/58/89), not the first
        // (which would instead read 100_000/131_000/159_000 — the month's opening value).
        let sortedByDate = chartPoints.sorted { $0.date < $1.date }
        XCTAssertEqual(sortedByDate.map(\.netWorthMinor), [130_000, 158_000, 189_000],
                       "each monthly bucket keeps its LAST reading, not its first")
    }

    func testChartPointsPreservesOldestToNewestOrderAfterBucketing() {
        let calendar = Calendar(identifier: .gregorian)
        let anchor = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        var points: [NetWorthPoint] = []
        for day in 0..<70 {
            let date = calendar.date(byAdding: .day, value: day, to: anchor)!
            points.append(NetWorthPoint(date: date, assetsMinor: 100_000, liabilitiesMinor: 0, currencyCode: "OMR"))
        }
        let chartPoints = NetWorthChartFormatter.chartPoints(from: points, calendar: calendar)
        XCTAssertEqual(chartPoints.map(\.date), chartPoints.map(\.date).sorted(),
                       "bucketed output stays oldest→newest")
    }

    // MARK: - NetWorthTrendState gate

    func testStateEmptyWithNoPoints() {
        XCTAssertEqual(NetWorthTrendState.state([]), .empty)
    }

    func testStateSingleWithOnePoint() {
        let p = NetWorthChartPoint(date: Date(), netWorthMinor: 100_000, currencyCode: "OMR")
        XCTAssertEqual(NetWorthTrendState.state([p]), .single(p))
    }

    func testStateTrendWithTwoOrMorePoints() {
        let a = NetWorthChartPoint(date: Date(timeIntervalSince1970: 0), netWorthMinor: 100_000, currencyCode: "OMR")
        let b = NetWorthChartPoint(date: Date(timeIntervalSince1970: 1_000), netWorthMinor: 110_000, currencyCode: "OMR")
        XCTAssertEqual(NetWorthTrendState.state([a, b]), .trend([a, b]))
    }

    // MARK: - Accessibility summary

    func testAccessibilitySummaryEmpty() {
        let summary = NetWorthChartFormatter.accessibilitySummary(points: [], hidden: false)
        XCTAssertEqual(summary, LocalizedTestString.string("Net worth trend chart. No history recorded yet."))
    }

    func testAccessibilitySummaryHiddenNeverRevealsTheFigure() {
        let p = NetWorthChartPoint(date: Date(), netWorthMinor: 999_000_000, currencyCode: "OMR")
        let summary = NetWorthChartFormatter.accessibilitySummary(points: [p], hidden: true)
        XCTAssertEqual(summary, LocalizedTestString.string("Net worth trend chart. Amounts hidden."))
        XCTAssertFalse(summary.contains("999"), "a hidden summary must never leak the real figure")
    }

    func testAccessibilitySummarySinglePoint() {
        let p = NetWorthChartPoint(date: Date(), netWorthMinor: 100_000, currencyCode: "OMR")
        let summary = NetWorthChartFormatter.accessibilitySummary(points: [p], hidden: false)
        XCTAssertTrue(summary.hasPrefix(LocalizedTestString.string("Net worth trend chart. One reading so far:")))
    }

    /// A-1 (audit 2026-08-05). This used to assert only the "Latest reading:" prefix, matching a summary
    /// that reported ONE number. That was the defect: `NetWorthTrendView` applies
    /// `.accessibilityElement(children: .ignore)`, which suppresses the per-mark elements — so the latest
    /// reading was not merely terse, it was the only thing a VoiceOver user could reach. Range and
    /// direction, i.e. what a trend chart exists to show, were unreachable. The summary now carries
    /// first → last and the direction; these assertions pin that so it cannot silently narrow again.
    func testAccessibilitySummaryTrendCarriesRangeAndDirection() {
        let a = NetWorthChartPoint(date: Date(timeIntervalSince1970: 0), netWorthMinor: 100_000, currencyCode: "OMR")
        let b = NetWorthChartPoint(date: Date(timeIntervalSince1970: 1_000), netWorthMinor: 110_000, currencyCode: "OMR")
        let summary = NetWorthChartFormatter.accessibilitySummary(points: [a, b], hidden: false)

        // Both endpoints are spoken, not just the last one.
        XCTAssertTrue(summary.contains(Money(amountMinor: 100_000, currency: .omr).displayString(showCode: true)),
                      "the first reading must be spoken, not just the latest: \(summary)")
        XCTAssertTrue(summary.contains(Money(amountMinor: 110_000, currency: .omr).displayString(showCode: true)),
                      "the latest reading must be spoken: \(summary)")
        XCTAssertTrue(summary.contains(LocalizedTestString.string("trending up")),
                      "an increasing series must state its direction: \(summary)")
        // Endpoints ARE the extremes here, so the low/high addendum would only repeat them.
        XCTAssertFalse(summary.contains(LocalizedTestString.string("Low")), "no redundant extremes: \(summary)")
    }

    func testAccessibilitySummaryTrendReportsDownwardDirection() {
        let a = NetWorthChartPoint(date: Date(timeIntervalSince1970: 0), netWorthMinor: 500_000, currencyCode: "OMR")
        let b = NetWorthChartPoint(date: Date(timeIntervalSince1970: 1_000), netWorthMinor: 250_000, currencyCode: "OMR")
        let summary = NetWorthChartFormatter.accessibilitySummary(points: [a, b], hidden: false)
        XCTAssertTrue(summary.contains(LocalizedTestString.string("trending down")), summary)
    }

    /// A dip or spike between the endpoints is real information the endpoints alone hide, so it — and
    /// only then — earns the extra sentence.
    func testAccessibilitySummaryNamesExtremesOnlyWhenTheyAreNotTheEndpoints() {
        let start = NetWorthChartPoint(date: Date(timeIntervalSince1970: 0), netWorthMinor: 100_000, currencyCode: "OMR")
        let dip = NetWorthChartPoint(date: Date(timeIntervalSince1970: 500), netWorthMinor: 10_000, currencyCode: "OMR")
        let end = NetWorthChartPoint(date: Date(timeIntervalSince1970: 1_000), netWorthMinor: 120_000, currencyCode: "OMR")
        let summary = NetWorthChartFormatter.accessibilitySummary(points: [start, dip, end], hidden: false)
        XCTAssertTrue(summary.contains(Money(amountMinor: 10_000, currency: .omr).displayString(showCode: true)),
                      "an interior low must be surfaced — the endpoints do not reveal it: \(summary)")
    }

    /// Stealth masking must survive the widening: more detail must not become more leakage.
    func testAccessibilitySummaryHiddenStillRevealsNothingForAMultiPointSeries() {
        let a = NetWorthChartPoint(date: Date(timeIntervalSince1970: 0), netWorthMinor: 123_456, currencyCode: "OMR")
        let b = NetWorthChartPoint(date: Date(timeIntervalSince1970: 1_000), netWorthMinor: 987_654, currencyCode: "OMR")
        let summary = NetWorthChartFormatter.accessibilitySummary(points: [a, b], hidden: true)
        XCTAssertEqual(summary, LocalizedTestString.string("Net worth trend chart. Amounts hidden."))
        XCTAssertFalse(summary.contains("123"), "hidden must not leak the first figure either")
        XCTAssertFalse(summary.contains("987"), "hidden must not leak the latest figure")
    }
}

final class NetWorthServiceLiabilitiesByAccountTests: XCTestCase {

    private func liability(accountId: UUID? = nil, remaining: Int64, currency: Currency = .omr,
                          isSettled: Bool = false) -> Liability {
        Liability(accountId: accountId, name: "Test", type: .creditCard,
                  totalAmount: Money(amountMinor: remaining, currency: currency),
                  remainingAmount: Money(amountMinor: remaining, currency: currency),
                  isSettled: isSettled)
    }

    func testGroupsByLinkedAccount() {
        let accountId = UUID()
        let liabilities = [
            liability(accountId: accountId, remaining: 50_000),
            liability(accountId: accountId, remaining: 25_000),
        ]
        let byAccount = NetWorthService.liabilitiesByAccount(liabilities)
        XCTAssertEqual(byAccount[accountId]?.amountMinor, 75_000, "same-account liabilities sum")
    }

    func testUnlinkedLiabilityKeyedByItsOwnId() {
        let unlinked = liability(accountId: nil, remaining: 40_000)
        let byAccount = NetWorthService.liabilitiesByAccount([unlinked])
        XCTAssertEqual(byAccount[unlinked.id]?.amountMinor, 40_000,
                       "an unlinked liability is keyed by its own id, which `snapshot` counts in full")
    }

    func testSettledLiabilitiesAreExcluded() {
        let accountId = UUID()
        let settled = liability(accountId: accountId, remaining: 0, isSettled: true)
        let byAccount = NetWorthService.liabilitiesByAccount([settled])
        XCTAssertNil(byAccount[accountId], "a settled liability no longer counts as owed")
    }

    func testMismatchedCurrencyAtSameKeyKeepsFirstAndDropsRest() {
        let accountId = UUID()
        let liabilities = [
            liability(accountId: accountId, remaining: 50_000, currency: .omr),
            liability(accountId: accountId, remaining: 100, currency: .usd),
        ]
        let byAccount = NetWorthService.liabilitiesByAccount(liabilities)
        XCTAssertEqual(byAccount[accountId]?.currency.code, "OMR",
                       "no implicit FX: the first-seen currency at a key wins, the mismatched one is dropped")
        XCTAssertEqual(byAccount[accountId]?.amountMinor, 50_000)
    }

    func testFeedsSnapshotEndToEnd() {
        let accountId = UUID()
        let account = Account(id: accountId, name: "Card", type: .credit, currency: .omr)
        let liabilities = [liability(accountId: accountId, remaining: 30_000)]
        let byAccount = NetWorthService.liabilitiesByAccount(liabilities)
        let snapshot = NetWorthService.snapshot(
            accounts: [account],
            balancesByAccount: [accountId: Money(amountMinor: 100_000, currency: .omr)],
            liabilitiesByAccount: byAccount,
            currency: .omr
        )
        XCTAssertEqual(snapshot.netWorth.amountMinor, 70_000)
    }
}
