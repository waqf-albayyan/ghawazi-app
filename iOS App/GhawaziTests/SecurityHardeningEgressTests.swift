// Security-hardening pass (SH-043 / SH-056): unit coverage for the pure egress-safety helpers added to
// the owned data/sync/AI service files. These guard against (a) an unbounded note riding into the sync
// wire / backups, and (b) a captive-portal HTML 200 being decoded as a server reply.
import XCTest
@testable import Ghawazi

final class SecurityHardeningEgressTests: XCTestCase {

    // MARK: SH-043 — TransactionWire bounds the note before egress

    func testBoundedNotePreservesNil() {
        XCTAssertNil(TransactionWire.boundedNote(nil))
    }

    func testBoundedNoteLeavesShortNoteUntouched() {
        let note = "Lunch with the team"
        XCTAssertEqual(TransactionWire.boundedNote(note), note)
    }

    func testBoundedNoteAtLimitIsUnchanged() {
        let note = String(repeating: "a", count: TransactionWire.maxNoteLength)
        XCTAssertEqual(TransactionWire.boundedNote(note)?.count, TransactionWire.maxNoteLength)
    }

    func testBoundedNoteTruncatesOverLimit() {
        let note = String(repeating: "a", count: TransactionWire.maxNoteLength + 500)
        let bounded = TransactionWire.boundedNote(note)
        XCTAssertEqual(bounded?.count, TransactionWire.maxNoteLength)
    }

    func testBoundedNoteTruncatesOnCharacterBoundary() {
        // Multi-scalar graphemes must never be split mid-character on truncation.
        let emoji = "👨‍👩‍👧‍👦"
        let note = String(repeating: emoji, count: TransactionWire.maxNoteLength + 10)
        let bounded = TransactionWire.boundedNote(note)
        XCTAssertEqual(bounded?.count, TransactionWire.maxNoteLength)
        // Every retained character is the intact family emoji (no split scalar).
        XCTAssertTrue(bounded?.allSatisfy { String($0) == emoji } ?? false)
    }

    func testWireInitClampsNote() {
        let longNote = String(repeating: "x", count: TransactionWire.maxNoteLength + 1)
        let txn = Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 1_500, currency: Currency(code: "OMR", minorUnitScale: 3)),
            direction: .debit,
            date: Date(),
            note: longNote
        )
        let wire = TransactionWire(txn)
        XCTAssertEqual(wire.note?.count, TransactionWire.maxNoteLength)
    }

    // MARK: SH-056 — Content-Type gate before decoding a 2xx body

    private func response(contentType: String?) -> HTTPURLResponse {
        let url = URL(string: "https://demo.supabase.example.invalid/functions/v1/x")!
        let headers = contentType.map { ["Content-Type": $0] }
        return HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
    }

    func testJSONResponseAcceptsApplicationJSON() {
        XCTAssertTrue(HTTPSyncClient.isJSONResponse(response(contentType: "application/json")))
        XCTAssertTrue(CloudAIClient.isJSONResponse(response(contentType: "application/json; charset=utf-8")))
        XCTAssertTrue(CloudMapsClient.isJSONResponse(response(contentType: "application/vnd.api+json")))
    }

    func testJSONResponseToleratesMissingHeader() {
        // A lean edge response without an explicit Content-Type must not be wrongly rejected.
        XCTAssertTrue(HTTPSyncClient.isJSONResponse(response(contentType: nil)))
        XCTAssertTrue(CloudAIClient.isJSONResponse(response(contentType: nil)))
        XCTAssertTrue(CloudMapsClient.isJSONResponse(response(contentType: nil)))
    }

    func testJSONResponseRejectsHTMLInterstitial() {
        // The captive-portal / proxy HTML 200 case this gate exists to block.
        XCTAssertFalse(HTTPSyncClient.isJSONResponse(response(contentType: "text/html; charset=utf-8")))
        XCTAssertFalse(CloudAIClient.isJSONResponse(response(contentType: "text/html")))
        XCTAssertFalse(CloudMapsClient.isJSONResponse(response(contentType: "text/plain")))
    }
}
