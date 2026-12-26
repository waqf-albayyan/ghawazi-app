// Regression coverage for travel snapshot scope, full-day bounds, and entered FX rates.
import XCTest
import Combine
@testable import Ghawazi

final class TravelViewModelTests: XCTestCase {
    private let calendar = ReportingService.reportCalendar

    private func date(_ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    @MainActor
    func testHistoricalDetailsAndActiveFeesUseTheirOwnTripWindows() throws {
        let suite = "test.travel.scope.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TravelViewModel(defaults: defaults)
        let historical = Trip(name: "June", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                              startDate: date(6, 1), endDate: date(6, 7))
        let active = Trip(name: "October", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                          startDate: date(10, 8), endDate: date(10, 10))
        model.saveTrip(historical)
        model.saveTrip(active)
        func debit(_ minor: Int64, _ date: Date) -> Transaction {
            Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .usd),
                        direction: .debit, date: date)
        }
        // Date-only trips cover the entire first and last days, even with noon stored endpoints.
        model.setTransactions([debit(2_000, date(6, 3)), debit(3_000, date(10, 8, 8)),
                               debit(4_000, date(10, 10, 18)), debit(9_000, date(10, 11))],
                              homeCurrencyCode: "OMR")
        let now = date(10, 9)
        XCTAssertEqual(model.budgetProgress(for: historical, now: now).spent.amountMinor, 2_000)
        XCTAssertEqual(model.budgetProgress(for: active, now: now).spent.amountMinor, 7_000)
        XCTAssertEqual(model.feeSummaries(homeCurrency: .omr, now: now).first?.foreignTotal.amountMinor, 7_000)
        XCTAssertEqual(model.feeSummaries(homeCurrency: .omr, now: date(10, 12)).first?.foreignTotal.amountMinor, 18_000)
    }

    @MainActor
    func testTripSpendCacheInvalidatesForLedgerAndTripChanges() throws {
        let suite = "test.travel.cache.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TravelViewModel(defaults: defaults)
        var june = Trip(name: "June", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                        startDate: date(6, 1), endDate: date(6, 7), budgetMinor: 10_000)
        let october = Trip(name: "October", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                           startDate: date(10, 8), endDate: date(10, 10), budgetMinor: 12_000)
        let rows = [Transaction(accountId: UUID(), amount: Money(amountMinor: 2_000, currency: .usd),
                                direction: .debit, date: date(6, 3)),
                    Transaction(accountId: UUID(), amount: Money(amountMinor: 3_000, currency: .usd),
                                direction: .debit, date: date(10, 9))]
        model.saveTrip(june)
        model.saveTrip(october)
        model.setTransactions(rows, homeCurrencyCode: "OMR")
        let service = TripBudgetService()
        // Cached spend must agree with the direct service, while pacing follows the requested day.
        for trip in [june, october] {
            for now in [date(6, 2), date(6, 7), date(10, 9), date(10, 12)] {
                XCTAssertEqual(model.budgetProgress(for: trip, now: now),
                               service.progress(for: trip, transactions: rows, now: now))
            }
        }
        june.endDate = date(6, 2)
        model.saveTrip(june)
        XCTAssertEqual(model.budgetProgress(for: june).spent.amountMinor, 0)
        june.startDate = date(10, 8)
        june.endDate = date(10, 10)
        model.saveTrip(june)
        XCTAssertEqual(model.budgetProgress(for: june).spent.amountMinor, 3_000)
        model.setTransactions([], homeCurrencyCode: "OMR")
        XCTAssertEqual(model.budgetProgress(for: june).spent.amountMinor, 0)
        XCTAssertEqual(model.budgetProgress(for: october).spent.amountMinor, 0)
        // Reloading persisted trip edits must rebuild the cache against the retained ledger too.
        model.setTransactions(rows, homeCurrencyCode: "OMR")
        june.tripCurrencyCode = "EUR"
        TripStore.save(TripBook([june]), defaults: defaults)
        model.reloadStores()
        XCTAssertEqual(model.budgetProgress(for: june).spent.amountMinor, 0)
        model.deleteTrip(id: june.id)
        // A detail retaining a removed trip remains resolvable against the current snapshot.
        XCTAssertEqual(model.budgetProgress(for: june).spent.amountMinor, 0)
    }

    @MainActor
    func testAcceptedRatePublishesNewBookAndUpdatesFeeInputs() throws {
        let suite = "test.travel.rate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = TravelViewModel(defaults: defaults)
        model.setTransactions([Transaction(accountId: UUID(),
            amount: Money(amountMinor: 10_000, currency: .usd), direction: .debit,
            date: date(6, 1))], homeCurrencyCode: "OMR")
        XCTAssertNil(model.feeSummaries(homeCurrency: .omr).first?.estimatedFee)
        var publications = 0
        let subscription = model.$fxBook.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        XCTAssertTrue(model.recordRate(base: "USD", quote: "OMR", decimal: "0.385", asOf: date(6, 2)))
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(model.totalEstimatedFee(homeCurrency: .omr).amountMinor, 1_155)
        XCTAssertFalse(model.recordRate(base: "USD", quote: "OMR", decimal: "invalid", asOf: date(6, 2)))
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(model.totalEstimatedFee(homeCurrency: .omr).amountMinor, 1_155)
    }
}
