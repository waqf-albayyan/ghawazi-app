// Verifies v0.1.3 domain models: ImportSource, ParseResult, ReviewItem,
// BalanceSnapshot, Liability, Rule — raw-value stability and ParseResult confidence derivation.
import XCTest
@testable import Ghawazi

final class RemainingModelTests: XCTestCase {

    // MARK: - ImportSource

    func testImportSourceRawValues() {
        XCTAssertEqual(ImportSource.shortcutsSMS.rawValue, "shortcutsSMS")
        XCTAssertEqual(ImportSource.manual.rawValue,       "manual")
        XCTAssertEqual(ImportSource.csv.rawValue,          "csv")
        XCTAssertEqual(ImportSource.email.rawValue,        "email")
        XCTAssertEqual(ImportSource.statement.rawValue,    "statement")
        XCTAssertEqual(ImportSource.receiptScan.rawValue,  "receiptScan")
    }

    func testImportSourceAllCasesCount() {
        // Guards against accidentally adding a case without a raw-value test.
        XCTAssertEqual(ImportSource.allCases.count, 6)
    }

    func testImportSourceCodableRoundTrip() throws {
        for source in ImportSource.allCases {
            let data = try JSONEncoder().encode(source)
            let decoded = try JSONDecoder().decode(ImportSource.self, from: data)
            XCTAssertEqual(decoded, source)
        }
    }

    // MARK: - ParsedField

    func testParsedFieldExtractedFlag() {
        let present = ParsedField(value: "Carrefour", confidence: .high)
        XCTAssertTrue(present.isExtracted)

        let absent = ParsedField<String>(value: nil, confidence: .low)
        XCTAssertFalse(absent.isExtracted)
    }

    func testParsedFieldCodableRoundTrip() throws {
        let field = ParsedField(value: "Carrefour", confidence: Confidence(level: .medium, score: 0.65))
        let data = try JSONEncoder().encode(field)
        let decoded = try JSONDecoder().decode(ParsedField<String>.self, from: data)
        XCTAssertEqual(decoded.value, field.value)
        XCTAssertEqual(decoded.confidence.level, field.confidence.level)
    }

    // MARK: - ParseResult — per-field confidence and overallConfidence derivation

    func testParseResultOverallConfidenceIsWeakestRequired() {
        let result = makeParseResult(
            amountScore: 1.0,
            directionScore: 1.0,
            dateScore: 0.4   // low confidence on date drags overall down
        )
        XCTAssertEqual(result.overallConfidence.level, .low)
        XCTAssertEqual(result.overallConfidence.score, 0.4, accuracy: 0.0001)
    }

    func testParseResultOverallConfidenceHighWhenAllHigh() {
        let result = makeParseResult(amountScore: 1.0, directionScore: 0.9, dateScore: 0.85)
        XCTAssertEqual(result.overallConfidence.level, .high)
    }

    func testParseResultOverallConfidenceMediumBand() {
        let result = makeParseResult(amountScore: 1.0, directionScore: 0.7, dateScore: 0.6)
        XCTAssertEqual(result.overallConfidence.level, .medium)
    }

    func testParseResultHasRequiredFields() {
        let full = makeParseResult(amountScore: 1.0, directionScore: 1.0, dateScore: 1.0)
        XCTAssertTrue(full.hasRequiredFields)
    }

