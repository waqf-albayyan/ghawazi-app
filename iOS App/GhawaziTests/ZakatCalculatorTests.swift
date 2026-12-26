// Category 1 — deterministic zakat / nisab / metal-valuation logic (pure, integer minor units).
import XCTest
@testable import Ghawazi

final class ZakatCalculatorTests: XCTestCase {

    private let calc = ZakatCalculator()
    private let omr = Currency.omr

    // MARK: - Rate & basic computation

    func testZakatIs2Point5PercentOfNetBase() {
        // 10.000 OMR base, well above a 1.000 nisab → 2.5% = 0.250 OMR = 250 baisa.
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 10_000, nisabValueMinor: 1_000)
        let r = calc.compute(input)
        XCTAssertTrue(r.meetsNisab)
        XCTAssertEqual(r.zakatDue.amountMinor, 250)
        XCTAssertEqual(r.netZakatableBase.amountMinor, 10_000)
        XCTAssertEqual(r.grossAssets.amountMinor, 10_000)
    }

    func testBelowNisabYieldsZeroZakat() {
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 500, nisabValueMinor: 1_000)
        let r = calc.compute(input)
        XCTAssertFalse(r.meetsNisab)
        XCTAssertEqual(r.zakatDue.amountMinor, 0)
    }

    func testExactlyAtNisabIsDue() {
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 1_000, nisabValueMinor: 1_000)
        let r = calc.compute(input)
        XCTAssertTrue(r.meetsNisab)
        XCTAssertEqual(r.zakatDue.amountMinor, 25)   // 2.5% of 1.000
    }

    func testUnconfiguredNisabFailsSafeToNotDue() {
        // nisabValueMinor = 0 means "no price set" — never charge on an unknown threshold.
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 1_000_000, nisabValueMinor: 0)
        let r = calc.compute(input)
        XCTAssertFalse(r.meetsNisab)
        XCTAssertEqual(r.zakatDue.amountMinor, 0)
    }

    func testLiabilitiesDeductFromBaseAndFloorAtZero() {
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 10_000,
                               deductibleLiabilitiesMinor: 4_000, nisabValueMinor: 1_000)
        let r = calc.compute(input)
        XCTAssertEqual(r.netZakatableBase.amountMinor, 6_000)
        XCTAssertEqual(r.zakatDue.amountMinor, 150)   // 2.5% of 6.000

        // Liabilities exceeding assets floor the net base at zero (no negative zakat).
        let overdrawn = ZakatInput(currency: omr, cashAndEquivalentsMinor: 1_000,
                                   deductibleLiabilitiesMinor: 5_000, nisabValueMinor: 500)
        let r2 = calc.compute(overdrawn)
        XCTAssertEqual(r2.netZakatableBase.amountMinor, 0)
        XCTAssertEqual(r2.zakatDue.amountMinor, 0)
    }

    func testGrossCombinesCashMetalsAndOther() {
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 1_000,
                               metalsValueMinor: 2_000, otherZakatableMinor: 3_000, nisabValueMinor: 1_000)
        let r = calc.compute(input)
        XCTAssertEqual(r.grossAssets.amountMinor, 6_000)
        XCTAssertEqual(r.zakatDue.amountMinor, 150)
    }

    // MARK: - Integer division never over-charges (rounds down)

    func testZakatRoundsDownDeterministically() {
        // 1.001 OMR base = 1001 baisa; 2.5% = 25.025 → integer floor = 25 baisa.
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 1_001, nisabValueMinor: 1_000)
        XCTAssertEqual(calc.compute(input).zakatDue.amountMinor, 25)
    }

    // MARK: - Metal valuation feeding the base

    func testMetalsValueHonorsPurityAndPrice() {
        // 100 g of 22-carat (916) gold at 25.000 OMR/g of fine gold.
        let holding = MetalHolding(metal: .gold, weightMilligrams: 100_000, purityPerMille: 916)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_000, currency: omr)
        // fine = 100_000 * 916 / 1000 = 91_600 mg = 91.6 g → value = 91_600 * 25_000 / 1000 = 2_290_000 baisa.
        let minor = calc.metalsValueMinor(holdings: [holding], prices: [price], currency: omr)
        XCTAssertEqual(minor, 2_290_000)
    }

    func testNonZakatableHoldingExcludedFromMetalsValue() {
        let zakatable = MetalHolding(metal: .gold, weightMilligrams: 10_000, isZakatable: true)
        let exempt = MetalHolding(metal: .gold, weightMilligrams: 10_000, isZakatable: false)
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 1_000, currency: omr)
        let minor = calc.metalsValueMinor(holdings: [zakatable, exempt], prices: [price], currency: omr)
        XCTAssertEqual(minor, 10_000)   // only the zakatable 10 g counted (10 g * 1.000/g)
    }

    func testMissingPriceMetalIsReported() {
        let silver = MetalHolding(metal: .silver, weightMilligrams: 100_000)
        let goldPrice = MetalPrice(metal: .gold, pricePerGramMinor: 1_000, currency: omr)
        XCTAssertEqual(calc.metalsMissingPrice(holdings: [silver], prices: [goldPrice], currency: omr), [.silver])
        // and the silver value is simply skipped (not crashed / not mis-priced)
        XCTAssertEqual(calc.metalsValueMinor(holdings: [silver], prices: [goldPrice], currency: omr), 0)
    }

    func testPriceInWrongCurrencyIsIgnored() {
        let holding = MetalHolding(metal: .gold, weightMilligrams: 10_000)
        let usdPrice = MetalPrice(metal: .gold, pricePerGramMinor: 1_000, currency: .usd)
        XCTAssertEqual(calc.metalsValueMinor(holdings: [holding], prices: [usdPrice], currency: omr), 0)
    }

    // MARK: - Nisab threshold from a manual price

    func testGoldNisabValueIs85GramsAtPrice() {
        // 85 g gold at 30.000 OMR/g → 85 * 30.000 = 2550.000 OMR = 2_550_000 baisa.
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 30_000, currency: omr)
        XCTAssertEqual(price.nisabValue?.amountMinor, 2_550_000)
    }

    func testSilverNisabValueIs595Grams() {
        let price = MetalPrice(metal: .silver, pricePerGramMinor: 300, currency: omr)
        // 595 g * 0.300/g = 178.500 OMR = 178_500 baisa.
        XCTAssertEqual(price.nisabValue?.amountMinor, 178_500)
    }

    func testPlatinumHasNoNisab() {
        let price = MetalPrice(metal: .platinum, pricePerGramMinor: 10_000, currency: omr)
        XCTAssertNil(price.nisabValue)
    }

    // MARK: - Weight-unit conversion (no Double)

    func testTroyOunceConversionToMilligrams() {
        // 1.000 troy oz = 31.103 g = 31_103 mg.
        let h = MetalHolding(metal: .gold, weightMilliUnits: 1_000, unit: .troyOunce)
        XCTAssertEqual(h.weightMilligrams, 31_103)
    }

    func testTolaConversionToMilligrams() {
        let h = MetalHolding(metal: .gold, weightMilliUnits: 1_000, unit: .tola)
        XCTAssertEqual(h.weightMilligrams, 11_664)
    }
}
