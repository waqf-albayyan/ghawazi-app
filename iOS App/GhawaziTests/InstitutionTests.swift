// Institution — a typed bank/financial-institution identity added alongside every deterministic
// template the parser ships, plus `.unknown` for a transaction/account whose bank could not be
// identified (instead of a nil/blank field). Proves: Codable round-trip, bilingual display names,
// that an unresolvable-sender parse resolves to `.unknown` via `Institution.resolve(bankId:)`, and
// that `.unknown` (and `.other`) can never collide with a real shipped `BankTemplate`'s `bankId`.
import XCTest
@testable import Ghawazi

final class InstitutionTests: XCTestCase {

    // MARK: - Codable round trip (persistence safety)

    func testUnknownRoundTripsThroughCodable() throws {
        let data = try JSONEncoder().encode(Institution.unknown)
        let decoded = try JSONDecoder().decode(Institution.self, from: data)
        XCTAssertEqual(decoded, .unknown)
        // The wire format is the bare raw string — verifies no accidental wrapping/renaming that would
        // corrupt an already-persisted `"unknown"` value.
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertEqual(json, "\"unknown\"")
    }

    func testEveryCaseRoundTripsThroughCodable() throws {
        for institution in Institution.allCases {
            let data = try JSONEncoder().encode(institution)
            let decoded = try JSONDecoder().decode(Institution.self, from: data)
            XCTAssertEqual(decoded, institution)
        }
    }

    func testUnknownRoundTripsAsParseResultBankIdString() {
        // `ParseResult.bankId` stays `String?` — this proves the raw value itself round-trips through
        // that existing field type without any type change, migration, or data loss.
        let rawValue = Institution.unknown.rawValue
        XCTAssertEqual(Institution(rawValue: rawValue), .unknown)
    }

    // MARK: - Display name (both languages, MSA Arabic)

    func testUnknownDisplayNameEnglish() {
        XCTAssertEqual(Institution.unknown.localizedName(locale: Locale(identifier: "en")), "Unknown")
    }

    func testUnknownDisplayNameArabic() {
        XCTAssertEqual(Institution.unknown.localizedName(locale: Locale(identifier: "ar")), "غير معروف")
    }

    func testKnownBankDisplayNameBothLanguages() {
        // Spot check one real bank alongside `.unknown` so this isn't testing `.unknown` in isolation.
        XCTAssertEqual(Institution.bankMuscat.localizedName(locale: Locale(identifier: "en")), "Bank Muscat")
        XCTAssertEqual(Institution.bankMuscat.localizedName(locale: Locale(identifier: "ar")), "بنك مسقط")
    }

    func testEveryCaseHasANonEmptyDisplayNameInBothLanguages() {
        for institution in Institution.allCases {
            XCTAssertFalse(institution.localizedName(locale: Locale(identifier: "en")).isEmpty)
            XCTAssertFalse(institution.localizedName(locale: Locale(identifier: "ar")).isEmpty)
        }
    }

    // MARK: - resolve(bankId:) — the honest-attribution seam

    func testResolveNilBankIdIsUnknown() {
        XCTAssertEqual(Institution.resolve(bankId: nil), .unknown)
    }

    func testResolveUnrecognizedBankIdIsUnknown() {
        XCTAssertEqual(Institution.resolve(bankId: "some-bank-that-does-not-exist"), .unknown)
    }

    func testResolveKnownBankIdMatchesTheRightCase() {
        XCTAssertEqual(Institution.resolve(bankId: "bank-muscat"), .bankMuscat)
        XCTAssertEqual(Institution.resolve(bankId: "alizz"), .alizz)
    }

