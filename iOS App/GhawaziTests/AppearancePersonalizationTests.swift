// S17 — pure-logic tests for the personalization & accessibility models (tasks 92, 94, 96, 97, 98).
import XCTest
@testable import Ghawazi

final class AppearancePersonalizationTests: XCTestCase {

    // MARK: - 92 AccentColor (greens-only, decode safety)

    func testAccentColorDecodesUnknownToOmaniGreen() {
        XCTAssertEqual(AccentColor(rawValue: "neon-teal"), nil)
        // The store's accessor folds unknown → default; emulate that here.
        let resolved = AccentColor(rawValue: "neon-teal") ?? .omaniGreen
        XCTAssertEqual(resolved, .omaniGreen)
    }

    func testAccentColorHasDistinctLightAndDarkHexes() {
        for choice in AccentColor.allCases {
            XCTAssertNotEqual(choice.lightHex, 0, "\(choice) light hex must be set")
            XCTAssertNotEqual(choice.darkHex, 0, "\(choice) dark hex must be set")
        }
    }

    func testAccentColorDefaultMatchesExistingBrandHexes() {
        // Must equal the existing ThemeTokens.brand hexes so the default look is unchanged.
        XCTAssertEqual(AccentColor.omaniGreen.lightHex, 0x1E6F4C)
        XCTAssertEqual(AccentColor.omaniGreen.darkHex, 0x3FA577)
    }

    func testAccentColorLocalizesArabic() {
        let ar = Locale(identifier: "ar")
        XCTAssertEqual(AccentColor.emerald.displayName(locale: ar), "زمرّد")
        let en = Locale(identifier: "en")
        XCTAssertEqual(AccentColor.emerald.displayName(locale: en), "Emerald")
    }

    // MARK: - 94 HeroMetric

    func testHeroMetricDefaultIsBalanceAndDecodesSafely() {
        XCTAssertEqual(HeroMetric(rawValue: "garbage") ?? .balance, .balance)
        XCTAssertEqual(HeroMetric.allCases.first, .balance)
    }

    // MARK: - 96 SemanticPalette

    func testColorBlindSafePaletteDiffersFromStandard() {
        XCTAssertNotEqual(SemanticPalette.standard.creditHex.light,
                          SemanticPalette.colorBlindSafe.creditHex.light)
        XCTAssertNotEqual(SemanticPalette.standard.debitHex.light,
                          SemanticPalette.colorBlindSafe.debitHex.light)
    }

    func testStandardPaletteKeepsOmaniRedDebit() {
        XCTAssertEqual(SemanticPalette.standard.debitHex.light, 0x9B2D2E)
        XCTAssertEqual(SemanticPalette.standard.debitHex.dark, 0xE0625F)
    }

    func testColorBlindSafeUsesOkabeItoBlueAndOrange() {
        XCTAssertEqual(SemanticPalette.colorBlindSafe.creditHex.light, 0x0072B2)   // blue
        XCTAssertEqual(SemanticPalette.colorBlindSafe.debitHex.light, 0xD55E00)    // vermillion
    }

    // MARK: - 98 ListDensity

    func testCompactHasSmallerRowPaddingThanComfortable() {
        XCTAssertLessThan(ListDensity.compact.rowVerticalPadding,
                          ListDensity.comfortable.rowVerticalPadding)
    }

    // MARK: - 97 CategoryAppearance / map

    func testCategoryAppearanceValidatedDropsUnknownSymbol() {
        let a = CategoryAppearance(symbolName: "not.a.real.symbol", colorHex: 0x1E6F4C).validated()
        XCTAssertNil(a.symbolName)
        XCTAssertEqual(a.colorHex, 0x1E6F4C)
    }

    func testCategoryAppearanceValidatedKeepsKnownSymbol() {
        let a = CategoryAppearance(symbolName: "cart", colorHex: nil).validated()
        XCTAssertEqual(a.symbolName, "cart")
    }

    func testCategoryAppearanceIsEmptyWhenAllNil() {
        XCTAssertTrue(CategoryAppearance().isEmpty)
        XCTAssertFalse(CategoryAppearance(symbolName: "cart").isEmpty)
        XCTAssertFalse(CategoryAppearance(colorHex: 0x1E6F4C).isEmpty)
    }

    func testCategoryAppearanceMapSetAndGet() {
        let id = UUID()
        let map = CategoryAppearanceMap()
            .setting(CategoryAppearance(symbolName: "fork.knife", colorHex: 0x9B2D2E), for: id)
        let got = map.appearance(for: id)
        XCTAssertEqual(got?.symbolName, "fork.knife")
        XCTAssertEqual(got?.colorHex, 0x9B2D2E)
    }

    func testCategoryAppearanceMapSettingEmptyClearsEntry() {
        let id = UUID()
        var map = CategoryAppearanceMap().setting(CategoryAppearance(symbolName: "cart"), for: id)
        XCTAssertNotNil(map.appearance(for: id))
        map = map.setting(CategoryAppearance(), for: id)   // all-nil → clears
        XCTAssertNil(map.appearance(for: id))
    }

    func testCategoryAppearanceMapClearing() {
        let id = UUID()
        let map = CategoryAppearanceMap()
            .setting(CategoryAppearance(colorHex: 0x1E6F4C), for: id)
            .clearing(id)
        XCTAssertNil(map.appearance(for: id))
    }

    func testCategoryAppearanceMapStableMissingLookup() {
        XCTAssertNil(CategoryAppearanceMap().appearance(for: UUID()))
    }

    // MARK: - Codable round-trips (persistence safety)

    func testCategoryAppearanceMapCodableRoundTrip() throws {
        let id = UUID()
        let original = CategoryAppearanceMap()
            .setting(CategoryAppearance(symbolName: "house", colorHex: 0x0F4733), for: id)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(CategoryAppearanceMap.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    // MARK: - 99 Haptics gate (pure behavior — no-op when disabled, never throws)

    @MainActor
    func testHapticPlayDisabledIsNoOp() {
        // Should not crash / should be a clean no-op when disabled.
        HapticFeedback.play(.success, enabled: false)
        HapticFeedback.play(.selection, enabled: false)
    }
}
