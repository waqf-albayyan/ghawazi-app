// S17 — income tax (gross → net) on SalaryProfile: flat rate, optional progressive brackets, and the
// re-anchoring of plannable onto net take-home. Pure Domain math, integer minor units, deterministic.
import XCTest
@testable import Ghawazi

final class SalaryTaxTests: XCTestCase {

    private func profile(gross: Int64, taxRateBps: Int? = nil, brackets: [TaxBracket]? = nil, bufferBps: Int? = nil) -> SalaryProfile {
        SalaryProfile(amountMinor: gross, currency: .omr, payday: 25,
                      bufferBps: bufferBps, taxRateBps: taxRateBps, taxBrackets: brackets)
    }

    func testNoTaxNetEqualsGross() {
        let p = profile(gross: 1_000_000)
        XCTAssertEqual(p.taxMinor, 0)
        XCTAssertEqual(p.netMinor, 1_000_000)
        XCTAssertEqual(p.netTakeHome, p.amount)
    }

    func testFlatRateDeductsFromGross() {
        let p = profile(gross: 1_000_000, taxRateBps: 1000)   // 10%
        XCTAssertEqual(p.taxMinor, 100_000)
        XCTAssertEqual(p.netMinor, 900_000)
    }

    func testFlatRateRoundsHalfUp() {
        // 333 × 1500bps = 499_500; /10_000 = 49.95 → round half up → 50.
        let p = profile(gross: 333, taxRateBps: 1500)
        XCTAssertEqual(p.taxMinor, 50)
    }

    func testProgressiveBracketsTakePrecedenceOverFlatRate() {
        let brackets = [TaxBracket(lowerBoundMinor: 0, rateBps: 0),
                        TaxBracket(lowerBoundMinor: 500_000, rateBps: 2000)]   // 20% above 500
        let p = profile(gross: 1_000_000, taxRateBps: 5000, brackets: brackets)  // flat 50% ignored
        // band 0–500k @ 0% = 0; band 500k–1M (500k) @ 20% = 100_000.
        XCTAssertEqual(p.taxMinor, 100_000)
    }

    func testProgressivePartialTopBand() {
        let brackets = [TaxBracket(lowerBoundMinor: 0, rateBps: 0),
                        TaxBracket(lowerBoundMinor: 500_000, rateBps: 2000)]
        let p = profile(gross: 600_000, brackets: brackets)
        XCTAssertEqual(p.taxMinor, 20_000)   // 100k @ 20%
    }

    func testGrossBelowFirstThresholdIsUntaxed() {
        let brackets = [TaxBracket(lowerBoundMinor: 0, rateBps: 0),
                        TaxBracket(lowerBoundMinor: 500_000, rateBps: 2000)]
        XCTAssertEqual(profile(gross: 400_000, brackets: brackets).taxMinor, 0)
    }

    func testEmptyBracketsNormalizeToNilAndFallBackToFlat() {
        let p = SalaryProfile(amountMinor: 1_000_000, currency: .omr, payday: 25,
                              taxRateBps: 1000, taxBrackets: [])
        XCTAssertNil(p.taxBrackets, "an empty bracket array normalizes to nil")
        XCTAssertEqual(p.taxMinor, 100_000)  // uses the flat 10%
    }

    func testBracketsStoredSortedAscending() {
        let p = profile(gross: 1_000_000, brackets: [
            TaxBracket(lowerBoundMinor: 500_000, rateBps: 2000),
            TaxBracket(lowerBoundMinor: 0, rateBps: 0)
        ])
        XCTAssertEqual(p.taxBrackets?.map(\.lowerBoundMinor), [0, 500_000])
    }

    func testPlannableAppliesTaxThenBuffer() {
        // gross 1,000,000; tax 10% → net 900,000; buffer 10% of net → 810,000.
        let p = profile(gross: 1_000_000, taxRateBps: 1000, bufferBps: 1000)
        XCTAssertEqual(p.netMinor, 900_000)
        XCTAssertEqual(p.plannableMinor, 810_000)
    }

    func testNoTaxNoBufferPlannableEqualsGross() {
        XCTAssertEqual(profile(gross: 750_000).plannableMinor, 750_000)
    }

    func testTaxNeverExceedsGross() {
        let p = profile(gross: 1_000, taxRateBps: 10_000)   // 100%
        XCTAssertEqual(p.taxMinor, 1_000)
        XCTAssertEqual(p.netMinor, 0)
    }

    func testCodableRoundTripWithTax() throws {
        let p = profile(gross: 1_000_000, taxRateBps: 1500, bufferBps: 500)
        let decoded = try JSONDecoder().decode(SalaryProfile.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(decoded, p)
    }

    func testBackwardCompatibleDecodeWithoutTaxFields() throws {
        // A profile written before S17 omits the tax keys (synthesized Codable uses encodeIfPresent);
        // it must still decode, with nil tax fields.
        let noTax = profile(gross: 1_000_000)
        let json = String(data: try JSONEncoder().encode(noTax), encoding: .utf8)!
        XCTAssertFalse(json.contains("taxRateBps"), "nil tax fields are omitted, so old payloads stay valid")
        let decoded = try JSONDecoder().decode(SalaryProfile.self, from: Data(json.utf8))
        XCTAssertNil(decoded.taxRateBps)
        XCTAssertEqual(decoded.taxMinor, 0)
    }

    // MARK: - M-07: huge gross must not trap the tax multiplies

    func testFlatTaxOnHugeGrossDoesNotTrap() {
        // Int64.max × 1000 bps overflows; the checked multiply clamps tax to the gross (fail-safe:
        // the true tax never exceeds gross at a ≤100% rate) instead of trapping.
        let p = profile(gross: Int64.max, taxRateBps: 1000)
        XCTAssertEqual(p.taxMinor, Int64.max)
        XCTAssertEqual(p.netMinor, 0, "net stays ≥ 0 under the overflow clamp")
        XCTAssertGreaterThanOrEqual(p.plannableMinor, 0)
    }

    func testProgressiveTaxOnHugeGrossDoesNotTrap() {
        let brackets = [TaxBracket(lowerBoundMinor: 0, rateBps: 2000)]
        let p = profile(gross: Int64.max, brackets: brackets)
        // band = gross; band × 2000 bps overflows → band tax clamps to the band. No trap, net ≥ 0.
        XCTAssertEqual(p.taxMinor, Int64.max)
        XCTAssertEqual(p.netMinor, 0)
    }

    func testOrdinaryTaxValuesUnchangedByOverflowGuards() {
        // Sanity: the guards must not perturb realistic figures.
        XCTAssertEqual(profile(gross: 1_000_000, taxRateBps: 1000).taxMinor, 100_000)
        let brackets = [TaxBracket(lowerBoundMinor: 0, rateBps: 0),
                        TaxBracket(lowerBoundMinor: 500_000, rateBps: 2000)]
        XCTAssertEqual(profile(gross: 600_000, brackets: brackets).taxMinor, 20_000)
    }
}
