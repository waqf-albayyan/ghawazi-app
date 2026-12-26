// v0.4.4-alpha — deterministic merchant normalization.
// Done-when (this half): known merchant aliases normalize deterministically.
import XCTest
@testable import Ghawazi

final class MerchantNormalizerTests: XCTestCase {

    private let normalizer = MerchantNormalizer()

    // MARK: - Known aliases map to a canonical name

    func testKnownAliasesNormalize() {
        XCTAssertEqual(normalizer.normalize("LULU HYPERMARKET BARKA OM"), "Lulu Hypermarket")
        XCTAssertEqual(normalizer.normalize("Lulu"), "Lulu Hypermarket")
        XCTAssertEqual(normalizer.normalize("OMAN OIL STN 14"), "OmanOil")
        XCTAssertEqual(normalizer.normalize("OMANOIL"), "OmanOil")
        XCTAssertEqual(normalizer.normalize("CARREFOUR CITY CENTRE"), "Carrefour")
        XCTAssertEqual(normalizer.normalize("Apple.com/bill"), "Apple", "punctuation folds to token boundaries")
    }

    func testMatchingIsCaseAndDiacriticInsensitive() {
        XCTAssertEqual(normalizer.normalize("carrefour"), "Carrefour")
        XCTAssertEqual(normalizer.normalize("  cArReFoUr  muscat "), "Carrefour")
    }

    // MARK: - Token boundaries prevent false matches

    func testTokenBoundariesPreventFalseMatches() {
        // "OMANTEL" is its own brand — it must not be swallowed by an "OMAN …" merchant, and a generic
        // "OMAN …" string that is not a known brand matches nothing (no alias is a token-run of it).
        XCTAssertEqual(normalizer.normalize("OMANTEL PREPAID"), "Omantel")
        XCTAssertEqual(normalizer.normalize("OMAN GENERAL TRADING LLC"), "OMAN GENERAL TRADING LLC", "unknown → cleaned passthrough (casing preserved)")
    }

    // MARK: - Unknown merchants get a light cleanup, casing preserved

    func testUnknownMerchantCleanup() {
        XCTAssertEqual(normalizer.normalize("  Some   Local  Shop "), "Some Local Shop")
        XCTAssertEqual(normalizer.normalize("Corner Café"), "Corner Café", "original casing/diacritics kept")
    }

    func testEmptyInput() {
        XCTAssertEqual(normalizer.normalize(""), "")
        XCTAssertEqual(normalizer.normalize("    "), "")
    }

    // MARK: - Optional convenience

    func testOptionalConvenience() {
        XCTAssertNil(normalizer.normalize(nil))
        XCTAssertNil(normalizer.normalize("   " as String?))
        XCTAssertEqual(normalizer.normalize("LULU" as String?), "Lulu Hypermarket")
    }

    // MARK: - Custom rules

    func testCustomRulesAreUsed() {
        let custom = MerchantNormalizer(rules: [MerchantNormalizer.Rule("Acme Co", ["ACME", "ACME CORP"])])
        XCTAssertEqual(custom.normalize("payment to ACME CORP ref 9"), "Acme Co")
        XCTAssertEqual(custom.normalize("LULU"), "LULU", "default rules don't leak into a custom table")
    }

    // MARK: - Determinism

    func testNormalizationIsDeterministic() {
        let input = "LULU HYPERMARKET SEEB"
        XCTAssertEqual(normalizer.normalize(input), normalizer.normalize(input))
    }

    // MARK: - Expanded alias table (v0.11.3 — Oman/Gulf + global)

    func testExpandedAliasesNormalize() {
        XCTAssertEqual(normalizer.normalize("NESTO HYPERMARKET WADI KABIR"), "Nesto")
        XCTAssertEqual(normalizer.normalize("THE SULTAN CENTER QURUM"), "Sultan Center")
        XCTAssertEqual(normalizer.normalize("TSC"), "Sultan Center")
        XCTAssertEqual(normalizer.normalize("CAREEM RIDE OM"), "Careem")
        XCTAssertEqual(normalizer.normalize("UBER TRIP"), "Uber")
        XCTAssertEqual(normalizer.normalize("VODAFONE OMAN"), "Vodafone")
        XCTAssertEqual(normalizer.normalize("NETFLIX.COM"), "Netflix")
        XCTAssertEqual(normalizer.normalize("GOOGLE PLAY APPS"), "Google")
        XCTAssertEqual(normalizer.normalize("COSTA COFFEE MUSCAT"), "Costa Coffee")
        XCTAssertEqual(normalizer.normalize("DOMINOS PIZZA SEEB"), "Domino's")
        XCTAssertEqual(normalizer.normalize("MUSCAT PHARMACY AL KHUWAIR"), "Muscat Pharmacy")
    }

    func testShortAliasesOnlyMatchWholeTokens() {
        // "TSC"/"SPAR" must match only as standalone tokens, never as a substring of a longer word.
        XCTAssertEqual(normalizer.normalize("ARTSCAPE STUDIO"), "ARTSCAPE STUDIO")  // 'TSC' inside ARTSCAPE
        XCTAssertEqual(normalizer.normalize("SPARKLE LAUNDRY"), "SPARKLE LAUNDRY")  // 'SPAR' inside SPARKLE
    }
}
