// Task 72 — deterministic OFX/QIF importer tests. Drive the pure `OFXQIFImporter` (parse → classify
// preview → commit) and the same repository write the wizard performs on confirm. The in-memory
// repository double lives in ProtocolTests.swift (same target).
import XCTest
@testable import Ghawazi

final class OFXQIFImporterTests: XCTestCase {

    private let importer = OFXQIFImporter()

    private func account(_ currency: Currency = .omr) -> Account {
        Account(name: "Test Account", bankName: "Bank Muscat", type: .debit, currency: currency)
    }

    // MARK: - Format detection

    func testDetectsOFXAndQIF() {
        XCTAssertEqual(StatementFormat.detect(in: "OFXHEADER:100\n<OFX><STMTTRN>"), .ofx)
        XCTAssertEqual(StatementFormat.detect(in: "!Type:Bank\nD6/1'26\nT-12.50\n^"), .qif)
        XCTAssertNil(StatementFormat.detect(in: "Date,Amount,Type\n2026-06-01,12.5,debit"))
    }

    // MARK: - OFX (v1 unclosed-tag dialect)

    private let ofxV1 = """
    OFXHEADER:100
    DATA:OFXSGML
    <OFX><BANKMSGSRSV1><STMTTRNRS><STMTRS><BANKTRANLIST>
    <STMTTRN>
    <TRNTYPE>DEBIT
    <DTPOSTED>20260601120000[-4:GST]
    <TRNAMT>-12.500
    <NAME>Lulu Hypermarket
    </STMTTRN>
    <STMTTRN>
    <TRNTYPE>CREDIT
    <DTPOSTED>20260602
    <TRNAMT>450.000
    <NAME>Employer
    </STMTTRN>
    </BANKTRANLIST></STMTRS></STMTTRNRS></BANKMSGSRSV1></OFX>
    """

    func testOFXV1ImportsWithOMRScaleAndSignedDirection() async throws {
        let preview = try importer.makePreview(text: ofxV1, format: .ofx, account: account())
        XCTAssertEqual(preview.validCount, 2)
        XCTAssertEqual(preview.invalidCount, 0)

        let txns = preview.transactionsToImport
        let debit = try XCTUnwrap(txns.first { $0.merchantName == "Lulu Hypermarket" })
        XCTAssertEqual(debit.direction, .debit, "negative TRNAMT is money out")
        XCTAssertEqual(debit.amount.amountMinor, 12_500, "OMR keeps 3 decimals: 12.500 → 12500 baisa")
        XCTAssertEqual(debit.confidence.level, .high)

        let credit = try XCTUnwrap(txns.first { $0.merchantName == "Employer" })
        XCTAssertEqual(credit.direction, .credit)
        XCTAssertEqual(credit.amount.amountMinor, 450_000)
    }

    // MARK: - OFX (v2 closed-tag XML dialect, with entities)

    func testOFXV2ClosedTagsAndXMLEntities() throws {
        let ofxV2 = """
        <OFX><BANKTRANLIST>
        <STMTTRN><TRNTYPE>DEBIT</TRNTYPE><DTPOSTED>20260603</DTPOSTED><TRNAMT>-3.250</TRNAMT><NAME>Marks &amp; Spencer</NAME></STMTTRN>
        </BANKTRANLIST></OFX>
        """
        let preview = try importer.makePreview(text: ofxV2, format: .ofx, account: account())
        XCTAssertEqual(preview.validCount, 1)
        let tx = try XCTUnwrap(preview.transactionsToImport.first)
        XCTAssertEqual(tx.merchantName, "Marks & Spencer", "XML entity decoded")
        XCTAssertEqual(tx.amount.amountMinor, 3_250)
        XCTAssertEqual(tx.direction, .debit)
    }

    // MARK: - QIF

    private let qif = """
    !Type:Bank
    D6/1'26
    T-12.500
    PLulu Hypermarket
    ^
    D6/2'26
    T450.000
    PEmployer
    MSalary June
    ^
    """

    func testQIFImportsWithApostropheDatesAndSignedAmounts() throws {
        let preview = try importer.makePreview(text: qif, format: .qif, account: account())
        XCTAssertEqual(preview.validCount, 2)
        let txns = preview.transactionsToImport
        let debit = try XCTUnwrap(txns.first { $0.merchantName == "Lulu Hypermarket" })
        XCTAssertEqual(debit.direction, .debit)
        XCTAssertEqual(debit.amount.amountMinor, 12_500)
        let credit = try XCTUnwrap(txns.first { $0.merchantName == "Employer" })
        XCTAssertEqual(credit.direction, .credit)
        XCTAssertEqual(credit.amount.amountMinor, 450_000)
    }

    func testQIFFallsBackToMemoWhenNoPayee() throws {
        let q = "!Type:Bank\nD6/3'26\nT-1.000\nMATM withdrawal\n^"
        let preview = try importer.makePreview(text: q, format: .qif, account: account())
        let tx = try XCTUnwrap(preview.transactionsToImport.first)
        XCTAssertEqual(tx.merchantName, "ATM withdrawal")
    }

    // MARK: - USD 2-decimal scale (never assume 2 globally, but honor the account currency)

    func testUSDAccountUsesTwoDecimals() throws {
        let q = "!Type:Bank\nD6/1'26\nT-12.50\nPCoffee\n^"
        let preview = try importer.makePreview(text: q, format: .qif, account: account(.usd))
        let tx = try XCTUnwrap(preview.transactionsToImport.first)
        XCTAssertEqual(tx.amount.amountMinor, 1_250, "USD scale 2: 12.50 → 1250 cents")
    }

