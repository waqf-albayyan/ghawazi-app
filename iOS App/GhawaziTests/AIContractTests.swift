// v0.13.6 — the strict machine-readable AI contract: schema validity, tolerant decoding, regex bridge.
import XCTest
@testable import Ghawazi

final class AIContractTests: XCTestCase {

    // MARK: - Every contract schema is valid JSON (it is sent verbatim to the model's structured output)

    func testAllSchemasAreValidJSON() throws {
        let schemas = [
            AIContract.extract.jsonSchema,
            AIContract.validate.jsonSchema,
            AIContract.normalizeMerchant.jsonSchema,
            AIContract.suggestRegex.jsonSchema,
            AIContract.categorizeSchema(categoryIds: ["a", "b"]),
        ]
        for schema in schemas {
            let data = Data(schema.utf8)
            XCTAssertNoThrow(try JSONSerialization.jsonObject(with: data), "schema is not valid JSON: \(schema)")
        }
    }

    func testCategorizeSchemaBindsTheCandidateIdsPlusNone() {
        let schema = AIContract.categorizeSchema(categoryIds: ["x", "y"])
        XCTAssertTrue(schema.contains("\"x\""))
        XCTAssertTrue(schema.contains("\"y\""))
        XCTAssertTrue(schema.contains("\"none\""))
    }

    // MARK: - Tolerant decoding