    /// The requested "unresolvable-sender parse attributes `.unknown`" behavior, proven against the
    /// REAL shipped generic-bank tier (`GenericBankTemplate`) rather than a hypothetical: per its own
    /// doc comment, `bankId` is stamped only for known-sender drift and stays `nil` for an unknown
    /// sender — this test proves that nil composes with `Institution.resolve(bankId:)` to produce the
    /// honest `.unknown` label instead of leaving the caller with a blank field. Uses a synthetic
    /// message authored for this test (not a Fixtures/ redacted sample).
    func testUnresolvableSenderParseAttributesUnknownViaGenericTier() throws {
        let generic = GenericBankTemplate()
        let message = "OMR 8.250 debited from card 4321. Balance OMR 40.000"
        let result = try XCTUnwrap(
            generic.parse(rawMessage: message, senderId: nil, source: .shortcutsSMS, bankId: nil)
        )
        XCTAssertNil(result.bankId, "the generic tier never guesses a bank from content alone")
        XCTAssertEqual(Institution.resolve(bankId: result.bankId), .unknown)
    }

    /// The same seam applied to a `ParseResult` built directly with no `bankId` at all (e.g. manual
    /// entry, or any other construction site that never resolved a sender) — `.unknown` is the honest
    /// answer, never a crash or a blank institution.
    func testParseResultWithNoBankIdResolvesToUnknown() {
        let result = ParseResult(
            rawMessage: "Manually entered transaction",
            bankId: nil,
            importSource: .manual,
            amount: ParsedField(value: Money(amountMinor: 1_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSinceReferenceDate: 0), confidence: .high)
        )
        XCTAssertEqual(Institution.resolve(bankId: result.bankId), .unknown)
    }

    // MARK: - `.unknown` is a label, never a template key

    func testUnknownAndOtherAreNotKnownBankTemplates() {
        XCTAssertFalse(Institution.unknown.isKnownBankTemplate)
        XCTAssertFalse(Institution.other.isKnownBankTemplate)
    }

    func testEveryRealBankCaseIsAKnownBankTemplate() {
        for institution in Institution.allCases where institution != .unknown && institution != .other {
            XCTAssertTrue(institution.isKnownBankTemplate)
        }
    }

    /// Guards the actual invariant the task cares about: no shipped `BankTemplate`'s `bankId` ever
    /// equals `.unknown` or `.other`'s raw value, so `Institution.unknown`/`.other` can never be chosen
    /// by sender resolution or template lookup — they cannot change which regex runs.
    func testNoShippedBankTemplateBankIdCollidesWithUnknownOrOther() {
        let templates: [BankTemplate] = [
            BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(), BankNizwaTemplate(),
            DhofarTemplate(), SoharInternationalTemplate(), ThawaniTemplate(), OmanNetBillTemplate()
        ]
        for template in templates {
            XCTAssertNotEqual(template.bankId, Institution.unknown.rawValue,
                               "\(type(of: template)) must never claim the 'unknown' id")
            XCTAssertNotEqual(template.bankId, Institution.other.rawValue,
                               "\(type(of: template)) must never claim the 'other' id")
        }
    }

    /// Every shipped `BankTemplate`'s `bankId` is captured by exactly one non-`unknown`/`other`
    /// `Institution` case — proves the raw values chosen for `Institution` actually mirror the parser's
    /// real ids (this is what caught `dhofar` needing `"bank-dhofar"`, not `"dhofar"`, during authoring).
    func testEveryShippedBankTemplateBankIdMapsToAKnownInstitutionCase() {
        let templates: [BankTemplate] = [
            BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(), BankNizwaTemplate(),
            DhofarTemplate(), SoharInternationalTemplate(), ThawaniTemplate(), OmanNetBillTemplate()
        ]
        for template in templates {
            let resolved = Institution.resolve(bankId: template.bankId)
            XCTAssertTrue(resolved.isKnownBankTemplate,
                          "\(type(of: template))'s bankId '\(template.bankId)' did not resolve to a known Institution case")
        }
    }

    // MARK: - Regression guard

    func testAllCasesCount() {
        // Guards against silently adding a case without updating the tests/report that depend on the
        // exact set (mirrors the existing allCases-count guard pattern in this test target).
        XCTAssertEqual(Institution.allCases.count, 10)
    }
}