    // MARK: - MA-10: per-record OFX currency must match the account (ACC-18 rule)

    func testOFXForeignCurrencyRecordIsRejectedNotMisposted() throws {
        // A USD-priced record on an OMR account must NOT post as OMR 25.990 — it is flagged invalid.
        let ofx = """
        <OFX><BANKTRANLIST>
        <STMTTRN>
        <TRNTYPE>DEBIT
        <DTPOSTED>20260601
        <TRNAMT>-25.99
        <CURRENCY>
        <CURSYM>USD
        <CURRATE>0.385
        </CURRENCY>
        <NAME>Foreign Store
        </STMTTRN>
        <STMTTRN>
        <TRNTYPE>DEBIT
        <DTPOSTED>20260602
        <TRNAMT>-12.500
        <NAME>Local Store
        </STMTTRN>
        </BANKTRANLIST></OFX>
        """
        let preview = try importer.makePreview(text: ofx, format: .ofx, account: account())   // OMR account
        XCTAssertEqual(preview.validCount, 1, "only the currency-less local record imports")
        XCTAssertEqual(preview.invalidCount, 1, "the USD record is rejected, never posted at OMR scale")
        let tx = try XCTUnwrap(preview.transactionsToImport.first)
        XCTAssertEqual(tx.merchantName, "Local Store")
        XCTAssertEqual(tx.amount.amountMinor, 12_500)
    }

    func testOFXOrigCurrencyMismatchIsRejected() throws {
        let ofx = """
        <OFX><BANKTRANLIST>
        <STMTTRN><TRNTYPE>DEBIT</TRNTYPE><DTPOSTED>20260603</DTPOSTED><TRNAMT>-9.99</TRNAMT><ORIGCURRENCY><CURSYM>EUR</CURSYM><CURRATE>0.41</CURRATE></ORIGCURRENCY><NAME>EU Shop</NAME></STMTTRN>
        </BANKTRANLIST></OFX>
        """
        let preview = try importer.makePreview(text: ofx, format: .ofx, account: account())   // OMR account
        XCTAssertEqual(preview.validCount, 0)
        XCTAssertEqual(preview.invalidCount, 1)
    }

    func testOFXMatchingCurrencyRecordStillImports() throws {
        let ofx = """
        <OFX><BANKTRANLIST>
        <STMTTRN><TRNTYPE>DEBIT</TRNTYPE><DTPOSTED>20260604</DTPOSTED><TRNAMT>-7.250</TRNAMT><CURRENCY><CURSYM>OMR</CURSYM></CURRENCY><NAME>Lulu</NAME></STMTTRN>
        </BANKTRANLIST></OFX>
        """
        let preview = try importer.makePreview(text: ofx, format: .ofx, account: account())   // OMR account
        XCTAssertEqual(preview.validCount, 1)
        let tx = try XCTUnwrap(preview.transactionsToImport.first)
        XCTAssertEqual(tx.amount.amountMinor, 7_250)
        XCTAssertEqual(tx.amount.currency.code, "OMR")
    }

    // MARK: - Dedupe shares the CSV signature

    func testDedupesWithinFileAndAgainstExisting() throws {
        let dupQIF = """
        !Type:Bank
        D6/1'26
        T-12.500
        PLulu Hypermarket
        ^
        D6/1'26
        T-12.500
        PLulu Hypermarket
        ^
        """
        // One shared account — the dedupe signature includes the accountId, so re-importing must use the
        // SAME account or the rows would (correctly) be treated as a different account's data.
        let acct = account()
        let preview = try importer.makePreview(text: dupQIF, format: .qif, account: acct)
        XCTAssertEqual(preview.validCount, 1, "identical second row is a duplicate")
        XCTAssertEqual(preview.duplicateCount, 1)

        // Re-import against the already-accepted set → all duplicate.
        let existing = preview.transactionsToImport
        let again = try importer.makePreview(text: dupQIF, format: .qif, account: acct, existing: existing)
        XCTAssertEqual(again.validCount, 0)
    }

    // MARK: - Errors

    func testEmptyAndUnrecognized() {
        XCTAssertThrowsError(try importer.makePreview(text: "!Type:Bank\n", format: .qif, account: account())) { error in
            XCTAssertEqual(error as? OFXQIFImporter.ImportError, .noTransactions)
        }
        XCTAssertThrowsError(try importer.makePreview(text: "just some text", account: account())) { error in
            XCTAssertEqual(error as? OFXQIFImporter.ImportError, .unrecognizedFormat)
        }
    }

    // MARK: - Invalid rows are reported per-row, not thrown

    func testBadAmountRowIsInvalidNotFatal() throws {
        let q = "!Type:Bank\nD6/1'26\nTnotanumber\nPX\n^\nD6/2'26\nT-5.000\nPY\n^"
        let preview = try importer.makePreview(text: q, format: .qif, account: account())
        XCTAssertEqual(preview.validCount, 1)
        XCTAssertEqual(preview.invalidCount, 1)
    }

    // MARK: - Commit writes only valid rows

    func testCommitPersistsValidRows() async throws {
        let preview = try importer.makePreview(text: qif, format: .qif, account: account())
        let repo = InMemoryTransactionRepository()
        let summary = try await CSVImporter().commit(preview, into: repo)
        XCTAssertEqual(summary.imported, 2)
        let stored = try await repo.fetchAll()
        XCTAssertEqual(stored.count, 2)
    }
}