    func testDecodeCategoryReply() {
        let reply = AIContract.decode(AIContract.CategoryReply.self, from: #"{"categoryId":"abc","confidence":"high"}"#)
        XCTAssertEqual(reply?.categoryId, "abc")
        XCTAssertEqual(reply?.confidence, "high")
    }

    func testDecodeReturnsNilOnMalformedJSON() {
        XCTAssertNil(AIContract.decode(AIContract.CategoryReply.self, from: "not json at all"))
        XCTAssertNil(AIContract.decode(AIContract.CategoryReply.self, from: #"{"categoryId":"abc"}"#)) // missing field
    }

    func testStripCodeFenceHandlesJSONFence() {
        let fenced = "```json\n{\"canonical\":\"Lulu\",\"confidence\":\"high\"}\n```"
        let reply = AIContract.decode(AIContract.MerchantReply.self, from: fenced)
        XCTAssertEqual(reply?.canonical, "Lulu")
    }

    func testDecodeExtractionParsesThroughDeterministicConverters() {
        let json = #"{"amount":"12.500","direction":"debit","date":"03/03/2026 10:00","merchant":"MEGA MART"}"#
        let extraction = AIContract.decodeExtraction(json)
        XCTAssertNotNil(extraction)
        XCTAssertEqual(extraction?.direction, .debit)
        XCTAssertEqual(extraction?.amount?.amountMinor, 12_500)   // OMR 3-decimals: 12.500 → 12500 baisa
        XCTAssertNotNil(extraction?.date)
        XCTAssertEqual(extraction?.merchant, "MEGA MART")
    }

    func testDecodeExtractionRejectsAnEmptyTransaction() {
        // An OTP / non-transaction yields empty fields → no extraction (degrades to "unreadable").
        let json = #"{"amount":"","direction":"","date":"","merchant":""}"#
        XCTAssertNil(AIContract.decodeExtraction(json))
    }

    // MARK: - RegexSuggestion (AI-recommended regex + training-share payload)

    func testRegexSuggestionValidatesPatterns() {
        let good = RegexSuggestion(amountPattern: #"debited\s+([\d.]+)"#, language: .english, transactionType: .debit)
        XCTAssertTrue(good.patternsAreValid)

        let bad = RegexSuggestion(amountPattern: "([unclosed", language: .english, transactionType: .debit)
        XCTAssertFalse(bad.patternsAreValid)
        XCTAssertNil(bad.toCustomTemplate(name: "bad"))
    }

    func testRegexSuggestionBridgesToWorkingCustomTemplate() throws {
        let suggestion = RegexSuggestion(
            amountPattern: #"debited\s+([\d.]+)"#,
            defaultDirection: .debit,
            language: .english,
            transactionType: .debit
        )
        let template = try XCTUnwrap(suggestion.toCustomTemplate(name: "Test"))
        let raw = "Your card was debited 5.000 on 01/01/2026 12:00."
        let result = template.extract(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.amount.value?.amountMinor, 5_000)
        XCTAssertEqual(result?.direction.value, .debit)
    }

    func testRegexSuggestionRoundTripsThroughItsOwnSchemaShape() throws {
        // The decoder must accept exactly the shape suggestRegex's schema asks the model to emit.
        let json = """
        {"amountPattern":"([\\\\d.]+)","language":"mixed","transactionType":"credit","defaultDirection":"credit"}
        """
        let suggestion = try XCTUnwrap(AIContract.decodeRegexSuggestion(json))
        XCTAssertEqual(suggestion.language, .mixed)
        XCTAssertEqual(suggestion.transactionType, .credit)
        XCTAssertEqual(suggestion.defaultDirection, .credit)
    }

    // MARK: - AI-1: AIKnownFields, ParsedFieldKind.aiExtractable, and the tolerant optional decode

    func testAIKnownFieldsNoneIsEmpty() {
        XCTAssertTrue(AIContract.AIKnownFields.none.isEmpty)
        XCTAssertTrue(AIContract.AIKnownFields().isEmpty)
    }

    func testAIKnownFieldsWithAnyFieldSetIsNotEmpty() {
        XCTAssertFalse(AIContract.AIKnownFields(amount: "5.000").isEmpty)
        XCTAssertFalse(AIContract.AIKnownFields(merchant: "LULU").isEmpty)
    }

    func testAIExtractableIsExactlyTheFourFieldsAiExtractCanRecover() {
        XCTAssertEqual(ParsedFieldKind.aiExtractable, [.amount, .direction, .date, .merchant])
        XCTAssertFalse(ParsedFieldKind.aiExtractable.contains(.institution),
                       "institution is resolved by SenderResolver, never by ai-extract")
        XCTAssertFalse(ParsedFieldKind.aiExtractable.contains(.accountRef))
        XCTAssertFalse(ParsedFieldKind.aiExtractable.contains(.balance))
    }

    func testExtractionReplyDecodesWithFieldsMissing() throws {
        // AI-1: a reply that only answered "merchant" (the other three were already known, so the
        // server's schema-constrained reply omits them) must still decode — not throw/return nil.
        let json = #"{"merchant":"LULU"}"#
        let reply = try XCTUnwrap(AIContract.decode(AIContract.ExtractionReply.self, from: json))
        XCTAssertEqual(reply.merchant, "LULU")
        XCTAssertNil(reply.amount)
        XCTAssertNil(reply.direction)
        XCTAssertNil(reply.date)
    }

    func testDecodeExtractionToleratesAllFieldsAbsent() {
        // Every field omitted (the "everything already known, model asked for nothing" reply shape)
        // degrades to the same "no extraction" outcome an all-empty reply always has.
        XCTAssertNil(AIContract.decodeExtraction("{}"))
    }

    // MARK: - AI-1: ParseResult.aiKnownFields / aiMissingFields

    private func makeResult(
        amount: ParsedField<Money> = ParsedField(value: nil, confidence: .low),
        direction: ParsedField<TransactionDirection> = ParsedField(value: nil, confidence: .low),
        date: ParsedField<Date> = ParsedField(value: nil, confidence: .low),
        merchant: ParsedField<String> = ParsedField(value: nil, confidence: .low)
    ) -> ParseResult {
        ParseResult(rawMessage: "x", importSource: .manual, amount: amount, direction: direction,
                   date: date, merchant: merchant)
    }

    func testAiKnownFieldsReflectsExtractedValuesOnly() {
        let result = makeResult(
            amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high)
        )
        let known = result.aiKnownFields
        XCTAssertEqual(known.amount, "5.000")
        XCTAssertEqual(known.currency, "OMR")
        XCTAssertEqual(known.direction, "debit")
        XCTAssertNil(known.date, "date was never extracted")
        XCTAssertNil(known.merchant)
    }

    func testAiKnownDateKeepsNoFractionalSecondsInWirePayload() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-09T20:30:00Z"))
            .addingTimeInterval(0.875)
        let known = makeResult(date: ParsedField(value: date, confidence: .high)).aiKnownFields
        let expected = "2026-10-09T20:30:00Z"
        XCTAssertEqual(known.date, expected)
        XCTAssertFalse(try XCTUnwrap(known.date).contains("."))
        let wire = try JSONEncoder().encode(known)
        let decoded = try JSONDecoder().decode(AIContract.AIKnownFields.self, from: wire)
        XCTAssertEqual(decoded.date, expected)
    }

    func testAiMissingFieldsIsEmptyWhenEverythingExtracted() {
        let result = makeResult(
            amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSince1970: 0), confidence: .high),
            merchant: ParsedField(value: "LULU", confidence: .high)
        )
        XCTAssertTrue(result.aiMissingFields.isEmpty)
    }

    func testAiMissingFieldsListsOnlyTheUnextractedFields() {
        let result = makeResult(
            amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSince1970: 0), confidence: .high)
            // merchant left nil
        )
        XCTAssertEqual(result.aiMissingFields, [.merchant])
    }

    func testAiKnownAndMissingArePartitionsOfAiExtractable() {
        // For every field in `aiExtractable`, it is either known (non-nil string) or missing — never both,
        // never neither.
        let result = makeResult(
            amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high)
        )
        let known = result.aiKnownFields
        let missing = result.aiMissingFields
        XCTAssertTrue(missing.contains(.direction))
        XCTAssertTrue(missing.contains(.date))
        XCTAssertTrue(missing.contains(.merchant))
        XCTAssertFalse(missing.contains(.amount), "amount was extracted — must not also be missing")
        XCTAssertNotNil(known.amount)
    }
}
