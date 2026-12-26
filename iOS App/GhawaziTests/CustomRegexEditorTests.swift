// v0.13.6 — advanced-mode custom regex editor: draft validation, build, and live test extraction.
import XCTest
@testable import Ghawazi

final class CustomRegexEditorTests: XCTestCase {

    func testEmptyAmountPatternFailsValidation() {
        let draft = CustomRegexDraft()
        XCTAssertEqual(draft.validate(), .emptyAmountPattern)
        XCTAssertFalse(draft.isValid)
    }

    func testInvalidRegexFailsValidation() {
        var draft = CustomRegexDraft()
        draft.amountPattern = "([unclosed"
        XCTAssertEqual(draft.validate(), .invalidRegex(field: "amount"))

        var draft2 = CustomRegexDraft()
        draft2.amountPattern = "([0-9.]+)"
        draft2.balancePattern = "(bad["
        XCTAssertEqual(draft2.validate(), .invalidRegex(field: "balance"))
    }

    func testValidDraftBuildsTemplateWithNilledEmptyFields() throws {
        var draft = CustomRegexDraft()
        draft.amountPattern = #"debited\s+([\d.]+)"#
        draft.defaultDirection = .debit
        let template = try draft.makeTemplate().get()
        XCTAssertNil(template.balancePattern)
        XCTAssertNil(template.datePattern)
        XCTAssertEqual(template.defaultDirection, .debit)
    }

    func testDateFormatsParseFromCommaSeparatedText() {
        var draft = CustomRegexDraft()
        draft.dateFormatsText = " d/M/yyyy , d/M/yy ,, "
        XCTAssertEqual(draft.dateFormats, ["d/M/yyyy", "d/M/yy"])
    }

    func testLiveTestExtractionMatchesEngineExtraction() throws {
        var draft = CustomRegexDraft()
        draft.amountPattern = #"debited\s+([\d.]+)"#
        draft.datePattern = #"(\d{1,2}/\d{1,2}/\d{2,4})"#
        draft.dateFormatsText = "d/M/yyyy"
        draft.debitKeyword = "debited"
        let raw = "Card debited 5.000 on 01/01/2026."
        let result = draft.testExtract(on: raw)
        XCTAssertEqual(result?.amount.value?.amountMinor, 5_000)
        XCTAssertEqual(result?.direction.value, .debit)
        XCTAssertNotNil(result?.date.value)
    }

    func testTestExtractionReturnsNilWhenTemplateDoesNotMatch() {
        var draft = CustomRegexDraft()
        draft.amountPattern = #"debited\s+([\d.]+)"#
        draft.debitKeyword = "debited"
        // No date in the message → CustomTemplate.extract requires a date → nil.
        XCTAssertNil(draft.testExtract(on: "Hello, this is not a bank message."))
    }
}
