// P-2 (audit 2026-08-05) — Reports and Insights aggregate off the main actor.
//
// The finding: both view models fetched the whole ledger and then aggregated it INLINE on the
// `@MainActor` — for Reports that is two full-ledger filters, two `Dictionary(grouping:)` passes each
// with a per-group sort, a `categoryBreakdown` per account bucket, an all-time `hijriMonthBreakdown` and
// six advanced aggregations; for Insights a monthly story, a baseline, a forecast, category trends,
// movements and an all-year `yearWrapped`. Home had already been fixed this way (PE-074/PE-012); these
// two had not, which made them strictly worse than P-1: the same unbounded read plus a UI stall.
//
// The fix extracted each derivation into a `nonisolated static func derive(_:)` over a `Sendable` inputs
// struct, so `load()` can run it inside `Task.detached` and touch the main actor only to publish.
//
// WHAT THESE TESTS ADD over the existing Reports/Insights coverage (which asserts the VALUES through
// `load()`): they pin the two properties that make the fix a fix rather than a refactor —
//   1. `derive` really is callable off the main actor (a regression to a `@MainActor` helper, or a
//      captured piece of actor state, stops compiling or stops running here);
//   2. the off-actor path produces byte-identical results to the synchronous one, so the extraction did
//      not quietly change a value.
import XCTest
@testable import Ghawazi

final class ReportsInsightsOffActorTests: XCTestCase {

    private let currency = Currency.omr
    private let accountId = UUID()

    private func ledger(_ count: Int = 300) -> [Transaction] {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let categories = (0..<6).map { _ in UUID() }
        return (0..<count).map { i in
            Transaction(
                accountId: accountId,
                amount: Money(amountMinor: Int64(1_500 + (i % 90) * 37), currency: .omr),
                direction: i % 9 == 0 ? .credit : .debit,
                date: base.addingTimeInterval(-Double(i) * 7_200),
                merchantName: "Merchant \(i % 40)",
                categoryId: categories[i % categories.count]
            )
        }
    }

    // MARK: - Reports

    /// Running `derive` from a detached task is the whole point. If someone reintroduces main-actor state
    /// into the derivation this stops compiling; if they make it implicitly isolated, it stops running here.
    func testReportsDeriveRunsOffTheMainActor() async {
        let inputs = ReportsViewModel.ReportsInputs(
            loaded: ledger(), currency: currency, scope: .monthly, customRange: nil,
            calendar: ReportingService.reportCalendar, transferCategoryIds: [], knownAccountIds: [accountId],
            weekendDays: [6, 7], payday: 25, now: Date(timeIntervalSince1970: 1_750_000_000),
            calendarPreference: .gregorian,
            service: ReportingService(), merchantInsights: MerchantInsights(), cashFlowService: CashFlowService()
        )

        let derived = await Task.detached { ReportsViewModel.derive(inputs) }.value

        XCTAssertNotNil(derived.report, "the trend must be derived off-actor, not skipped")
        XCTAssertFalse(derived.categoryBreakdown.isEmpty)
        XCTAssertFalse(derived.currentSpend.isEmpty)
        XCTAssertFalse(derived.trendRows.isEmpty)
        // The advanced aggregations were folded into the same pass — they must come back populated too,
        // not left to a second main-actor `recomputeAdvanced()`.
        XCTAssertNotNil(derived.weekendSplit, "the advanced aggregations must be part of the off-actor pass")
        XCTAssertNotNil(derived.payCycleReport)
        XCTAssertFalse(derived.dailyCashFlow.isEmpty)
    }

    /// Determinism across actors: the same inputs must give the same outputs whether derived on the main
    /// actor or off it. Guards against a hidden dependency on ambient state (a `UserDefaults` read, a
    /// wall-clock call) sneaking back into the derivation, which would make results context-dependent.
    @MainActor
    func testReportsDeriveIsIdenticalOnAndOffTheMainActor() async {
        let inputs = ReportsViewModel.ReportsInputs(
            loaded: ledger(), currency: currency, scope: .monthly, customRange: nil,
            calendar: ReportingService.reportCalendar, transferCategoryIds: [], knownAccountIds: [accountId],
            weekendDays: [6, 7], payday: 25, now: Date(timeIntervalSince1970: 1_750_000_000),
            calendarPreference: .gregorian,
            service: ReportingService(), merchantInsights: MerchantInsights(), cashFlowService: CashFlowService()
        )

        let onActor = ReportsViewModel.derive(inputs)
        let offActor = await Task.detached { ReportsViewModel.derive(inputs) }.value

        XCTAssertEqual(onActor.report, offActor.report)
        XCTAssertEqual(onActor.categoryBreakdown, offActor.categoryBreakdown)
        XCTAssertEqual(onActor.accountBreakdown, offActor.accountBreakdown)
        XCTAssertEqual(onActor.trendRows.map(\.label), offActor.trendRows.map(\.label))
        XCTAssertEqual(onActor.trendRows.map(\.amount), offActor.trendRows.map(\.amount))
        XCTAssertEqual(onActor.currentSpend, offActor.currentSpend)
        XCTAssertEqual(onActor.currentFlow, offActor.currentFlow)
        XCTAssertEqual(onActor.hijriMonthGroups, offActor.hijriMonthGroups)
        XCTAssertEqual(onActor.weekendSplit, offActor.weekendSplit)
        XCTAssertEqual(onActor.payCycleReport, offActor.payCycleReport)
        XCTAssertEqual(onActor.dailyCashFlow, offActor.dailyCashFlow)
        XCTAssertEqual(onActor.recurringSplit, offActor.recurringSplit)
    }

