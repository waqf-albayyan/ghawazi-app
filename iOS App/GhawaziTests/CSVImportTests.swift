// v0.3.4-alpha — CSV import.
// Done-when: a sample CSV imports into the store with a preview/confirm step.
// The view body can't be unit-tested headlessly, so these drive the pure `CSVImporter` (parse →
// classify preview → commit) and the same repository write the import UI performs on confirm.
// The in-memory repository double lives in ProtocolTests.swift (same target).
import XCTest
@testable import Ghawazi

final class CSVImportTests: XCTestCase {

    // MARK: - Fixtures

    private let importer = CSVImporter()

    private func account(_ currency: Currency = .omr) -> Account {
        Account(name: "Test Account", bankName: "Bank Muscat", type: .debit, currency: currency)
    }

    /// The canonical sample: a header plus three mixed-direction OMR rows.
    private let sampleCSV = """
    Date,Amount,Type,Merchant
    2026-06-01,12.500,debit,Lulu Hypermarket
    2026-06-02,450.000,credit,Employer
    2026-06-03,3.250,debit,Life Pharmacy
    """

    // MARK: - Done-when: sample CSV → preview → commit → store

    func testSampleCSVImportsThroughPreviewAndCommit() async throws {
        let acct = account()
        let preview = try importer.makePreview(csvText: sampleCSV, account: acct)

        XCTAssertEqual(preview.validCount, 3)
        XCTAssertEqual(preview.duplicateCount, 0)
        XCTAssertEqual(preview.invalidCount, 0)

        let repo = InMemoryTransactionRepository()
        let summary = try await importer.commit(preview, into: repo)

        XCTAssertEqual(summary, CSVImportSummary(imported: 3, skippedDuplicates: 0, invalid: 0))

        let stored = try await repo.fetchAll()
        XCTAssertEqual(stored.count, 3, "every valid row is persisted")
        XCTAssertTrue(stored.allSatisfy { $0.accountId == acct.id }, "all rows post to the chosen account")

        let salary = try XCTUnwrap(stored.first { $0.merchantName == "Employer" })
        XCTAssertEqual(salary.direction, .credit)
        XCTAssertEqual(salary.amount.amountMinor, 450_000)        // OMR 450.000
        XCTAssertEqual(salary.confidence.level, .high, "CSV rows are user-supplied structured data")

        let pharmacy = try XCTUnwrap(stored.first { $0.merchantName == "Life Pharmacy" })
        XCTAssertEqual(pharmacy.direction, .debit)
        XCTAssertEqual(pharmacy.amount.amountMinor, 3_250)        // OMR 3.250
    }

    // MARK: - OMR 3-decimal scale

    func testOMRAmountsParseToBaisa() throws {
        let csv = """
        Date,Amount,Type,Merchant
        2026-06-01,12.500,debit,A
        2026-06-01,0.250,debit,B
        """
        let preview = try importer.makePreview(csvText: csv, account: account())
        let amounts = preview.transactionsToImport.map(\.amount.amountMinor)
        XCTAssertEqual(amounts, [12_500, 250], "OMR keeps 3 decimals: 12.500 → 12500, 0.250 → 250 baisa")
    }

