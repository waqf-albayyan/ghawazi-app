// LP-3 — ParseResult.missingFields migration + ParseLayer/ParsedFieldKind scaffolding.
// Proves: the new field defaults to empty (every pre-existing construction site is unaffected), it
// round-trips through Codable (including a legacy payload with no `missingFields` key), and all four
// copy helpers (withCategory, withProvenance, replacingRequiredFields, boostedToHigh) preserve it —
// the landmine called out in docs/Plans/2026-07-27-layered-parser-spec.md §3.1.
import XCTest
@testable import Ghawazi

final class ParseResultMigrationTests: XCTestCase {

    // MARK: - Default

    func testMissingFieldsDefaultsToEmpty() {
        let result = makeResult()
        XCTAssertTrue(result.missingFields.isEmpty)
    }

    func testExistingConstructionSitesUnaffected() {
        // Mirrors the pre-LP-3 call shape (no missingFields argument) used throughout the codebase —
        // must still compile and produce the same field values as before.
        let result = ParseResult(
            rawMessage: "Your account was debited OMR 5.500",
            senderId: "BankMuscat-OM",
            bankId: "bank_muscat",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 5500, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSinceReferenceDate: 0), confidence: .high)
        )
        XCTAssertEqual(result.missingFields, [])
        XCTAssertEqual(result.overallConfidence.level, .high)
    }

    // MARK: - Explicit value preserved by direct construction

    func testExplicitMissingFieldsPreserved() {
        let result = makeResult(missingFields: [.institution, .balance])
        XCTAssertEqual(result.missingFields, [.institution, .balance])
    }

    // MARK: - Copy-helper round trip (spec §3.1's landmine)

    func testCopyHelpersPreserveMissingFields() {
        let r = makeResult(missingFields: [.institution, .balance])

        XCTAssertEqual(r.withCategory(ParsedField(value: nil, confidence: .low)).missingFields, r.missingFields)
        XCTAssertEqual(r.withProvenance(.heuristic).missingFields, r.missingFields)
        XCTAssertEqual(r.replacingRequiredFields().missingFields, r.missingFields)
        XCTAssertEqual(r.boostedToHigh().missingFields, r.missingFields)
    }

    func testCopyHelpersPreserveEmptyMissingFields() {
        let r = makeResult()

        XCTAssertTrue(r.withCategory(ParsedField(value: nil, confidence: .low)).missingFields.isEmpty)
        XCTAssertTrue(r.withProvenance(.exactSender).missingFields.isEmpty)
        XCTAssertTrue(r.replacingRequiredFields(amount: ParsedField(value: r.amount.value, confidence: .high)).missingFields.isEmpty)
        XCTAssertTrue(r.boostedToHigh().missingFields.isEmpty)
    }

    func testReplacingRequiredFieldsPreservesMissingFieldsWhileChangingValues() {
        // Guards against a helper that resets missingFields as a side effect of changing an unrelated field.
        let r = makeResult(missingFields: [.merchant])
        let boosted = r.replacingRequiredFields(direction: ParsedField(value: .credit, confidence: .high))
        XCTAssertEqual(boosted.direction.value, .credit)
        XCTAssertEqual(boosted.missingFields, [.merchant])
    }

    // MARK: - Codable round trip

    func testMissingFieldsCodableRoundTrip() throws {
        let result = makeResult(missingFields: [.accountRef, .institution])
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(ParseResult.self, from: data)
        XCTAssertEqual(decoded.missingFields, result.missingFields)
        XCTAssertEqual(decoded, result)
    }

    func testLegacyPayloadWithoutMissingFieldsKeyDecodesToEmptySet() throws {
        let result = makeResult(missingFields: [.balance])
        var data = try JSONEncoder().encode(result)

        // Simulate a payload written before this migration: strip the key entirely rather than
        // encoding an empty array, so decodeIfPresent's absence branch is actually exercised.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "missingFields"))
        data = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(ParseResult.self, from: data)
        XCTAssertEqual(decoded.missingFields, [])
        // Everything else must still decode correctly — this isn't a lossy fallback for the whole type.
        XCTAssertEqual(decoded.amount.value, result.amount.value)
        XCTAssertEqual(decoded.overallConfidence.level, result.overallConfidence.level)
    }

    // MARK: - ParseLayer

    func testParseLayerScoreTable() {
        XCTAssertEqual(ParseLayer.anchored.score, 0.80, accuracy: 0.0001)
        XCTAssertEqual(ParseLayer.keyword.score, 0.60, accuracy: 0.0001)
        XCTAssertEqual(ParseLayer.positional.score, 0.50, accuracy: 0.0001)
        XCTAssertEqual(ParseLayer.salvage.score, 0.35, accuracy: 0.0001)
    }

    func testParseLayerScoreBandsUnderDefaultThresholds() {
        // The banding this scaffolding is built on: anchored auto-accepts, salvage always reviews.
        XCTAssertEqual(ParseLayer.anchored.confidence.level, .high)
        XCTAssertEqual(ParseLayer.keyword.confidence.level, .medium)
        XCTAssertEqual(ParseLayer.positional.confidence.level, .medium)
        XCTAssertEqual(ParseLayer.salvage.confidence.level, .low)
    }

    func testParseLayerOrderingWeakestToStrongest() {
        XCTAssertLessThan(ParseLayer.salvage, ParseLayer.positional)
        XCTAssertLessThan(ParseLayer.positional, ParseLayer.keyword)
        XCTAssertLessThan(ParseLayer.keyword, ParseLayer.anchored)
    }

    // MARK: - ParsedFieldKind

    func testParsedFieldKindRequiredSet() {
        XCTAssertEqual(ParsedFieldKind.required, [.amount, .direction, .date])
    }

    func testParsedFieldKindLocalizationKeyFormat() {
        for kind in ParsedFieldKind.allCases {
            XCTAssertEqual(kind.localizationKey, "parse.missing.\(kind.rawValue)")
        }
    }

    func testParsedFieldKindAllCasesCount() {
        // Guards against silently adding a case (e.g. a new extractable field) without updating
        // any dependent table — mirrors the existing allCases-count guard pattern in this test target.
        XCTAssertEqual(ParsedFieldKind.allCases.count, 7)
    }

    // MARK: - Helpers

    private func makeResult(missingFields: Set<ParsedFieldKind> = []) -> ParseResult {
        ParseResult(
            rawMessage: "Your account was debited OMR 5.500",
            senderId: "BankMuscat-OM",
            bankId: "bank_muscat",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 5500, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSinceReferenceDate: 0), confidence: .high),
            missingFields: missingFields
        )
    }
}
