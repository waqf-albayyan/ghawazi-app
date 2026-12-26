// v0.13.7 — cross-app CSV import: two-money-column layouts, delimiter sniffing, foreign/Arabic headers.
import XCTest
@testable import Ghawazi

final class CSVCrossAppTests: XCTestCase {

    private let importer = CSVImporter()
    private func account() -> Account { Account(name: "Acct", bankName: "Bank Muscat", type: .debit, currency: .omr) }

    private func valid(_ preview: CSVImportPreview) -> [Transaction] {
        preview.rows.compactMap { $0.status == .valid ? $0.transaction : nil }
    }

    // MARK: - T1 transfer round-trip / QIF exclusion

    /// A user-created `.transfer` exported to the native CSV must survive a re-import as `.transfer`
    /// (the exporter writes the bare "transfer" token; parseDirection now reads it back).
    func testTransferRoundTripsThroughCSVExport() throws {
        let txs = [
            Transaction(accountId: UUID(), amount: Money(amountMinor: 12_500, currency: .omr), direction: .debit, date: Date(timeIntervalSince1970: 1_780_000_000)),
            Transaction(accountId: UUID(), amount: Money(amountMinor: 99_000, currency: .omr), direction: .transfer, date: Date(timeIntervalSince1970: 1_780_100_000), merchantName: "Move to savings"),
        ]
        let csv = try importer.exportText(txs, format: .csv)
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 2)
        let transfer = rows.first { $0.direction == .transfer }
        XCTAssertNotNil(transfer, "exported transfer should round-trip back to .transfer")
        XCTAssertEqual(transfer?.amount.amountMinor, 99_000)
        XCTAssertEqual(transfer?.signedAmountMinor, 0)
    }

    /// QIF cannot represent an internal move; transfers must be omitted so re-import never reads them as income.
    func testQIFExportOmitsTransfers() throws {
        let txs = [
            Transaction(accountId: UUID(), amount: Money(amountMinor: 12_500, currency: .omr), direction: .debit, date: Date(timeIntervalSince1970: 1_780_000_000)),
            Transaction(accountId: UUID(), amount: Money(amountMinor: 99_000, currency: .omr), direction: .transfer, date: Date(timeIntervalSince1970: 1_780_100_000)),
        ]
        let qif = try importer.exportText(txs, format: .qif)
        // Exactly one record (the debit). Amount lines start with "\nT"; the transfer magnitude must be absent.
        XCTAssertEqual(qif.components(separatedBy: "\nT").count - 1, 1)
        XCTAssertEqual(qif.components(separatedBy: "^\n").count - 1, 1)
        XCTAssertFalse(qif.contains("99.000"))
        XCTAssertTrue(qif.contains("T-12.500"))
    }

    func testLegacyExportsRejectNonSettledRecordsInsteadOfRepostingThem() {
        for status in [TransactionStatus.declined, .unpaid] {
            var row = Transaction(accountId: UUID(), amount: Money(amountMinor: 12_500, currency: .omr), direction: .debit, date: Date())
            row.status = status
            for format in [CSVImporter.ExportFormat.csv, .qif] {
                XCTAssertThrowsError(try importer.exportText([row], format: format))
                XCTAssertThrowsError(try importer.exportData([row], format: format))
            }
        }
    }

    // MARK: - Two-money-column (bank Debit/Credit)

    func testBankDebitCreditTwoColumnLayout() throws {
        let csv = """
        Date,Description,Debit,Credit
        2026-06-01,Lulu,12.500,
        2026-06-02,Salary,,450.000
        """
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].direction, .debit)
        XCTAssertEqual(rows[0].amount.amountMinor, 12_500)
        XCTAssertEqual(rows[0].merchantName, "Lulu")
        XCTAssertEqual(rows[1].direction, .credit)
        XCTAssertEqual(rows[1].amount.amountMinor, 450_000)
    }

    // MARK: - YNAB Outflow/Inflow

    func testYNABOutflowInflowLayout() throws {
        let csv = """
        Date,Payee,Category,Memo,Outflow,Inflow
        2026-06-01,Lulu Hypermarket,Groceries,,12.500,
        2026-06-02,Employer,Income,,,450.000
        """
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].direction, .debit)
        XCTAssertEqual(rows[0].merchantName, "Lulu Hypermarket")   // Payee → merchant
        XCTAssertEqual(rows[1].direction, .credit)
        XCTAssertEqual(rows[1].amount.amountMinor, 450_000)
    }

    func testZeroInEmptySideIsTreatedAsAbsent() throws {
        let csv = """
        Date,Description,Debit,Credit
        2026-06-01,Lulu,12.500,0.000
        """
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].direction, .debit)   // credit 0.000 ignored
    }

    func testBothSidesPopulatedIsInvalid() throws {
        let csv = """
        Date,Description,Debit,Credit
        2026-06-01,X,5.000,3.000
        """
        let preview = try importer.makePreview(csvText: csv, account: account())
        XCTAssertEqual(preview.invalidCount, 1)
    }

    // MARK: - Delimiter sniffing

    func testSemicolonDelimiterIsSniffed() throws {
        let csv = """
        Date;Amount;Type;Merchant
        2026-06-01;12.500;debit;Lulu
        """
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].amount.amountMinor, 12_500)
        XCTAssertEqual(rows[0].merchantName, "Lulu")
    }

    func testTabDelimiterIsSniffed() throws {
        let csv = "Date\tAmount\tType\tMerchant\n2026-06-01\t12.500\tdebit\tLulu"
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].amount.amountMinor, 12_500)
    }

    func testSniffDelimiterPicksMostFrequent() {
        XCTAssertEqual(CSVImporter.sniffDelimiter(in: "a;b;c\n1;2;3"), ";")
        XCTAssertEqual(CSVImporter.sniffDelimiter(in: "a,b,c"), ",")
        XCTAssertNil(CSVImporter.sniffDelimiter(in: "singlecolumn"))
    }

    // MARK: - Arabic headers + Arabic direction tokens

    func testArabicHeadersAndDirectionTokens() throws {
        let csv = """
        التاريخ,المبلغ,نوع,البيان
        2026-06-01,12.500,سحب,لولو
        2026-06-02,450.000,إيداع,الراتب
        """
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].direction, .debit)     // سحب
        XCTAssertEqual(rows[0].merchantName, "لولو")
        XCTAssertEqual(rows[1].direction, .credit)    // إيداع
    }

    func testArabicTwoColumnDebitCredit() throws {
        let csv = """
        التاريخ,البيان,مدين,دائن
        2026-06-01,لولو,12.500,
        """
        let rows = valid(try importer.makePreview(csvText: csv, account: account()))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].direction, .debit)     // مدين column populated
        XCTAssertEqual(rows[0].amount.amountMinor, 12_500)
    }
}
