// Category 1 — sadaqah totals, seasonal envelopes, gold-denominated goals, and Hijri-month grouping.
import XCTest
@testable import Ghawazi

final class IslamicFinanceTests: XCTestCase {

    private let omr = Currency.omr
    private let reportCal = ReportingService.reportCalendar

    private func gregDate(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return reportCal.date(from: c)!
    }
    private func money(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: omr) }

    // MARK: - Sadaqah service

    func testSadaqahSummariesGroupByKindAndCurrency() {
        let svc = SadaqahService()
        let entries = [
            SadaqahEntry(kind: .zakat, amount: money(1_000), date: gregDate(2026, 3, 1)),
            SadaqahEntry(kind: .zakat, amount: money(2_000), date: gregDate(2026, 4, 1)),
            SadaqahEntry(kind: .sadaqah, amount: money(500), date: gregDate(2026, 4, 2)),
        ]
        let summaries = svc.summaries(entries: entries)
        XCTAssertEqual(summaries.count, 2)
        let zakat = summaries.first { $0.kind == .zakat }
        XCTAssertEqual(zakat?.total.amountMinor, 3_000)
        XCTAssertEqual(zakat?.count, 2)
    }

    func testZakatPaidCombinesZakatAndFitrOnly() {
        let svc = SadaqahService()
        let entries = [
            SadaqahEntry(kind: .zakat, amount: money(1_000), date: gregDate(2026, 3, 1)),
            SadaqahEntry(kind: .zakatAlFitr, amount: money(300), date: gregDate(2026, 3, 20)),
            SadaqahEntry(kind: .sadaqah, amount: money(999), date: gregDate(2026, 3, 21)),
        ]
        XCTAssertEqual(svc.zakatPaid(entries: entries, currency: omr).amountMinor, 1_300)
    }

    // MARK: - Envelope progress

    func testEnvelopeProgressBasisPointsAndOverBudget() {
        let env = SpendingEnvelope(season: .custom, name: "Eid gifts", target: money(10_000),
                                   startDate: gregDate(2026, 3, 1), endDate: gregDate(2026, 3, 31))
        let half = EnvelopeProgress(envelope: env, committed: money(5_000))
        XCTAssertEqual(half.progressBasisPoints, 5_000)   // 50%
        XCTAssertEqual(half.remaining.amountMinor, 5_000)
        XCTAssertFalse(half.isOverBudget)

        let over = EnvelopeProgress(envelope: env, committed: money(12_000))
        XCTAssertEqual(over.progressBasisPoints, 10_000)  // capped at 100% for display
        XCTAssertTrue(over.isOverBudget)
        XCTAssertEqual(over.remaining.amountMinor, -2_000)
    }

    func testEnvelopeProgressSumsDebitsAndSadaqahInWindowAndCurrency() {
        let scheduler = EnvelopeScheduler()
        let env = SpendingEnvelope(season: .ramadan, name: "Ramadan", target: money(100_000),
                                   startDate: gregDate(2026, 3, 1), endDate: gregDate(2026, 3, 31))
        let txns = [
            Transaction(accountId: UUID(), amount: money(3_000), direction: .debit, date: gregDate(2026, 3, 5)),
            Transaction(accountId: UUID(), amount: money(9_999), direction: .credit, date: gregDate(2026, 3, 6)), // credit ignored
            Transaction(accountId: UUID(), amount: money(4_000), direction: .debit, date: gregDate(2026, 4, 5)),  // outside window
            Transaction(accountId: UUID(), amount: Money(amountMinor: 7_000, currency: .usd), direction: .debit, date: gregDate(2026, 3, 7)), // other currency
        ]
        let sadaqah = [SadaqahEntry(kind: .sadaqah, amount: money(2_000), date: gregDate(2026, 3, 10))]
        let progress = scheduler.progress(for: env, transactions: txns, sadaqah: sadaqah)
        XCTAssertEqual(progress.committed.amountMinor, 5_000)   // 3.000 debit + 2.000 sadaqah only
    }

    // MARK: - Envelope scheduling (Hijri-derived windows)

    func testRamadanWindowSpansAFullHijriMonth() {
        let scheduler = EnvelopeScheduler()
        guard let range = scheduler.dateRange(for: .ramadan, onOrAfter: gregDate(2026, 1, 1)) else {
            return XCTFail("expected a Ramadan window")
        }
        let span = range.upperBound.timeIntervalSince(range.lowerBound) / 86_400
        // A Hijri month is 29–30 days.
        XCTAssertGreaterThan(span, 27)
        XCTAssertLessThan(span, 31)
        // The window is in the future relative to the reference.
        XCTAssertGreaterThanOrEqual(range.upperBound, gregDate(2026, 1, 1))
    }

    func testEidWindowIsSingleDay() {
        let scheduler = EnvelopeScheduler()
        guard let range = scheduler.dateRange(for: .eidAlFitr, onOrAfter: gregDate(2026, 1, 1)) else {
            return XCTFail("expected an Eid window")
        }
        let span = range.upperBound.timeIntervalSince(range.lowerBound) / 86_400
        XCTAssertLessThan(span, 1.01)
    }

    func testCustomSeasonHasNoDerivedWindow() {
        XCTAssertNil(EnvelopeScheduler().dateRange(for: .custom))
        XCTAssertNil(EnvelopeScheduler().makeEnvelope(season: .custom, name: "x", target: money(1)))
    }

    // MARK: - Nisab: lower-of gold/silver (ZakatView uses the LOWER threshold)

    func testSilverNisabIsLowerThanGoldAtTypicalPrices() {
        // Gold ~25.000/g → 85 g = 2_125.000. Silver ~0.300/g → 595 g = 178.500. Silver is far lower.
        let gold = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        let silver = MetalPrice(metal: .silver, pricePerGramMinor: 300, currency: omr)
        let goldNisab = gold.nisabValue!.amountMinor
        let silverNisab = silver.nisabValue!.amountMinor
        XCTAssertEqual(goldNisab, 2_125_000)
        XCTAssertEqual(silverNisab, 178_500)
        XCTAssertLessThan(silverNisab, goldNisab)
        // The view picks the LOWER of the two — that is the silver nisab here.
        XCTAssertEqual(min(goldNisab, silverNisab), silverNisab)
    }

    func testLowerSilverNisabDetectsLiabilityGoldAloneMisses() {
        // Wealth = 200.000 OMR. Above the silver nisab (178.500) but below the gold nisab (2_125.000):
        // using gold alone would MISS the liability; the lower-of correctly detects it.
        let gold = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        let silver = MetalPrice(metal: .silver, pricePerGramMinor: 300, currency: omr)
        let lowerNisab = min(gold.nisabValue!.amountMinor, silver.nisabValue!.amountMinor)
        let calc = ZakatCalculator()

        let goldOnly = calc.compute(ZakatInput(currency: omr, cashAndEquivalentsMinor: 200_000,
                                               metalsValueMinor: 0, nisabValueMinor: gold.nisabValue!.amountMinor))
        XCTAssertFalse(goldOnly.meetsNisab, "Gold-only threshold under-detects zakat liability.")

        let lowerOf = calc.compute(ZakatInput(currency: omr, cashAndEquivalentsMinor: 200_000,
                                              metalsValueMinor: 0, nisabValueMinor: lowerNisab))
        XCTAssertTrue(lowerOf.meetsNisab, "The lower silver nisab must catch the liability.")
        XCTAssertGreaterThan(lowerOf.zakatDue.amountMinor, 0)
    }

    // MARK: - Gold goal progress

    func testGoldGoalProgressFromWeight() throws {
        let goal = GoldGoal(name: "100g gold", metal: .gold, targetMilligrams: 100_000)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        let p = try XCTUnwrap(GoldGoalProgress(goal: goal, price: price, savedMilligrams: 25_000)) // 25 g saved
        XCTAssertEqual(p.progressBasisPoints, 2_500)        // 25%
        XCTAssertEqual(p.remainingMilligrams, 75_000)
        XCTAssertEqual(p.savedValue.amountMinor, 625_000)   // 25 g * 25.000/g
        XCTAssertEqual(p.targetValue.amountMinor, 2_500_000)
    }

    func testGoldGoalProgressFromCashConvertsToWeight() {
        let goal = GoldGoal(name: "100g gold", metal: .gold, targetMilligrams: 100_000)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        // 625.000 OMR cash = 625_000 baisa → / 25.000 per g = 25 g.
        let p = GoldGoalProgress(goal: goal, price: price, savedCash: money(625_000))
        XCTAssertNotNil(p)
        XCTAssertEqual(p?.savedMilligrams, 25_000)
        XCTAssertEqual(p?.progressBasisPoints, 2_500)
    }

    func testGoldGoalCashProgressRejectsMismatchedCurrency() {
        let goal = GoldGoal(name: "g", metal: .gold, targetMilligrams: 100_000)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        let p = GoldGoalProgress(goal: goal, price: price, savedCash: Money(amountMinor: 1_000, currency: .usd))
        XCTAssertNil(p)
    }

    func testGoldGoalTargetWeightFromTola() {
        // 5 tola target → 5 * 11_664 mg = 58_320 mg.
        let goal = GoldGoal(name: "5 tola", metal: .gold, targetWeightMilliUnits: 5_000, unit: .tola)
        XCTAssertEqual(goal.targetMilligrams, 58_320)
    }

    // MARK: - M-06: absurd/corrupt metal figures must never trap Int64 multiplies

    func testNisabValueOverflowReturnsNilNotTrap() {
        let absurd = MetalPrice(metal: .gold, pricePerGramMinor: Int64.max, currency: omr)
        XCTAssertNil(absurd.nisabValue, "85_000 mg × Int64.max overflows — must return nil, never trap")
        XCTAssertNil(absurd.nisabValue(milligrams: 85_000))
        // Realistic prices unaffected.
        let normal = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        XCTAssertEqual(normal.nisabValue?.amountMinor, 2_125_000)
        XCTAssertEqual(normal.nisabValue(milligrams: 85_000)?.amountMinor, 2_125_000)
    }

    func testGoldGoalTargetValueOverflowReturnsNilNotTrap() {
        let goal = GoldGoal(name: "huge", metal: .gold, targetMilligrams: Int64.max)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        XCTAssertNil(goal.targetValue(at: price), "Int64.max mg × price overflows — nil, never trap")
    }

    func testGoldGoalProgressOverflowSaturatesNotTrap() throws {
        let goal = GoldGoal(name: "huge", metal: .gold, targetMilligrams: Int64.max)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        // Valuations inside progress saturate at Int64.max instead of trapping mid-init.
        let p = try XCTUnwrap(GoldGoalProgress(goal: goal, price: price, savedMilligrams: Int64.max))
        XCTAssertEqual(p.targetValue.amountMinor, Int64.max)
    }

    func testGoldGoalCashProgressOverflowReturnsNil() {
        let goal = GoldGoal(name: "g", metal: .gold, targetMilligrams: 100_000)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        // savedCash × 1000 overflows → nil (this initializer is already failable), never a trap.
        XCTAssertNil(GoldGoalProgress(goal: goal, price: price, savedCash: money(Int64.max)))
    }

    func testGoldGoalWeightUnitInitOverflowSaturates() {
        let goal = GoldGoal(name: "huge", metal: .gold, targetWeightMilliUnits: Int64.max, unit: .tola)
        XCTAssertEqual(goal.targetMilligrams, Int64.max, "checked multiply saturates instead of trapping")
        let holding = MetalHolding(metal: .gold, weightMilliUnits: Int64.max, unit: .tola)
        XCTAssertEqual(holding.weightMilligrams, Int64.max)
    }

    func testZakatMetalsValueSaturatesInsteadOfTrapping() {
        // Each holding values at 9e15 minor (product 9e18 stays within Int64, so `value(at:)` succeeds);
        // 1_100 of them sum past Int64.max — the running `+=` used to trap; it now saturates.
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 1_000_000, currency: omr)
        let big = MetalHolding(metal: .gold, weightMilligrams: 9_000_000_000_000, purityPerMille: 1000)
        let holdings = Array(repeating: big, count: 1_100)
        let total = ZakatCalculator().metalsValueMinor(holdings: holdings, prices: [price], currency: omr)
        XCTAssertEqual(total, Int64.max, "saturated, not trapped")
    }

    // MARK: - Hijri-month report grouping (display only; sums match Gregorian)

    func testHijriMonthBreakdownGroupsAndPreservesTotals() {
        let svc = ReportingService()
        // Three debits across two months in early 2026.
        let txns = [
            Transaction(accountId: UUID(), amount: money(1_000), direction: .debit, date: gregDate(2026, 2, 1)),
            Transaction(accountId: UUID(), amount: money(2_000), direction: .debit, date: gregDate(2026, 2, 2)),
            Transaction(accountId: UUID(), amount: money(5_000), direction: .debit, date: gregDate(2026, 5, 1)),
            Transaction(accountId: UUID(), amount: money(9_999), direction: .credit, date: gregDate(2026, 2, 3)), // credit excluded
        ]
        let groups = svc.hijriMonthBreakdown(currency: omr, transactions: txns)
        // Total across all groups equals the Gregorian debit total (display grouping changes labels only).
        let grandTotal = groups.reduce(Int64(0)) { $0 + $1.total.amountMinor }
        XCTAssertEqual(grandTotal, 8_000)
        // Newest Hijri month first.
        XCTAssertTrue(zip(groups, groups.dropFirst()).allSatisfy {
            ($0.hijriYear, $0.hijriMonth) >= ($1.hijriYear, $1.hijriMonth)
        })
    }

    func testHijriMonthBreakdownExcludesOtherCurrency() {
        let svc = ReportingService()
        let txns = [
            Transaction(accountId: UUID(), amount: money(1_000), direction: .debit, date: gregDate(2026, 2, 1)),
            Transaction(accountId: UUID(), amount: Money(amountMinor: 2_000, currency: .usd), direction: .debit, date: gregDate(2026, 2, 1)),
        ]
        let groups = svc.hijriMonthBreakdown(currency: omr, transactions: txns)
        XCTAssertEqual(groups.reduce(Int64(0)) { $0 + $1.total.amountMinor }, 1_000)
    }

    // MARK: - J3-05: hijriMonthBreakdown's filter mirrors ReportingService.report exactly

    func testHijriMonthBreakdownExcludesExcludedDeclinedAndTransferDebits() {
        let svc = ReportingService()
        let transferCategory = UUID()
        let excluded = Transaction(accountId: UUID(), amount: money(5_000), direction: .debit,
                                   date: gregDate(2026, 2, 2), excludedFromReports: true)
        let declined = Transaction(accountId: UUID(), amount: money(7_000), direction: .debit,
                                   date: gregDate(2026, 2, 3), status: .declined)
        let transfer = Transaction(accountId: UUID(), amount: money(9_000), direction: .debit,
                                   date: gregDate(2026, 2, 4), categoryId: transferCategory)
        let txns = [
            Transaction(accountId: UUID(), amount: money(1_000), direction: .debit, date: gregDate(2026, 2, 1)),
            excluded, declined, transfer,
        ]
        let groups = svc.hijriMonthBreakdown(currency: omr, transactions: txns, transferCategoryIds: [transferCategory])
        XCTAssertEqual(
            groups.reduce(Int64(0)) { $0 + $1.total.amountMinor }, 1_000,
            "excludedFromReports, .declined, and a transfer-category debit must all be excluded, matching report()"
        )
    }
}