    /// An empty derivation must yield the empty forms — the branch that used to be the `guard let
    /// currency else { … }` clearing block. A regression here would leave stale cards on screen after a
    /// currency becomes unavailable.
    func testReportsDeriveWithNoCurrencyYieldsEmptyEverything() {
        let inputs = ReportsViewModel.ReportsInputs(
            loaded: ledger(50), currency: nil, scope: .monthly, customRange: nil,
            calendar: ReportingService.reportCalendar, transferCategoryIds: [], knownAccountIds: [],
            weekendDays: [6, 7], payday: nil, now: Date(), calendarPreference: .gregorian,
            service: ReportingService(), merchantInsights: MerchantInsights(), cashFlowService: CashFlowService()
        )
        let d = ReportsViewModel.derive(inputs)
        XCTAssertNil(d.report); XCTAssertNil(d.figures)
        XCTAssertTrue(d.categoryBreakdown.isEmpty); XCTAssertTrue(d.accountBreakdown.isEmpty)
        XCTAssertTrue(d.trendRows.isEmpty); XCTAssertTrue(d.currentSpend.isEmpty)
        XCTAssertTrue(d.currentFlow.isEmpty); XCTAssertTrue(d.hijriMonthGroups.isEmpty)
        XCTAssertFalse(d.hasSpendingHistory)
        // The advanced aggregations must clear too — that was `recomputeAdvanced()`'s own guard.
        XCTAssertNil(d.weekendSplit); XCTAssertNil(d.payCycleReport); XCTAssertNil(d.cashFlowProjection)
        XCTAssertTrue(d.dailyCashFlow.isEmpty); XCTAssertTrue(d.monthlyCashFlowCalendar.isEmpty)
    }

    // MARK: - Insights

    func testInsightsDeriveRunsOffTheMainActor() async {
        let reference = ReportingService.reportCalendar
            .dateInterval(of: .month, for: Date(timeIntervalSince1970: 1_750_000_000))?.start
            ?? Date(timeIntervalSince1970: 1_750_000_000)
        let inputs = InsightsViewModel.InsightsInputs(
            loaded: ledger(), currency: currency, transferCategoryIds: [],
            referenceMonth: reference, currentMonthStart: reference,
            now: Date(timeIntervalSince1970: 1_750_000_000),
            calendar: ReportingService.reportCalendar, insights: InsightsService()
        )

        let derived = await Task.detached { InsightsViewModel.derive(inputs) }.value

        XCTAssertNotNil(derived.story, "the monthly story must be derived off-actor")
        XCTAssertNotNil(derived.wrapped, "yearWrapped — the all-year scan — must run off-actor too")
    }

    @MainActor
    func testInsightsDeriveIsIdenticalOnAndOffTheMainActor() async {
        let reference = ReportingService.reportCalendar
            .dateInterval(of: .month, for: Date(timeIntervalSince1970: 1_750_000_000))?.start
            ?? Date(timeIntervalSince1970: 1_750_000_000)
        let inputs = InsightsViewModel.InsightsInputs(
            loaded: ledger(), currency: currency, transferCategoryIds: [],
            referenceMonth: reference, currentMonthStart: reference,
            now: Date(timeIntervalSince1970: 1_750_000_000),
            calendar: ReportingService.reportCalendar, insights: InsightsService()
        )

        let onActor = InsightsViewModel.derive(inputs)
        let offActor = await Task.detached { InsightsViewModel.derive(inputs) }.value

        XCTAssertEqual(onActor.story, offActor.story)
        XCTAssertEqual(onActor.baseline, offActor.baseline)
        XCTAssertEqual(onActor.forecast, offActor.forecast)
        XCTAssertEqual(onActor.trends, offActor.trends)
        XCTAssertEqual(onActor.growing, offActor.growing)
        XCTAssertEqual(onActor.shrinking, offActor.shrinking)
        XCTAssertEqual(onActor.wrapped, offActor.wrapped)
    }

    func testInsightsDeriveWithNoCurrencyYieldsEmptyEverything() {
        let inputs = InsightsViewModel.InsightsInputs(
            loaded: ledger(50), currency: nil, transferCategoryIds: [],
            referenceMonth: Date(), currentMonthStart: Date(), now: Date(),
            calendar: ReportingService.reportCalendar, insights: InsightsService()
        )
        let d = InsightsViewModel.derive(inputs)
        XCTAssertNil(d.story); XCTAssertNil(d.forecast); XCTAssertNil(d.baseline); XCTAssertNil(d.wrapped)
        XCTAssertTrue(d.trends.isEmpty); XCTAssertTrue(d.growing.isEmpty); XCTAssertTrue(d.shrinking.isEmpty)
    }
}