    func testGroupingCommasAndCurrencySymbolAreStripped() throws {
        // Amount field is quoted so its thousands comma is not read as the delimiter.
        let csv = """
        Date,Amount,Type,Merchant
        2026-06-01,"OMR 1,234.560",credit,Employer
        """
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.transactionsToImport.first?.amount.amountMinor, 1_234_560)
    }

    // MARK: - Dedupe

    func testDuplicateRowWithinBatchImportsOnce() async throws {
        let csv = """
        Date,Amount,Type,Merchant
        2026-06-01,12.500,debit,Lulu
        2026-06-01,12.500,debit,Lulu
        """
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.validCount, 1)
        XCTAssertEqual(preview.duplicateCount, 1, "the repeated row is not a second transaction")

        let repo = InMemoryTransactionRepository()
        try await importer.commit(preview, into: repo)
        let stored = try await repo.fetchAll()
        XCTAssertEqual(stored.count, 1)
    }

    func testRowMatchingExistingStoredTransactionIsSkipped() throws {
        let acct = account()
        // Capture the transaction the first import would produce, then re-import the same row.
        let firstRow = "Date,Amount,Type,Merchant\n2026-06-01,12.500,debit,Lulu"
        let existing = try importer.makePreview(csvText: firstRow, account: acct).transactionsToImport
        XCTAssertEqual(existing.count, 1)

        let preview = try importer.makePreview(csvText: firstRow, account: acct, existing: existing)
        XCTAssertEqual(preview.validCount, 0)
        XCTAssertEqual(preview.duplicateCount, 1, "re-importing an already-stored row is a duplicate")
    }

    func testDistinctRowsAreNotDeduped() throws {
        let csv = """
        Date,Amount,Type,Merchant
        2026-06-01,12.500,debit,Lulu
        2026-06-01,12.500,debit,Carrefour
        """
        // Same date/amount/direction but different merchant → two distinct transactions.
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.validCount, 2)
        XCTAssertEqual(preview.duplicateCount, 0)
    }

    // MARK: - Invalid rows are reported, never imported

    func testInvalidRowsAreReportedAndOthersStillImport() async throws {
        let csv = """
        Date,Amount,Type,Merchant
        2026-06-01,12.500,debit,Good Row
        2026-06-02,abc,debit,Bad Amount
        2026-06-03,1.2345,debit,Too Many Decimals
        2026-06-04,5.000,sideways,Bad Type
        not-a-date,5.000,debit,Bad Date
        """
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.validCount, 1, "only the well-formed row is importable")
        XCTAssertEqual(preview.invalidCount, 4)

        // Each invalid row carries a reason.
        let invalidReasons = preview.rows.compactMap { row -> String? in
            if case .invalid(let reason) = row.status { return reason }
            return nil
        }
        XCTAssertEqual(invalidReasons.count, 4)
        XCTAssertTrue(invalidReasons.allSatisfy { !$0.isEmpty })

        let repo = InMemoryTransactionRepository()
        try await importer.commit(preview, into: repo)
        let stored = try await repo.fetchAll()
        XCTAssertEqual(stored.count, 1, "invalid rows are never written")
    }

    func testZeroAmountIsInvalid() throws {
        let csv = "Date,Amount,Type,Merchant\n2026-06-01,0.000,debit,Free"
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.validCount, 0)
        XCTAssertEqual(preview.invalidCount, 1)
    }

    // MARK: - Quoting (RFC 4180)

    func testQuotedFieldWithCommaAndNewlineIsPreserved() throws {
        let csv = "Date,Amount,Type,Merchant\n2026-06-01,7.000,debit,\"Lulu, Al Khuwair\"\n2026-06-02,8.000,debit,\"Two\nLines\""
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.validCount, 2)
        let merchants = preview.transactionsToImport.map(\.merchantName)
        // RFC-4180: the quoted comma/newline stays inside ONE field (validCount==2, not split into 3 rows).
        // SEC-205 then strips the embedded newline (a C0 control char) from the stored merchant — matching
        // the Android PARSE-11 parity behavior — so the second merchant is sanitized to "TwoLines".
        XCTAssertEqual(merchants, ["Lulu, Al Khuwair", "TwoLines"], "quoted comma/newline parsed as one field; SEC-205 sanitizes the stored newline")
    }

    // MARK: - Currency

    func testCurrencyColumnMismatchIsInvalid() throws {
        let csv = """
        Date,Amount,Type,Merchant,Currency
        2026-06-01,12.50,debit,Foreign,USD
        """
        // Account is OMR; a USD row would corrupt the account's single-currency ledger.
        let preview = try importer.makePreview(csvText: csv, account: account(.omr))
        XCTAssertEqual(preview.invalidCount, 1)
    }

    func testMatchingCurrencyColumnIsAccepted() throws {
        let csv = """
        Date,Amount,Type,Merchant,Currency
        2026-06-01,12.500,debit,Local,OMR
        """
        let preview = try importer.makePreview(csvText: csv, account: account(.omr))
        XCTAssertEqual(preview.validCount, 1)
        XCTAssertEqual(preview.transactionsToImport.first?.amount.amountMinor, 12_500)
    }

    // MARK: - Direction inference from a signed amount (no type column)

    func testSignedAmountInfersDirectionWhenNoTypeColumn() throws {
        let csv = """
        Date,Amount,Merchant
        2026-06-01,-12.500,Lulu
        2026-06-02,450.000,Employer
        """
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.validCount, 2)

        let lulu = try XCTUnwrap(preview.transactionsToImport.first { $0.merchantName == "Lulu" })
        XCTAssertEqual(lulu.direction, .debit, "negative → money out")
        XCTAssertEqual(lulu.amount.amountMinor, 12_500, "magnitude is stored positive")

        let employer = try XCTUnwrap(preview.transactionsToImport.first { $0.merchantName == "Employer" })
        XCTAssertEqual(employer.direction, .credit, "non-negative → money in")
    }

    func testParenthesizedAmountIsNegative() throws {
        let csv = "Date,Amount,Merchant\n2026-06-01,(12.500),Lulu"
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.transactionsToImport.first?.direction, .debit, "(amount) is an accounting negative")
    }

    // MARK: - Structural errors

    func testMissingAmountColumnThrows() {
        let csv = "Date,Type,Merchant\n2026-06-01,debit,Lulu"
        XCTAssertThrowsError(try importer.makePreview(csvText: csv, account: account())) { error in
            XCTAssertEqual(error as? CSVImporter.ImportError, .missingColumns(["amount"]))
        }
    }

    func testEmptyFileThrows() {
        XCTAssertThrowsError(try importer.makePreview(csvText: "   \n\n", account: account())) { error in
            XCTAssertEqual(error as? CSVImporter.ImportError, .emptyFile)
        }
    }

    func testBlankLinesBetweenRowsAreIgnored() throws {
        let csv = "Date,Amount,Type,Merchant\n\n2026-06-01,12.500,debit,Lulu\n\n2026-06-02,3.000,credit,Refund\n"
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.validCount, 2, "empty lines are not rows")
    }

    // MARK: - Headerless / positional mapping

    func testHeaderlessPositionalMapping() throws {
        let importer = CSVImporter(configuration: .init(hasHeader: false))
        let csv = "2026-06-01,12.500,debit,Lulu"
        let preview = try importer.makePreview(csvText: csv, account: account())
        let tx = try XCTUnwrap(preview.transactionsToImport.first)
        XCTAssertEqual(tx.amount.amountMinor, 12_500)
        XCTAssertEqual(tx.direction, .debit)
        XCTAssertEqual(tx.merchantName, "Lulu")
    }
}
