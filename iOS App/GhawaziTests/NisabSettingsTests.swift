// S12 — editable niṣāb weights: the persisted store and the MetalPrice.nisabValue(milligrams:) overload
// that routes the user's grams through the threshold math (integer minor units, no Double).
import XCTest
@testable import Ghawazi

@MainActor
final class NisabSettingsTests: XCTestCase {

    private func freshDefaults() -> UserDefaults {
        let suite = "test.nisab.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    func testDefaultsAreClassicalWeights() {
        let store = NisabSettingsStore(defaults: freshDefaults())
        XCTAssertEqual(store.goldMilligrams, NisabThreshold.goldMilligrams)     // 85 g
        XCTAssertEqual(store.silverMilligrams, NisabThreshold.silverMilligrams) // 595 g
        XCTAssertFalse(store.isCustomized)
    }

    func testSetPersistsAcrossStoreInstances() {
        let defaults = freshDefaults()
        let store = NisabSettingsStore(defaults: defaults)
        store.setGoldMilligrams(87_500)   // 87.5 g
        XCTAssertEqual(store.goldMilligrams, 87_500)
        XCTAssertTrue(store.isCustomized)
        let reloaded = NisabSettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.goldMilligrams, 87_500)
    }

    func testResetRestoresDefaults() {
        let store = NisabSettingsStore(defaults: freshDefaults())
        store.setGoldMilligrams(50_000)
        store.setSilverMilligrams(700_000)
        store.reset()
        XCTAssertEqual(store.goldMilligrams, NisabThreshold.goldMilligrams)
        XCTAssertEqual(store.silverMilligrams, NisabThreshold.silverMilligrams)
        XCTAssertFalse(store.isCustomized)
    }

    func testMilligramsForMetal() {
        let store = NisabSettingsStore(defaults: freshDefaults())
        XCTAssertEqual(store.milligrams(for: .gold), store.goldMilligrams)
        XCTAssertEqual(store.milligrams(for: .silver), store.silverMilligrams)
        XCTAssertNil(store.milligrams(for: .platinum), "platinum does not anchor the nisab")
    }

    func testEditableNisabValueMatchesDefaultAtClassicalWeight() {
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_500, currency: .omr)  // OMR 25.500/g
        XCTAssertEqual(price.nisabValue(milligrams: NisabThreshold.goldMilligrams), price.nisabValue)
    }

    func testEditableNisabValueScalesWithGrams() {
        let price = MetalPrice(metal: .gold, pricePerGramMinor: 25_500, currency: .omr)
        // 100 g × 25.500 = OMR 2550.000 → 2_550_000 minor.
        XCTAssertEqual(price.nisabValue(milligrams: 100_000)?.amountMinor, 2_550_000)
    }

    func testEditableNisabValueGuards() {
        let gold = MetalPrice(metal: .gold, pricePerGramMinor: 25_500, currency: .omr)
        XCTAssertNil(gold.nisabValue(milligrams: 0), "non-positive grams → nil")
        let platinum = MetalPrice(metal: .platinum, pricePerGramMinor: 30_000, currency: .omr)
        XCTAssertNil(platinum.nisabValue(milligrams: 85_000), "non-anchor metal → nil")
    }

    // S12 — the grams→milligrams parser must accept native Arabic digits (core market) and reject junk.
    func testGramsParsingHandlesArabicDigitsAndRejectsJunk() {
        XCTAssertEqual(NisabWeightsEditorView.gramsToMilligrams("85"), 85_000)
        XCTAssertEqual(NisabWeightsEditorView.gramsToMilligrams("87.5"), 87_500)
        XCTAssertEqual(NisabWeightsEditorView.gramsToMilligrams("٨٥"), 85_000)        // Arabic-Indic whole
        XCTAssertEqual(NisabWeightsEditorView.gramsToMilligrams("٨٥٫٥"), 85_500)      // Arabic decimal mark ٫
        XCTAssertEqual(NisabWeightsEditorView.gramsToMilligrams("85,5"), 85_500)      // comma decimal
        XCTAssertNil(NisabWeightsEditorView.gramsToMilligrams("+85"), "leading sign rejected")
        XCTAssertNil(NisabWeightsEditorView.gramsToMilligrams("85.5555"), ">3 decimals rejected")
        XCTAssertNil(NisabWeightsEditorView.gramsToMilligrams("abc"))
        XCTAssertNil(NisabWeightsEditorView.gramsToMilligrams(""))
    }
}
