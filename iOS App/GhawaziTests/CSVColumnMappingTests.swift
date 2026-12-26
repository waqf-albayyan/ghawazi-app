// v0.13.7 — CSV column-mapping confirmation: layout detection, role assignment, explicit-mapping import.
import XCTest
@testable import Ghawazi

final class CSVColumnMappingTests: XCTestCase {

    private let importer = CSVImporter()
    private func account() -> Account { Account(name: "Acct", bankName: "Bank Muscat", type: .debit, currency: .omr) }

    func testDetectLayoutReturnsHeadersAndAutoMapping() throws {
        let csv = "Date,Description,Debit,Credit\n2026-06-01,Lulu,12.500,"
        let layout = try importer.detectLayout(csvText: csv)
        XCTAssertEqual(layout.headers, ["Date", "Description", "Debit", "Credit"])
        XCTAssertEqual(layout.column(for: .date), 0)
        XCTAssertEqual(layout.column(for: .merchant), 1)
        XCTAssertEqual(layout.column(for: .debitAmount), 2)
        XCTAssertEqual(layout.column(for: .creditAmount), 3)
    }

    func testAssignClearsConflictingRole() {
        var layout = CSVColumnLayout(headers: ["A", "B"], mapping: [.amount: 0])
        layout.assign(.date, to: 0)   // col 0 was amount → reassigned to date; amount cleared
        XCTAssertEqual(layout.column(for: .date), 0)
        XCTAssertNil(layout.column(for: .amount))
    }

    func testIsMappableRequiresDateAndAnAmount() {
        XCTAssertFalse(CSVColumnLayout(headers: ["A"], mapping: [:]).isMappable)
        XCTAssertFalse(CSVColumnLayout(headers: ["A", "B"], mapping: [.date: 0]).isMappable)        // no amount
        XCTAssertTrue(CSVColumnLayout(headers: ["A", "B"], mapping: [.date: 0, .amount: 1]).isMappable)
        XCTAssertTrue(CSVColumnLayout(headers: ["A", "B", "C"],
                                      mapping: [.date: 0, .debitAmount: 1, .creditAmount: 2]).isMappable)
    }

    func testExplicitLayoutRescuesUnrecognizedHeaders() throws {
        let csv = "When,Who,Out\n2026-06-01,Lulu,12.500"
        // Auto-detect can't map these foreign headers → it throws.
        XCTAssertThrowsError(try importer.makePreview(csvText: csv, account: account()))
        // A user-confirmed mapping rescues the import.
        let layout = CSVColumnLayout(headers: ["When", "Who", "Out"],
                                     mapping: [.date: 0, .merchant: 1, .debitAmount: 2])
        let preview = try importer.makePreview(csvText: csv, account: account(), layout: layout)
        XCTAssertEqual(preview.validCount, 1)
        XCTAssertEqual(preview.rows.first?.transaction?.direction, .debit)
        XCTAssertEqual(preview.rows.first?.transaction?.amount.amountMinor, 12_500)
        XCTAssertEqual(preview.rows.first?.transaction?.merchantName, "Lulu")
    }
}
