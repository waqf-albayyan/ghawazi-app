// Category 11 — Travel & FX. Pure-logic tests: FX conversion, rate book, target alerts, trip budget,
// foreign fees, multi-home-currency, and auto trip detection. Integer minor units throughout; no FX is
// ever implicit, and OMR's 3-decimal scale is exercised so a 2-decimal assumption would fail.
import XCTest
@testable import Ghawazi

final class TravelFXTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Muscat")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    private func tx(_ minor: Int64, _ direction: TransactionDirection, currency: Currency, on date: Date) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: currency), direction: direction, date: date)
    }

    // MARK: - ExchangeRate parsing + micros

    func testParseMicrosExact() {
        XCTAssertEqual(ExchangeRate.parseMicros("0.385"), 385_000)
        XCTAssertEqual(ExchangeRate.parseMicros("1"), 1_000_000)
        XCTAssertEqual(ExchangeRate.parseMicros("3.6725"), 3_672_500)
        XCTAssertNil(ExchangeRate.parseMicros("-1"))
        XCTAssertNil(ExchangeRate.parseMicros("abc"))
        XCTAssertNil(ExchangeRate.parseMicros("1.2345678"))  // > 6 fractional digits
    }

    func testParseMicrosFoldsArabicDigits() {
        // Eastern Arabic-Indic ٠٫٣٨٥ → 0.385
        XCTAssertEqual(ExchangeRate.parseMicros("٠.٣٨٥"), 385_000)
    }

    // MARK: - FXConverter (exact, OMR 3-decimal)

    func testConvertUSDToOMRExact() {
        // 100.00 USD at 0.385 → 38.500 OMR (38500 baisa). Proves 3-decimal scale, no double drift.
        let rate = ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000)
        let usd = Money(amountMinor: 10_000, currency: .usd)   // 100.00
        let omr = FXConverter.convert(usd, using: rate, quoteScale: 3)
        XCTAssertEqual(omr?.amountMinor, 38_500)
        XCTAssertEqual(omr?.currency.code, "OMR")
        XCTAssertEqual(omr?.currency.minorUnitScale, 3)
    }

    func testConvertOMRToUSDRoundsHalfUp() {
        // 1.000 OMR (1000 baisa) at 2.597 USD/OMR → 2.597 → 2.60 USD (260 cents).
        let rate = ExchangeRate(base: "OMR", quote: "USD", rateMicros: 2_597_000)
        let omr = Money(amountMinor: 1_000, currency: .omr)
        let usd = FXConverter.convert(omr, using: rate, quoteScale: 2)
        XCTAssertEqual(usd?.amountMinor, 260)
    }

    func testConvertRefusesWrongBase() {
        let rate = ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000)
        // Amount is OMR but the rate's base is USD → no silent conversion.
        XCTAssertNil(FXConverter.convert(Money(amountMinor: 1_000, currency: .omr), using: rate, quoteScale: 2))
    }

    func testRoundedDivideHandlesNegatives() {
        XCTAssertEqual(FXConverter.roundedDivide(5, by: 2), 3)     // 2.5 → 3
        XCTAssertEqual(FXConverter.roundedDivide(-5, by: 2), -3)   // -2.5 → -3
        XCTAssertEqual(FXConverter.roundedDivide(4, by: 2), 2)
    }

    // MARK: - FXRateBook

    func testRateBookLatestAndHistory() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000, asOf: date(2026, 6, 1)))
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 386_000, asOf: date(2026, 6, 10)))
        XCTAssertEqual(book.latest(base: "USD", quote: "OMR")?.rateMicros, 386_000)
        XCTAssertEqual(book.history(base: "USD", quote: "OMR").map(\.rateMicros), [385_000, 386_000])
    }

    func testRateBookDedupesSameDaySameSource() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000, asOf: date(2026, 6, 1)), calendar: calendar)
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 390_000, asOf: date(2026, 6, 1)), calendar: calendar)
        XCTAssertEqual(book.history(base: "USD", quote: "OMR").count, 1)
        XCTAssertEqual(book.latest(base: "USD", quote: "OMR")?.rateMicros, 390_000)
    }

    func testResolvedRateFallsBackToInverse() {
        var book = FXRateBook()
        // Only OMR/USD entered; asking USD/OMR should invert.
        book.record(ExchangeRate(base: "OMR", quote: "USD", rateMicros: 2_600_000))  // 1 OMR = 2.6 USD
        let resolved = book.resolvedRate(base: "USD", quote: "OMR")
        // inverse of 2.6 ≈ 0.384615 → micros 384_615
        XCTAssertEqual(resolved?.rateMicros, 384_615)
    }

    // MARK: - FXTargetAlertService

    func testTargetAlertAtOrAboveMet() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 390_000))
        let alert = FXTargetAlert(base: "USD", quote: "OMR", targetMicros: 385_000, direction: .atOrAbove)
        let met = FXTargetAlertService().met(alerts: [alert], book: book)
        XCTAssertEqual(met.count, 1)
    }

    func testTargetAlertAtOrBelowNotMet() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 390_000))
        let alert = FXTargetAlert(base: "USD", quote: "OMR", targetMicros: 385_000, direction: .atOrBelow)
        XCTAssertTrue(FXTargetAlertService().met(alerts: [alert], book: book).isEmpty)
    }

    func testDisabledAlertNeverFires() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 390_000))
        let alert = FXTargetAlert(base: "USD", quote: "OMR", targetMicros: 1, direction: .atOrAbove, isEnabled: false)
        XCTAssertTrue(FXTargetAlertService().met(alerts: [alert], book: book).isEmpty)
    }

    // MARK: - Trip + TripBudgetService

    func testTripSpentCountsOnlyInWindowAndCurrency() {
        let trip = Trip(name: "Dubai", tripCurrencyCode: "AED", homeCurrencyCode: "OMR",
                        startDate: date(2026, 6, 1), endDate: date(2026, 6, 7))
        let txs = [
            tx(10_000, .debit, currency: .aed, on: date(2026, 6, 2)),     // in window, AED ✓
            tx(5_000, .debit, currency: .aed, on: date(2026, 6, 5)),      // ✓
            tx(9_999, .debit, currency: .aed, on: date(2026, 6, 20)),     // out of window ✗
            tx(7_777, .debit, currency: .omr, on: date(2026, 6, 3)),      // wrong currency ✗
            tx(3_000, .credit, currency: .aed, on: date(2026, 6, 4)),     // credit ✗
        ]
        let spent = TripBudgetService().spent(on: trip, transactions: txs)
        XCTAssertEqual(spent.amountMinor, 15_000)
        XCTAssertEqual(spent.currency.code, "AED")
    }

    func testTripBudgetProgressAndDailyPacing() {
        // 7-day trip, budget 70.00 AED → derived allowance 10.00/day. By day 3, paced = 30.00.
        let trip = Trip(name: "Trip", tripCurrencyCode: "AED", homeCurrencyCode: "OMR",
                        startDate: date(2026, 6, 1), endDate: date(2026, 6, 7),
                        budgetMinor: 7_000)
        let txs = [tx(4_000, .debit, currency: .aed, on: date(2026, 6, 2))]   // spent 40.00 by day 3
        let p = TripBudgetService().progress(for: trip, transactions: txs, now: date(2026, 6, 3), calendar: calendar)
        XCTAssertEqual(p.spent.amountMinor, 4_000)
        XCTAssertEqual(p.budget?.amountMinor, 7_000)
        XCTAssertEqual(p.dailyAllowance?.amountMinor, 1_000)         // 7000 / 7 days
        XCTAssertEqual(p.pacedAllowance?.amountMinor, 3_000)        // 1000 × 3 days elapsed
        XCTAssertTrue(p.isOverDailyPace)                             // 4000 spent > 3000 paced
        XCTAssertFalse(p.isOverBudget)                              // 4000 < 7000
        XCTAssertEqual(p.progressBasisPoints, 5_714)                // 4000/7000 ≈ 57.14%
    }

    func testTripBudgetOverBudgetFlags() {
        let trip = Trip(name: "Trip", tripCurrencyCode: "AED", homeCurrencyCode: "OMR",
                        startDate: date(2026, 6, 1), endDate: date(2026, 6, 2), budgetMinor: 1_000)
        let txs = [tx(1_500, .debit, currency: .aed, on: date(2026, 6, 1))]
        let p = TripBudgetService().progress(for: trip, transactions: txs, now: date(2026, 6, 1), calendar: calendar)
        XCTAssertTrue(p.isOverBudget)
        XCTAssertEqual(p.remaining?.amountMinor, -500)
        XCTAssertEqual(p.progressBasisPoints, 10_000)   // capped for display
    }

    func testTripDayCountInclusive() {
        let trip = Trip(name: "T", tripCurrencyCode: "AED", homeCurrencyCode: "OMR",
                        startDate: date(2026, 6, 1), endDate: date(2026, 6, 7))
        XCTAssertEqual(trip.dayCount(calendar: calendar), 7)
    }

    // MARK: - ForeignFeeService

    func testForeignFeeEstimate() {
        // 100.00 USD foreign spend, rate 0.385 USD→OMR → 38.500 OMR, 3% fee → 1.155 OMR (1155 baisa).
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000))
        let txs = [tx(10_000, .debit, currency: .usd, on: date(2026, 6, 1))]
        let summaries = ForeignFeeService().summaries(transactions: txs, homeCurrency: .omr,
                                                      feeBasisPoints: 300, book: book)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.homeEquivalent?.amountMinor, 38_500)
        XCTAssertEqual(summaries.first?.estimatedFee?.amountMinor, 1_155)
    }

    func testForeignFeeExcludesHomeCurrency() {
        let txs = [
            tx(10_000, .debit, currency: .omr, on: date(2026, 6, 1)),   // home → excluded
            tx(5_000, .debit, currency: .usd, on: date(2026, 6, 1)),    // foreign → included
        ]
        let summaries = ForeignFeeService().summaries(transactions: txs, homeCurrency: .omr)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.foreignCurrency.code, "USD")
    }

    func testForeignFeeNoRateYieldsNilEstimate() {
        let txs = [tx(5_000, .debit, currency: .usd, on: date(2026, 6, 1))]
        let summaries = ForeignFeeService().summaries(transactions: txs, homeCurrency: .omr, book: FXRateBook())
        XCTAssertNil(summaries.first?.estimatedFee)
        XCTAssertEqual(summaries.first?.foreignTotal.amountMinor, 5_000)
    }

    // MARK: - TripBook active resolution

    func testActiveTripPrefersMostRecentStart() {
        var book = TripBook()
        let older = Trip(name: "Older", tripCurrencyCode: "AED", homeCurrencyCode: "OMR",
                         startDate: date(2026, 6, 1), endDate: date(2026, 6, 30))
        let newer = Trip(name: "Newer", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                         startDate: date(2026, 6, 10), endDate: date(2026, 6, 20))
        book.upsert(older); book.upsert(newer)
        XCTAssertEqual(book.activeTrip(at: date(2026, 6, 15))?.name, "Newer")
        XCTAssertNil(book.activeTrip(at: date(2026, 7, 15)))
    }

    // MARK: - TripDetector (task 91)

    func testDetectsRunAsTrip() {
        let txs = [
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 1)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 2)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 3)),
        ]
        let suggestions = TripDetector().detect(transactions: txs, homeCurrencyCode: "OMR", calendar: calendar)
        XCTAssertEqual(suggestions.count, 1)
        XCTAssertEqual(suggestions.first?.tripCurrencyCode, "AED")
        XCTAssertEqual(suggestions.first?.transactionCount, 3)
        XCTAssertEqual(suggestions.first?.totalMinor, 3_000)
    }

    func testIgnoresSingleForeignPurchase() {
        let txs = [tx(1_000, .debit, currency: .usd, on: date(2026, 6, 1))]
        XCTAssertTrue(TripDetector().detect(transactions: txs, homeCurrencyCode: "OMR", calendar: calendar).isEmpty)
    }

    func testSplitsRunsByGap() {
        let txs = [
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 1)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 2)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 3)),
            // gap > 4 days → new run
            tx(1_000, .debit, currency: .aed, on: date(2026, 7, 1)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 7, 2)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 7, 3)),
        ]
        let suggestions = TripDetector().detect(transactions: txs, homeCurrencyCode: "OMR", calendar: calendar)
        XCTAssertEqual(suggestions.count, 2)
    }

    func testDetectorSkipsExistingTripWindow() {
        let txs = [
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 1)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 2)),
            tx(1_000, .debit, currency: .aed, on: date(2026, 6, 3)),
        ]
        let existing = Trip(name: "Dubai", tripCurrencyCode: "AED", homeCurrencyCode: "OMR",
                            startDate: date(2026, 5, 28), endDate: date(2026, 6, 10))
        let suggestions = TripDetector().detect(transactions: txs, homeCurrencyCode: "OMR",
                                               existingTrips: [existing], calendar: calendar)
        XCTAssertTrue(suggestions.isEmpty)
    }

    // MARK: - HomeCurrency (task 90)

    func testHomeCurrencyDefaultsToOMR() {
        let defaults = UserDefaults(suiteName: "test.home.\(UUID().uuidString)")!
        XCTAssertEqual(HomeCurrency.current(defaults: defaults).code, "OMR")
    }

    func testHomeCurrencySetAndRead() {
        let defaults = UserDefaults(suiteName: "test.home.\(UUID().uuidString)")!
        HomeCurrency.set("aed", defaults: defaults)
        XCTAssertEqual(HomeCurrency.current(defaults: defaults).code, "AED")
        HomeCurrency.set("   ", defaults: defaults)   // empty → no-op
        XCTAssertEqual(HomeCurrency.current(defaults: defaults).code, "AED")
    }

    // MARK: - M-03: every suggested home currency must actually be settable

    func testEverySuggestedHomeCurrencyIsSettable() {
        // The picker offered TRY/INR while `set` refused them (missing from knownScales) — the
        // selection silently no-op'd and the home currency stayed OMR with no feedback.
        for code in HomeCurrency.suggestedCodes {
            let defaults = UserDefaults(suiteName: "test.home.\(UUID().uuidString)")!
            HomeCurrency.set(code, defaults: defaults)
            XCTAssertEqual(HomeCurrency.current(defaults: defaults).code, code,
                           "Suggested code \(code) must be accepted by HomeCurrency.set")
        }
    }

    func testTRYAndINRResolveWithTwoDecimalScale() {
        XCTAssertEqual(Currency(validatingCode: "TRY")?.minorUnitScale, 2)
        XCTAssertEqual(Currency(validatingCode: "INR")?.minorUnitScale, 2)
    }

    // MARK: - M-04: a manual rate is never shadowed by a later refreshed observation

    func testManualRateBeatsLaterRefreshedRate() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000, asOf: date(2026, 6, 1), source: .manual))
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 390_000, asOf: date(2026, 6, 10), source: .refreshed))
        // Custom overrides fetched — the user's manual entry wins even though the refresh is newer.
        XCTAssertEqual(book.latest(base: "USD", quote: "OMR")?.rateMicros, 385_000)
        XCTAssertEqual(book.latest(base: "USD", quote: "OMR")?.source, .manual)
        XCTAssertEqual(book.resolvedRate(base: "USD", quote: "OMR")?.rateMicros, 385_000)
    }

    func testNewestManualWinsAmongManuals() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000, asOf: date(2026, 6, 1), source: .manual))
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 386_000, asOf: date(2026, 6, 5), source: .manual))
        XCTAssertEqual(book.latest(base: "USD", quote: "OMR")?.rateMicros, 386_000)
    }

    func testRefreshedRateUsedWhenNoManualExists() {
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 390_000, asOf: date(2026, 6, 10), source: .refreshed))
        XCTAssertEqual(book.latest(base: "USD", quote: "OMR")?.rateMicros, 390_000)
        XCTAssertEqual(book.latest(base: "USD", quote: "OMR")?.source, .refreshed)
    }

    // MARK: - M-05: huge rates must not trap the inverse/rounding path

    func testRoundedDivideNearInt64MaxDoesNotTrap() {
        // Old test `r * 2 >= d` overflowed once r > Int64.max / 2; `r >= d - r` cannot.
        XCTAssertEqual(FXConverter.roundedDivide(Int64.max - 1, by: Int64.max), 1)   // ratio ≈ 1 → rounds to 1
        XCTAssertEqual(FXConverter.roundedDivide(Int64.max / 2, by: Int64.max - 1), 1)  // exactly half-ish → up
        XCTAssertEqual(FXConverter.roundedDivide(1, by: Int64.max), 0)
    }

    func testParseMicrosRejectsAbsurdRates() {
        // M-05: bound the accepted rate to 1e9 (micros 1e15) — no real FX rate is close, and an
        // unbounded value could trap downstream integer math (inverse derivation).
        XCTAssertNil(ExchangeRate.parseMicros("5000000000000"))     // 5e12 → rejected
        XCTAssertNil(ExchangeRate.parseMicros("1000000001"))        // just above the 1e9 bound
        XCTAssertEqual(ExchangeRate.parseMicros("1000000000"), 1_000_000_000_000_000)  // 1e9 → exactly at the bound
        XCTAssertEqual(ExchangeRate.parseMicros("3.6725"), 3_672_500)                  // realistic rates unaffected
    }

    func testInverseResolutionOfHugeStoredRateDoesNotTrap() {
        var book = FXRateBook()
        // A directly-stored absurd rate (e.g. decoded from an old/corrupt payload, bypassing parseMicros).
        book.record(ExchangeRate(base: "OMR", quote: "XYZ", rateMicros: Int64.max / 2 + 1))
        let resolved = book.resolve(base: "XYZ", quote: "OMR")   // must not trap; inverse ≈ 0
        XCTAssertNotNil(resolved)
        XCTAssertEqual(resolved?.rate.rateMicros, 0)
        XCTAssertEqual(resolved?.isInverseOnly, true)
        XCTAssertNil(book.resolvedRate(base: "XYZ", quote: "OMR"))
        let amount = Money(amountMinor: 100, currency: Currency(code: "XYZ"))
        if let rate = resolved?.rate {
            XCTAssertNil(FXConverter.convert(amount, using: rate, quoteScale: 3))
        }
        let total = BalanceService().homeCurrencyTotal(of: BalanceResult(totals: [amount]), book: book, homeCurrency: .omr)
        XCTAssertFalse(total.isComplete)
        XCTAssertEqual(total.unconverted, [amount])
    }

    func testTripAndFeesExcludeDeclinedAndReportExcludedDebits() {
        let trip = Trip(name: "Trip", tripCurrencyCode: "USD", homeCurrencyCode: "OMR",
                        startDate: date(2026, 6, 1), endDate: date(2026, 6, 7))
        let posted = tx(4_000, .debit, currency: .usd, on: date(2026, 6, 2))
        var declined = tx(6_000, .debit, currency: .usd, on: date(2026, 6, 3))
        declined.status = .declined
        var excluded = tx(3_000, .debit, currency: .usd, on: date(2026, 6, 4))
        excluded.excludedFromReports = true
        var reversed = tx(1_000, .debit, currency: .usd, on: date(2026, 6, 5))
        reversed.status = .reversed
        let rows = [posted, declined, excluded, reversed]
        XCTAssertEqual(TripBudgetService().spent(on: trip, transactions: rows).amountMinor, 5_000)
        let fees = ForeignFeeService().summaries(transactions: rows, homeCurrency: .omr)
        XCTAssertEqual(fees.first?.foreignTotal.amountMinor, 5_000)
        XCTAssertEqual(fees.first?.count, 2)
    }

    func testRejectedOrExcludedAttemptsDoNotCreateTripSuggestions() {
        let rows = (1...3).map { day -> Transaction in
            var row = tx(1_000, .debit, currency: .aed, on: date(2026, 6, day))
            row.status = .declined
            return row
        }
        XCTAssertTrue(TripDetector().detect(transactions: rows, homeCurrencyCode: "OMR").isEmpty)
        let excluded = rows.map { row -> Transaction in
            var copy = row
            copy.status = .posted
            copy.excludedFromReports = true
            return copy
        }
        XCTAssertTrue(TripDetector().detect(transactions: excluded, homeCurrencyCode: "OMR").isEmpty)
        let posted = excluded.map { row -> Transaction in
            var copy = row; copy.excludedFromReports = false; return copy
        }
        XCTAssertEqual(TripDetector().detect(transactions: posted, homeCurrencyCode: "OMR").count, 1)
    }

}
