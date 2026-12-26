// ReceiptTextParser — turning OCR'd receipt lines into a storable, reviewable transaction.
//
// These parsers had ZERO coverage despite being the money-extraction layer behind receipt scan. OCR
// output is fuzzy by nature (misread digits, split lines, mixed scripts), so the rules that decide
// WHICH number on a receipt is "the total" are exactly the ones worth pinning: a wrong pick here writes
// a wrong amount into the user's ledger.
//
// OMR is the launch currency and has THREE decimals (1 rial = 1000 baisa), so every amount assertion
// below is in baisa — 12.500 OMR is 12_500 minor units, never 1_250.
import XCTest
@testable import Ghawazi

final class ReceiptTextParserTests: XCTestCase {

    // MARK: - Helpers

    /// Build OCR lines top-to-bottom. Vision's normalized space has origin BOTTOM-left, so the first
    /// element (visually topmost) gets the highest `midY` — mirroring what `recognizeLines` produces and
    /// what the merchant "upper third" heuristic depends on.
    private func lines(_ texts: [String], confidence: Float = 0.9) -> [OCRLine] {
        let n = max(texts.count, 1)
        return texts.enumerated().map { idx, text in
            let height = 1.0 / Double(n)
            let originY = 1.0 - (Double(idx) + 1.0) * height
            return OCRLine(
                text: text,
                boundingBox: CGRect(x: 0.05, y: originY, width: 0.9, height: height * 0.8),
                confidence: confidence
            )
        }
    }

    private func parse(_ texts: [String]) -> ReceiptParseOutcome? {
        ReceiptTextParser.parse(lines: lines(texts), source: .receiptScan)
    }

    // MARK: - Total extraction (the money-critical rule)

    func testKeywordTotalWinsOverLargerLineItem() {
        // The whole point of the keyword rule: a receipt can list an item dearer than the total (a
        // discount, a refunded line). "TOTAL" must win over "largest number on the page".
        let outcome = parse([
            "LULU HYPERMARKET",
            "Rice 5kg        8.900",
            "Detergent      15.750",
            "Discount       -6.150",
            "TOTAL          18.500"
        ])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 18_500)
        XCTAssertEqual(outcome?.result.amount.value?.currency, .omr)
    }

    func testArabicTotalKeywordIsMatched() {
        // Arabic is a launch gate; an Omani receipt prints الإجمالي, not "TOTAL".
        let outcome = parse([
            "سوق الخليج",
            "أرز            8.900",
            "الإجمالي      12.750"
        ])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 12_750)
    }

    func testArabicTotalToleratesSpellingVariants() {
        // OCR and real receipts both vary the hamza; the parser folds these.
        let outcome = parse(["متجر", "الاجمالي   4.250"])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 4_250)
    }

    func testFallsBackToLargestAmountWhenNoKeyword() {
        let outcome = parse(["CORNER SHOP", "3.500", "9.250", "1.000"])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 9_250)
    }

    func testOMRKeepsThreeDecimalScale() {
        // The single most important money rule in this app: 2-decimal assumptions are wrong for OMR.
        let outcome = parse(["SHOP", "TOTAL OMR 1.250"])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 1_250, "1.250 OMR is 1250 baisa")
    }

    func testThousandsSeparatorIsHandled() {
        let outcome = parse(["ELECTRONICS LLC", "TOTAL  1,234.500"])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 1_234_500)
    }

    // MARK: - Rejecting things that are not money (MA-04)

    func testBarePhoneNumberIsNotTreatedAsTotal() {
        // A receipt's phone number is a big bare integer. Without the marker-or-fraction rule it would
        // beat the real total and write a nonsense amount into the ledger.
        let outcome = parse([
            "AL MAHA STATION",
            "Tel 24601234",
            "TOTAL 5.500"
        ])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 5_500)
    }

    func testBareLongIntegerIsRejectedEvenNearACurrencyWord() {
        // Bounded to ≤6 digits without a fraction, so a misread reference next to "OMR" can't win.
        let outcome = parse(["STORE", "OMR 12345678", "TOTAL 2.000"])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 2_000)
    }

    func testReturnsNilWhenNoAmountAnywhere() {
        // Nothing storable — the caller must not create an empty transaction.
        XCTAssertNil(parse(["THANK YOU", "PLEASE COME AGAIN"]))
    }

    // MARK: - Merchant

    func testMerchantIsTakenFromTheProminentTopLine() {
        let outcome = parse([
            "AL FAIR SUPERMARKET",
            "Muscat, Oman",
            "TOTAL 7.250"
        ])
        XCTAssertEqual(outcome?.merchantGuess, "AL FAIR SUPERMARKET")
    }

    func testMerchantSkipsAmountAndKeywordLines() {
        let outcome = parse(["12.500", "TOTAL", "REAL MERCHANT NAME", "TOTAL 12.500"])
        XCTAssertEqual(outcome?.merchantGuess, "REAL MERCHANT NAME")
    }

    func testArabicMerchantIsPreserved() {
        let outcome = parse(["مخبز السلام", "الإجمالي 2.100"])
        XCTAssertEqual(outcome?.merchantGuess, "مخبز السلام")
    }

    // MARK: - Direction, confidence, provenance

    func testReceiptIsADebitAndAlwaysRoutedToReview() {
        // OCR is fuzzy: every receipt row must land LOW confidence so it reaches the review queue rather
        // than being accepted silently. This is the product's "low-confidence outputs must be reviewable"
        // rule applied to the scan path.
        let outcome = parse(["SHOP", "TOTAL 3.000"])
        XCTAssertEqual(outcome?.result.direction.value, .debit)
        XCTAssertEqual(outcome?.result.amount.confidence.level, .low)
        XCTAssertEqual(outcome?.result.direction.confidence.level, .low)
        XCTAssertEqual(outcome?.result.provenance, .heuristic, "never claim a template parsed this")
    }

    func testImportSourceIsCarriedThrough() {
        let outcome = ReceiptTextParser.parse(lines: lines(["SHOP", "TOTAL 1.000"]), source: .receiptScan)
        XCTAssertEqual(outcome?.result.importSource, .receiptScan)
    }

    func testRawMessageRetainsTheOCRTextForAudit() {
        // The user must be able to see what the scanner actually read when reviewing a wrong amount.
        let outcome = parse(["SHOP", "TOTAL 1.000"])
        XCTAssertEqual(outcome?.result.rawMessage.contains("TOTAL 1.000"), true)
    }

    // MARK: - Dates

    func testParsesACommonReceiptDate() {
        let outcome = parse(["SHOP", "03/06/2025 14:32", "TOTAL 1.000"])
        XCTAssertNotNil(outcome?.result.date.value)
    }

    func testMissingDateIsNilRatherThanInvented() {
        // A guessed date is worse than none: it would silently file the spend in the wrong month.
        let outcome = parse(["SHOP", "TOTAL 1.000"])
        XCTAssertNil(outcome?.result.date.value)
    }

    // MARK: - Robustness against real OCR noise

    func testEmptyInputIsSafe() {
        XCTAssertNil(ReceiptTextParser.parse(lines: [], source: .receiptScan))
    }

    func testGarbledLinesDoNotCrashAndStillFindTheTotal() {
        let outcome = parse(["|||  ~~~ ", "###", "T0TAL", "TOTAL 6.750", ""])
        XCTAssertEqual(outcome?.result.amount.value?.amountMinor, 6_750)
    }
}
