// B6 — money story for any month: InsightsViewModel's month stepper (referenceMonth / stepMonth /
// canStepBack / canStepForward). InsightsService itself is exercised in InsightsServiceTests; these
// tests cover the view-model layer that lets the user navigate months.
import XCTest
@testable import Ghawazi

@MainActor
final class InsightsViewModelTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    private func tx(_ minor: Int64, _ direction: TransactionDirection, on date: Date) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr), direction: direction, date: date)
    }

    /// Spend in April and June 2026, nothing in May or July — so stepping can exercise both an active
    /// and an empty month, with "now" fixed to July 15, 2026 (the forward-stepping ceiling).
    private var fixture: [Transaction] {
        [
            tx(10_000, .debit, on: date(2026, 4, 10)),
            tx(20_000, .debit, on: date(2026, 6, 5)),
        ]
    }

    private func makeViewModel() -> InsightsViewModel {
        InsightsViewModel(fetchTransactions: { self.fixture }, now: date(2026, 7, 15), calendar: calendar)
    }

    func testReferenceMonthDefaultsToCurrentMonth() async {
        let vm = makeViewModel()
        await vm.load()
        XCTAssertEqual(vm.referenceMonth, calendar.dateInterval(of: .month, for: date(2026, 7, 15))?.start)
        XCTAssertFalse(vm.canStepForward, "already at the current month — nothing further forward")
    }

    func testStepBackRecomputesStoryForThatMonth() async {
        let vm = makeViewModel()
        await vm.load()
        XCTAssertTrue(vm.story?.isEmpty ?? true, "July (the current month) has no spend in the fixture")

        vm.stepMonth(by: -1)   // June
        XCTAssertEqual(vm.referenceMonth, calendar.dateInterval(of: .month, for: date(2026, 6, 1))?.start)
        XCTAssertEqual(vm.story?.totalSpent.amountMinor, 20_000)
        XCTAssertTrue(vm.canStepForward, "stepped back, so forward is now available again")

        vm.stepMonth(by: -1)   // May — empty
        XCTAssertTrue(vm.story?.isEmpty ?? true)

        vm.stepMonth(by: -1)   // April
        XCTAssertEqual(vm.story?.totalSpent.amountMinor, 10_000)
    }

    func testForwardSteppingIsCappedAtCurrentMonth() async {
        let vm = makeViewModel()
        await vm.load()
        vm.stepMonth(by: -2)   // May
        let mayMonth = vm.referenceMonth

        vm.stepMonth(by: 1)    // June
        vm.stepMonth(by: 1)    // July — the current month, the ceiling
        let julyMonth = vm.referenceMonth
        vm.stepMonth(by: 1)    // attempt to go beyond — must be a no-op

        XCTAssertEqual(vm.referenceMonth, julyMonth, "cannot step past the current month")
        XCTAssertNotEqual(vm.referenceMonth, mayMonth)
        XCTAssertFalse(vm.canStepForward)
    }

    func testForecastOnlyPresentForTheActualCurrentMonth() async {
        let vm = makeViewModel()
        await vm.load()
        // referenceMonth == July == now's month, but July has no spend, so forecast still computes
        // (a zero-spend forecast), just anchored on "now" rather than nil outright.
        XCTAssertNotNil(vm.forecast, "viewing the actual current month — a rest-of-month forecast applies")

        vm.stepMonth(by: -1)   // June, a fully elapsed past month
        XCTAssertNil(vm.forecast, "a completed past month has no meaningful 'rest of month' to project")
    }

    func testCanStepBackIsBoundedByEarliestTransaction() async {
        let vm = makeViewModel()
        await vm.load()
        vm.stepMonth(by: -3)   // April — the earliest month with data
        XCTAssertFalse(vm.canStepBack, "April is the earliest month on record")

        vm.stepMonth(by: -1)   // should be a no-op past the floor
        XCTAssertEqual(vm.referenceMonth, calendar.dateInterval(of: .month, for: date(2026, 4, 1))?.start)
    }

    func testCanStepBackIsUnboundedWithoutAnyTransactions() async {
        let vm = InsightsViewModel(fetchTransactions: { [] }, now: date(2026, 7, 15), calendar: calendar)
        await vm.load()
        XCTAssertTrue(vm.canStepBack, "no data at all → no data-driven floor to enforce")
    }

    // MARK: - J3-07: loadFailed distinguishes a store error from genuinely-empty

    func testLoadFailedSetWhenFetchThrows() async {
        struct FetchError: Error {}
        let vm = InsightsViewModel(fetchTransactions: { throw FetchError() }, now: date(2026, 7, 15), calendar: calendar)

        await vm.load()

        XCTAssertTrue(vm.hasLoaded)
        XCTAssertTrue(vm.loadFailed)
    }

    func testLoadFailedFalseOnSuccessfulLoad() async {
        let vm = makeViewModel()
        await vm.load()
        XCTAssertFalse(vm.loadFailed)
    }

    // MARK: - J3-08: `now` re-reads on `refreshClock` instead of freezing at construction

    func testRefreshClockUpdatesNowAndRecomputesForecast() async {
        let vm = makeViewModel()   // constructed with now = Jul 15, 2026
        await vm.load()
        XCTAssertNotNil(vm.forecast, "viewing the actual current month (July) at construction time")

        // Advance the wall clock into August — July (the previously-current month, still `referenceMonth`)
        // is now a fully-elapsed PAST month relative to the refreshed `now`, so the forecast should stop
        // being computed (mirrors `testForecastOnlyPresentForTheActualCurrentMonth`'s June case).
        vm.refreshClock(date(2026, 8, 1))

        XCTAssertNil(vm.forecast, "now moved to August; referenceMonth (July) is no longer the current month")
    }

    func testRefreshClockIsANoOpForTheSameInstant() async {
        let vm = makeViewModel()
        await vm.load()
        let forecastBefore = vm.forecast
        vm.refreshClock(date(2026, 7, 15))   // identical to the construction-time `now`
        XCTAssertEqual(vm.forecast, forecastBefore)
    }
}
