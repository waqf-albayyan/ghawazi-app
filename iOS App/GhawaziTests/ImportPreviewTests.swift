// v0.3.5-alpha — Import preview/confirmation UX.
// Done-when: batch intake routes through a preview the user confirms. The SwiftUI screen can't be
// tested headlessly, so these cover the pure `ImportPreview` model the screen renders: that it maps
// a CSV classification 1:1 (counts, order, per-row status) and — the trust guarantee — that the
// "to import" count it shows equals what `CSVImporter.commit` actually writes to the store.
// The in-memory repository double lives in ProtocolTests.swift (same target).
import XCTest
@testable import Ghawazi

final class ImportPreviewTests: XCTestCase {

    private let importer = CSVImporter()

    private func account() -> Account {
        Account(name: "Test Account", bankName: "Bank Muscat", type: .debit, currency: .omr)
    }

    /// 2 importable rows, 1 duplicate, 1 invalid — exercises every status.
    private let mixedCSV = """
    Date,Amount,Type,Merchant
    2026-06-01,12.500,debit,Lulu
    2026-06-01,12.500,debit,Lulu
    2026-06-02,abc,debit,Broken Row
    2026-06-03,450.000,credit,Employer
    """

    // MARK: - Adapter maps the classification faithfully

    func testPreviewCountsMatchClassification() throws {
        let csv = try importer.makePreview(csvText: mixedCSV, account: account())
        let preview = ImportPreview(csv: csv)

        XCTAssertEqual(preview.importCount, csv.validCount)
        XCTAssertEqual(preview.duplicateCount, csv.duplicateCount)
        XCTAssertEqual(preview.invalidCount, csv.invalidCount)
        XCTAssertEqual(preview.importCount, 2)
        XCTAssertEqual(preview.duplicateCount, 1)
        XCTAssertEqual(preview.invalidCount, 1)
    }

    func testPreviewPreservesRowOrderAndStatuses() throws {
        let csv = try importer.makePreview(csvText: mixedCSV, account: account())
        let items = ImportPreview(csv: csv).items

        XCTAssertEqual(items.count, 4, "every source row is shown, not just the importable ones")
        XCTAssertEqual(items.map(\.status), [
            .willImport,
            .duplicate,
            .invalid("Invalid amount \"abc\"."),
            .willImport
        ])
    }

    func testValidRowShowsMerchantAndSignedAmount() throws {
        let csv = try importer.makePreview(csvText: mixedCSV, account: account())
        let items = ImportPreview(csv: csv).items

        let salary = try XCTUnwrap(items.last)
        XCTAssertEqual(salary.status, .willImport)
        XCTAssertEqual(salary.title, "Employer")
        let subtitle = try XCTUnwrap(salary.subtitle)
        // The currency NumberFormatter separates the ISO code and amount with a non-breaking space
        // (U+00A0/U+202F), so normalize whitespace before matching. The expected amount is built from
        // the same locale-aware formatter the app uses, so this stays correct under any test locale
        // (e.g. `-testLanguage ar -testRegion OM`), not just en_US.
        let normalized = subtitle.replacingOccurrences(of: "\u{00a0}", with: " ")
                                 .replacingOccurrences(of: "\u{202f}", with: " ")
        let expectedAmount = "+" + Money(amountMinor: 450_000, currency: .omr).displayString(showCode: true)
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .replacingOccurrences(of: "\u{202f}", with: " ")
        XCTAssertTrue(normalized.contains(expectedAmount), "credit shows a + sign and the OMR amount: \(subtitle)")
    }

    func testInvalidRowCarriesItsReason() throws {
        let csv = try importer.makePreview(csvText: mixedCSV, account: account())
        let items = ImportPreview(csv: csv).items

        guard case .invalid(let reason) = items[2].status else {
            return XCTFail("third row should be invalid")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertNil(items[2].subtitle, "invalid rows have no amount/date subtitle")
    }

    func testDefaultSourceNameIsCSV() throws {
        let csv = try importer.makePreview(csvText: mixedCSV, account: account())
        XCTAssertEqual(ImportPreview(csv: csv).sourceName, "CSV")
    }

    // MARK: - Trust guarantee: what the preview shows is what gets committed

    func testImportCountEqualsWhatCommitWrites() async throws {
        let acct = account()
        let csv = try importer.makePreview(csvText: mixedCSV, account: acct)
        let preview = ImportPreview(csv: csv)

        let repo = InMemoryTransactionRepository()
        let summary = try await importer.commit(csv, into: repo)

        let stored = try await repo.fetchAll()
        XCTAssertEqual(stored.count, preview.importCount, "the reviewed 'to import' count is exactly what is stored")
        XCTAssertEqual(summary.imported, preview.importCount)
    }
}
