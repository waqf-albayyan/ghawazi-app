// Category 1 — deterministic logic behind the ZakatView additions (NF-087/089/092/094, PE-001).
//
// The view itself is SwiftUI, but every figure it shows is computed by pure services. These tests pin
// the exact arithmetic the view performs so the on-screen numbers stay correct: the full zakatable base
// (NF-089), the zakat-payment progress / remaining (NF-092), and the binding nisab anchor (NF-094).
import XCTest
@testable import Ghawazi

final class ZakatViewLogicTests: XCTestCase {

    private let calc = ZakatCalculator()
    private let sadaqahService = SadaqahService()
    private let omr = Currency.omr

    // MARK: - NF-089: full zakatable base (cash + metals + other − deductible debts)

    func testFullBaseIncludesOtherAssetsAndDeductsDebts() {
        // 10.000 cash + 5.000 metals + 3.000 other − 2.000 debts = 16.000 net base, nisab 1.000.
        let input = ZakatInput(
            currency: omr,
            cashAndEquivalentsMinor: 10_000,
            metalsValueMinor: 5_000,
            otherZakatableMinor: 3_000,
            deductibleLiabilitiesMinor: 2_000,
            nisabValueMinor: 1_000
        )
        let r = calc.compute(input)
        XCTAssertEqual(r.netZakatableBase.amountMinor, 16_000)
        XCTAssertEqual(r.zakatDue.amountMinor, 400)   // 2.5% of 16.000
    }

    func testDeductibleDebtsCanDropBaseBelowNisab() {
        // Debts wipe out the base → below nisab → no zakat (deductions clamp at zero, never negative).
        let input = ZakatInput(
            currency: omr,
            cashAndEquivalentsMinor: 1_000,
            deductibleLiabilitiesMinor: 5_000,
            nisabValueMinor: 800
        )
        let r = calc.compute(input)
        XCTAssertEqual(r.netZakatableBase.amountMinor, 0)
        XCTAssertFalse(r.meetsNisab)
        XCTAssertEqual(r.zakatDue.amountMinor, 0)
    }

    // MARK: - NF-092: zakat-payment progress against the year's obligation

    /// Mirrors the view's `zakatProgressView` math: paid is clamped to due, remaining = max(0, due−paid).
    private func progress(dueMinor: Int64, paidMinor: Int64) -> (fraction: Double, remainingMinor: Int64, complete: Bool) {
        let paid = min(paidMinor, dueMinor)
        let remaining = max(0, dueMinor - paidMinor)
        let fraction = dueMinor > 0 ? Double(paid) / Double(dueMinor) : 0
        return (fraction, remaining, remaining == 0)
    }

    func testProgressHalfPaid() {
        let p = progress(dueMinor: 400, paidMinor: 200)
        XCTAssertEqual(p.remainingMinor, 200)
        XCTAssertEqual(p.fraction, 0.5, accuracy: 0.0001)
        XCTAssertFalse(p.complete)
    }

    func testProgressOverpaidClampsToComplete() {
        // Paying more than due must not overfill the bar nor show negative remaining.
        let p = progress(dueMinor: 400, paidMinor: 600)
        XCTAssertEqual(p.remainingMinor, 0)
        XCTAssertEqual(p.fraction, 1.0, accuracy: 0.0001)
        XCTAssertTrue(p.complete)
    }

    func testZakatPaidThisYearFeedsProgress() {
        // The view sources `paid` from SadaqahService.zakatPaid; a zakat + zakatAlFitr entry both count.
        let entries = [
            SadaqahEntry(kind: .zakat, amount: Money(amountMinor: 150, currency: omr), date: Date()),
            SadaqahEntry(kind: .zakatAlFitr, amount: Money(amountMinor: 50, currency: omr), date: Date()),
            SadaqahEntry(kind: .sadaqah, amount: Money(amountMinor: 999, currency: omr), date: Date())
        ]
        let paid = sadaqahService.zakatPaid(entries: entries, currency: omr)
        XCTAssertEqual(paid.amountMinor, 200)   // voluntary sadaqah excluded
        let p = progress(dueMinor: 400, paidMinor: paid.amountMinor)
        XCTAssertEqual(p.remainingMinor, 200)
    }

    // MARK: - NF-094: binding nisab anchor is the lower of gold/silver

    /// Mirrors the view's `bindingNisabMetal` selection.
    private func bindingAnchor(gold: MetalPrice?, silver: MetalPrice?) -> PreciousMetal? {
        func positive(_ p: MetalPrice?) -> Int64? {
            guard let v = p?.nisabValue?.amountMinor, v > 0 else { return nil }
            return v
        }
        let g = positive(gold)
        let s = positive(silver)
        switch (g, s) {
        case let (.some(gv), .some(sv)): return sv <= gv ? .silver : .gold
        case (.some, .none): return .gold
        case (.none, .some): return .silver
        default: return nil
        }
    }

    func testSilverIsTheBindingAnchorWhenCheaper() {
        // Gold 25.500/g → nisab 85g ≈ 2167.500; silver 0.300/g → 595g ≈ 178.500. Silver is lower → binds.
        let gold = MetalPrice(metal: .gold, pricePerGramMinor: 25_500, currency: omr)
        let silver = MetalPrice(metal: .silver, pricePerGramMinor: 300, currency: omr)
        XCTAssertEqual(bindingAnchor(gold: gold, silver: silver), .silver)
        // and the nisabMinor the view uses is the min of the two:
        let nisab = [gold.nisabValue?.amountMinor, silver.nisabValue?.amountMinor].compactMap { $0 }.min()
        XCTAssertEqual(nisab, silver.nisabValue?.amountMinor)
    }

    func testSingleAnchorBindsAlone() {
        let gold = MetalPrice(metal: .gold, pricePerGramMinor: 25_500, currency: omr)
        XCTAssertEqual(bindingAnchor(gold: gold, silver: nil), .gold)
        XCTAssertNil(bindingAnchor(gold: nil, silver: nil))
    }

    // MARK: - NF-087: nisab-crossing detection (the predicate that drives the auto-start prompt)

    func testNisabCrossingMeetsNisabTriggersPrompt() {
        // Wealth above the nisab while the hawl clock is unstarted → the view offers to start it.
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 5_000, nisabValueMinor: 1_000)
        let r = calc.compute(input)
        XCTAssertTrue(r.meetsNisab)   // view: hawlStart == nil && meetsNisab → show prompt
    }

    func testBelowNisabDoesNotTriggerPrompt() {
        let input = ZakatInput(currency: omr, cashAndEquivalentsMinor: 500, nisabValueMinor: 1_000)
        let r = calc.compute(input)
        XCTAssertFalse(r.meetsNisab)
    }
}
