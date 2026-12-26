// Raw-value stability for persisted enums, and Confidence score-clamping behaviour.
import XCTest
@testable import Ghawazi

final class EnumTests: XCTestCase {

    // MARK: - TransactionDirection raw-value stability

    func testTransactionDirectionRawValues() {
        // These strings are written to the database — never change them silently.
        XCTAssertEqual(TransactionDirection.debit.rawValue,  "debit")
        XCTAssertEqual(TransactionDirection.credit.rawValue, "credit")
        XCTAssertEqual(TransactionDirection.transfer.rawValue, "transfer")
    }

    func testTransactionDirectionInverted() {
        // ACC-10 reversal handling depends on these. A transfer's opposite is still a transfer, and
        // signedMinor must be 0 for a transfer (the neutrality contract).
        XCTAssertEqual(TransactionDirection.debit.inverted,  .credit)
        XCTAssertEqual(TransactionDirection.credit.inverted, .debit)
        XCTAssertEqual(TransactionDirection.transfer.inverted, .transfer)
        XCTAssertEqual(TransactionDirection.debit.signedMinor(1000), -1000)
        XCTAssertEqual(TransactionDirection.credit.signedMinor(1000), 1000)
        XCTAssertEqual(TransactionDirection.transfer.signedMinor(1000), 0)
    }

    func testTransactionDirectionRoundTrip() throws {
        for direction in TransactionDirection.allCases {
            let encoded = try JSONEncoder().encode(direction)
            let decoded = try JSONDecoder().decode(TransactionDirection.self, from: encoded)
            XCTAssertEqual(decoded, direction)
        }
    }

    // MARK: - CategoryDirection raw-value stability

    func testCategoryDirectionRawValues() {
        XCTAssertEqual(CategoryDirection.income.rawValue,   "income")
        XCTAssertEqual(CategoryDirection.expense.rawValue,  "expense")
        XCTAssertEqual(CategoryDirection.transfer.rawValue, "transfer")
    }

    func testCategoryDirectionRoundTrip() throws {
        for direction in CategoryDirection.allCases {
            let encoded = try JSONEncoder().encode(direction)
            let decoded = try JSONDecoder().decode(CategoryDirection.self, from: encoded)
            XCTAssertEqual(decoded, direction)
        }
    }

    // MARK: - ConfidenceLevel raw-value stability

    func testConfidenceLevelRawValues() {
        XCTAssertEqual(ConfidenceLevel.high.rawValue,   "high")
        XCTAssertEqual(ConfidenceLevel.medium.rawValue, "medium")
        XCTAssertEqual(ConfidenceLevel.low.rawValue,    "low")
    }

    func testConfidenceLevelRoundTrip() throws {
        for level in ConfidenceLevel.allCases {
            let encoded = try JSONEncoder().encode(level)
            let decoded = try JSONDecoder().decode(ConfidenceLevel.self, from: encoded)
            XCTAssertEqual(decoded, level)
        }
    }

    // MARK: - Confidence struct

    func testConfidencePresets() {
        XCTAssertEqual(Confidence.high.level,   .high)
        XCTAssertEqual(Confidence.medium.level, .medium)
        XCTAssertEqual(Confidence.low.level,    .low)
        XCTAssertEqual(Confidence.high.score,   1.0, accuracy: 0.0001)
        XCTAssertEqual(Confidence.medium.score, 0.5, accuracy: 0.0001)
        XCTAssertEqual(Confidence.low.score,    0.0, accuracy: 0.0001)
    }

    func testConfidenceScoreClampedAbove() {
        let c = Confidence(level: .high, score: 1.5)
        XCTAssertEqual(c.score, 1.0, accuracy: 0.0001)
    }

    func testConfidenceScoreClampedBelow() {
        let c = Confidence(level: .low, score: -0.1)
        XCTAssertEqual(c.score, 0.0, accuracy: 0.0001)
    }

    func testConfidenceRoundTrip() throws {
        let original = Confidence(level: .medium, score: 0.72)
        let encoded  = try JSONEncoder().encode(original)
        let decoded  = try JSONDecoder().decode(Confidence.self, from: encoded)
        XCTAssertEqual(decoded.level, original.level)
        XCTAssertEqual(decoded.score, original.score, accuracy: 0.0001)
    }
}