    func testParseResultMissingRequiredFieldFails() {
        // Amount field has nil value
        let result = ParseResult(
            rawMessage: "test",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: nil, confidence: .low),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(), confidence: .high)
        )
        XCTAssertFalse(result.hasRequiredFields)
    }

    func testParseResultPerFieldConfidenceIsIndependent() {
        let result = makeParseResult(amountScore: 0.95, directionScore: 0.5, dateScore: 1.0)
        XCTAssertEqual(result.amount.confidence.score,    0.95, accuracy: 0.001)
        XCTAssertEqual(result.direction.confidence.score, 0.5,  accuracy: 0.001)
        XCTAssertEqual(result.date.confidence.score,      1.0,  accuracy: 0.001)
    }

    // MARK: - ReviewStatus

    func testReviewStatusRawValues() {
        XCTAssertEqual(ReviewStatus.pending.rawValue,   "pending")
        XCTAssertEqual(ReviewStatus.confirmed.rawValue, "confirmed")
        XCTAssertEqual(ReviewStatus.corrected.rawValue, "corrected")
        XCTAssertEqual(ReviewStatus.dismissed.rawValue, "dismissed")
    }

    // MARK: - ReviewItem

    func testReviewItemDefaultIsPending() {
        let item = ReviewItem(transactionId: UUID(), parseResult: makeParseResult())
        XCTAssertTrue(item.isPending)
        XCTAssertFalse(item.isResolved)
    }

    func testReviewItemResolvedAfterConfirm() {
        var item = ReviewItem(transactionId: UUID(), parseResult: makeParseResult())
        item.status = .confirmed
        XCTAssertFalse(item.isPending)
        XCTAssertTrue(item.isResolved)
    }

    // MARK: - BalanceSnapshot

    func testBalanceSnapshotFields() {
        let accountId = UUID()
        let balance = Money(amountMinor: 150_000, currency: .omr)  // OMR 150.000
        let now = Date()
        let snap = BalanceSnapshot(accountId: accountId, balance: balance, capturedAt: now, source: .shortcutsSMS)

        XCTAssertEqual(snap.accountId, accountId)
        XCTAssertEqual(snap.balance.amountMinor, 150_000)
        XCTAssertEqual(snap.source, .shortcutsSMS)
    }

    func testBalanceSnapshotCodableRoundTrip() throws {
        let snap = BalanceSnapshot(
            accountId: UUID(),
            balance: Money(amountMinor: 5000, currency: .omr),
            capturedAt: Date(timeIntervalSinceReferenceDate: 0),
            source: .shortcutsSMS
        )
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BalanceSnapshot.self, from: try encoder.encode(snap))
        XCTAssertEqual(decoded, snap)
    }

    // MARK: - LiabilityType

    func testLiabilityTypeRawValues() {
        XCTAssertEqual(LiabilityType.creditCard.rawValue,  "creditCard")
        XCTAssertEqual(LiabilityType.installment.rawValue, "installment")
        XCTAssertEqual(LiabilityType.loan.rawValue,        "loan")
        XCTAssertEqual(LiabilityType.other.rawValue,       "other")
    }

    func testLiabilityDefaultsToNotSettled() {
        let l = Liability(
            name: "MacBook Plan",
            type: .installment,
            totalAmount: Money(amountMinor: 600_000, currency: .omr),
            remainingAmount: Money(amountMinor: 400_000, currency: .omr)
        )
        XCTAssertFalse(l.isSettled)
        XCTAssertNil(l.accountId)
    }

    // MARK: - RuleType

    func testRuleTypeRawValues() {
        XCTAssertEqual(RuleType.merchantToCategory.rawValue, "merchantToCategory")
        XCTAssertEqual(RuleType.senderToAccount.rawValue,    "senderToAccount")
    }

    func testRuleDefaults() {
        let r = Rule(type: .merchantToCategory, pattern: "Carrefour", categoryId: UUID())
        XCTAssertTrue(r.isUserDefined)
        XCTAssertEqual(r.priority, 0)
        XCTAssertNil(r.accountId)
    }

    // MARK: - Helpers

    private func makeParseResult(
        amountScore: Double = 1.0,
        directionScore: Double = 1.0,
        dateScore: Double = 1.0
    ) -> ParseResult {
        ParseResult(
            rawMessage: "Your account was debited OMR 5.500",
            senderId: "BankMuscat-OM",
            bankId: "bank_muscat",
            importSource: .shortcutsSMS,
            amount: ParsedField(
                value: Money(amountMinor: 5500, currency: .omr),
                confidence: Confidence(level: amountScore >= 0.8 ? .high : amountScore >= 0.5 ? .medium : .low, score: amountScore)
            ),
            direction: ParsedField(
                value: .debit,
                confidence: Confidence(level: directionScore >= 0.8 ? .high : directionScore >= 0.5 ? .medium : .low, score: directionScore)
            ),
            date: ParsedField(
                value: Date(timeIntervalSinceReferenceDate: 0),
                confidence: Confidence(level: dateScore >= 0.8 ? .high : dateScore >= 0.5 ? .medium : .low, score: dateScore)
            )
        )
    }
}
