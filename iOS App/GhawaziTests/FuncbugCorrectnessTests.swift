// Regression tests for the 2026-07-04 functionality-bug fixes (money correctness + safety).
import XCTest
@testable import Ghawazi

final class FuncbugCorrectnessTests: XCTestCase {

    // FIN-01: a declined debit must never count as spend.
    func testBudgetSpentExcludesDeclined() {
        let acct = UUID()
        let window = Date(timeIntervalSince1970: 0)...Date(timeIntervalSince1970: 10_000_000_000)
        let posted = Transaction(accountId: acct, amount: Money(amountMinor: 5_000, currency: .omr),
                                 direction: .debit, date: Date(timeIntervalSince1970: 1_000), merchantName: "A", status: .posted)
        let declined = Transaction(accountId: acct, amount: Money(amountMinor: 9_000, currency: .omr),
                                   direction: .debit, date: Date(timeIntervalSince1970: 1_000), merchantName: "B", status: .declined)
        let spent = BudgetEngine().spent(in: window, currency: .omr, transactions: [posted, declined])
        XCTAssertEqual(spent.amountMinor, 5_000, "Declined attempt must be excluded from spend")
    }

    // FX-16: trip spend matches on currency CODE, tolerating a mismatched scale for the same code.
    func testTripBudgetSpentToleratesScaleMismatch() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let trip = Trip(name: "Trip", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                        startDate: start, endDate: start.addingTimeInterval(3 * 86_400))
        // Same code "USD" but a deliberately-wrong scale (1 instead of 2).
        let oddScale = Currency(code: "USD", minorUnitScale: 1)
        let tx = Transaction(accountId: UUID(), amount: Money(amountMinor: 250, currency: oddScale),
                             direction: .debit, date: start.addingTimeInterval(86_400), merchantName: "Shop")
        let spent = TripBudgetService().spent(on: trip, transactions: [tx])
        XCTAssertEqual(spent.amountMinor, 250, "Same-code row must count despite a scale mismatch")
    }

    // FX-01/FX-22: a transaction later on the last day is inside the trip window.
    func testTripCoversLastDayAfternoon() {
        let cal = ReportingService.reportCalendar
        let startDay = cal.startOfDay(for: Date(timeIntervalSince1970: 1_000_000))
        let endDay = cal.date(byAdding: .day, value: 2, to: startDay)!
        let trip = Trip(name: "Trip", tripCurrencyCode: "OMR", homeCurrencyCode: "OMR", startDate: startDay, endDate: endDay)
        let lastDayAfternoon = cal.date(byAdding: DateComponents(hour: 15), to: endDay)!
        XCTAssertTrue(trip.covers(lastDayAfternoon), "Spending on the last day afternoon must be covered")
    }

    // CALC2-03: an absurd metal weight must not trap.
    func testMetalHoldingOverflowDoesNotTrap() {
        let holding = MetalHolding(metal: .gold, weightMilligrams: Int64.max, purityPerMille: 999)
        _ = holding.fineMilligrams   // must not crash
        let price = MetalPrice(metal: .gold, pricePerGramMinor: Int64.max, currency: .omr)
        XCTAssertNil(holding.value(at: price), "An overflowing valuation returns nil, never traps")
    }

    // PARSE-26: the currency SOURCE a custom template now uses (message-detected, not hardcoded OMR).
    func testForeignCurrencyIsDetectedFromMessage() {
        let usd = TemplateRegex.detectCurrency(in: "BankX: 12.50 USD debited at STORE")
        XCTAssertEqual(usd.code, "USD", "PARSE-26: a custom template feeds this into money(), not a hardcoded .omr")
        let omr = TemplateRegex.detectCurrency(in: "NBO: 9.750 OMR debited")
        XCTAssertEqual(omr.code, "OMR")
    }

    // PARSE-26 regression: an OMR learned template still round-trips at the correct scale after the fix.
    func testCustomTemplateOMRStillRoundTrips() throws {
        let msg = "NBO: 9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000"
        let template = try XCTUnwrap(CustomTemplate.learned(
            name: "NBO", senderId: "NBO", rawMessage: msg,
            confirmed: .init(amountText: "9.750", direction: .debit, balanceText: "100.000")
        ))
        let result = try XCTUnwrap(template.extract(rawMessage: msg, senderId: "NBO", source: .shortcutsSMS))
        XCTAssertEqual(result.amount.value?.currency.code, "OMR")
        XCTAssertEqual(result.amount.value?.amountMinor, 9_750)
    }
}
