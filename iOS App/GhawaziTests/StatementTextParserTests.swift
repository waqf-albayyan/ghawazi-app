// StatementTextParser — turning an OCR'd bank-statement page into candidate transaction rows.
//
// This is the highest-volume OCR path: one statement page can produce dozens of rows, so a systematic
// error here (wrong scale, wrong direction, a running-balance column mistaken for an amount) corrupts
// the ledger wholesale rather than one row at a time. It had ZERO coverage.
//
// OMR has THREE decimals — every assertion is in baisa.
import SwiftData
import XCTest
@testable import Ghawazi

final class StatementTextParserTests: XCTestCase {

    private func lines(_ texts: [String]) -> [OCRLine] {
        let n = max(texts.count, 1)
        return texts.enumerated().map { idx, text in
            let height = 1.0 / Double(n)
            return OCRLine(
                text: text,
                boundingBox: CGRect(x: 0.05, y: 1.0 - (Double(idx) + 1.0) * height, width: 0.9, height: height * 0.8),
                confidence: 0.9
            )
        }
    }

    private func parse(_ texts: [String]) -> [StatementCandidate] {
        StatementTextParser.parse(lines: lines(texts))
    }

    // MARK: - Row extraction

    func testExtractsOneCandidatePerTransactionRow() {
        let rows = parse([
            "Date        Description              Amount",
            "03/06/2025  LULU HYPERMARKET          12.500",
            "04/06/2025  OOREDOO RECHARGE           5.000",
            "05/06/2025  SALARY CREDIT          1,200.000"
        ])
        XCTAssertEqual(rows.count, 3, "the header row carries no amount and must not become a transaction")
        XCTAssertEqual(rows[0].amount.amountMinor, 12_500)
        XCTAssertEqual(rows[1].amount.amountMinor, 5_000)
        XCTAssertEqual(rows[2].amount.amountMinor, 1_200_000)
    }

    func testRowsAreReturnedInReadingOrder() {
        // Page order is the only ordering signal a statement gives; the review queue shows rows in it.
        let rows = parse([
            "03/06/2025  FIRST     1.000",
            "04/06/2025  SECOND    2.000"
        ])
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows[0].rawLine.contains("FIRST"))
        XCTAssertTrue(rows[1].rawLine.contains("SECOND"))
    }

    func testSkipsLinesWithNoAmount() {
        let rows = parse([
            "BANK MUSCAT",
            "Statement of Account",
            "Page 1 of 3",
            "03/06/2025  CARREFOUR   4.750"
        ])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.amount.amountMinor, 4_750)
    }

    func testEmptyInputIsSafe() {
        XCTAssertTrue(StatementTextParser.parse(lines: []).isEmpty)
    }

    // MARK: - Direction

    func testCreditKeywordProducesACredit() {
        let rows = parse(["05/06/2025  SALARY CREDIT   1,200.000"])
        XCTAssertEqual(rows.first?.direction, .credit)
    }

    func testArabicCreditKeywordProducesACredit() {
        let rows = parse(["05/06/2025  إيداع راتب   1,200.000"])
        XCTAssertEqual(rows.first?.direction, .credit)
    }

    func testDefaultsToDebitWhenNoKeyword() {
        // Most statement rows are spending; defaulting to debit keeps the common case right, and every
        // row is low-confidence and reviewable anyway.
        let rows = parse(["03/06/2025  SOME MERCHANT   9.000"])
        XCTAssertEqual(rows.first?.direction, .debit)
    }

    func testArabicDebitKeywordProducesADebit() {
        let rows = parse(["03/06/2025  سحب نقدي   20.000"])
        XCTAssertEqual(rows.first?.direction, .debit)
    }

    // MARK: - Dates

    func testParsesTheLeadingRowDate() {
        let rows = parse(["03/06/2025  CARREFOUR   4.750"])
        XCTAssertNotNil(rows.first?.date)
    }

    func testHandlesMonthNameDates() {
        let rows = parse(["03 Jun 2025  CARREFOUR   4.750"])
        XCTAssertNotNil(rows.first?.date)
    }

    func testHandlesISODates() {
        let rows = parse(["2025-06-03  CARREFOUR   4.750"])
        XCTAssertNotNil(rows.first?.date)
    }

    // MARK: - Description

    func testDescriptionExcludesTheDateAndAmount() {
        let rows = parse(["03/06/2025  LULU HYPERMARKET   12.500"])
        let merchant = rows.first?.merchant ?? ""
        XCTAssertTrue(merchant.contains("LULU"), "got: \(merchant)")
        XCTAssertFalse(merchant.contains("03/06/2025"), "the date must not leak into the merchant name")
        XCTAssertFalse(merchant.contains("12.500"), "the amount must not leak into the merchant name")
    }

    // MARK: - Money correctness

    func testOMRThreeDecimalScaleIsPreserved() {
        let rows = parse(["03/06/2025  SHOP   1.250"])
        XCTAssertEqual(rows.first?.amount.amountMinor, 1_250, "1.250 OMR is 1250 baisa, not 125")
    }

    func testThousandsSeparatorsAreHandled() {
        let rows = parse(["03/06/2025  RENT   1,500.000"])
        XCTAssertEqual(rows.first?.amount.amountMinor, 1_500_000)
    }

    // MARK: - Noise rejection

    func testPageFurnitureDoesNotBecomeTransactions() {
        let rows = parse([
            "Account Number 1234567890",
            "IBAN OM12 0001 0000 1234 5678 90",
            "Statement Period 01/06/2025 - 30/06/2025",
            "03/06/2025  REAL PURCHASE   3.500"
        ])
        XCTAssertEqual(rows.count, 1, "account/IBAN/period lines are not spending: got \(rows.map(\.rawLine))")
        XCTAssertEqual(rows.first?.amount.amountMinor, 3_500)
    }

    func testGarbledLinesDoNotCrash() {
        let rows = parse(["|||", "~~~", "", "   ", "03/06/2025  OK   1.000"])
        XCTAssertEqual(rows.count, 1)
    }
    private func bankCell(_ text: String, _ x: Double, _ y: Double) -> OCRLine {
        OCRLine(text: text, boundingBox: CGRect(x: x - 0.025, y: y, width: 0.05, height: 0.014), confidence: 1)
    }

    private func bankHeader(currency: Bool = false) -> [OCRLine] {
        let labels = ["Post Date", "Value Date", "Narration", "Debit", "Credit", "Balance"]
        let xs = [0.08, 0.21, 0.37, 0.62, 0.76, 0.91]
        return zip(labels, xs).map { bankCell($0, $1, 0.76) }
            + (currency ? [bankCell("OMR", 0.86, 0.89)] : [])
    }

    private func bankRow(
        _ posted: String, _ description: String, debit: String? = nil, credit: String? = nil,
        balance: String, y: Double
    ) -> [OCRLine] {
        [bankCell(posted, 0.08, y), bankCell("02/12/2026", 0.21, y),
         bankCell(description, 0.37, y), bankCell(balance, 0.91, y)]
            + (debit.map { [bankCell($0, 0.62, y)] } ?? [])
            + (credit.map { [bankCell($0, 0.76, y)] } ?? [])
    }

    func testVerifiedBankTableUsesColumnsAndDoesNotMergePagesOrRepeatedRows() throws {
        let page1 = bankHeader(currency: true)
            + bankRow("02/12/2026", "EMPLOYER", credit: "125.000", balance: "140.000", y: 0.63)
            + bankRow("02/12/2026", "CARD FEE", debit: "1.000", balance: "139.000", y: 0.59)
        let page2 = bankHeader()
            + bankRow("03/12/2026", "CARD FEE", debit: "1.000", balance: "138.000", y: 0.63)
            + bankRow("03/12/2026", "CARD FEE", debit: "1.000", balance: "137.000", y: 0.59)
        let rows = try StatementTextParser.parseOMRBankTable(pages: [page1, page2])
        XCTAssertEqual(rows.map(\.direction), [.credit, .debit, .debit, .debit])
        XCTAssertEqual(rows.map { $0.amount.amountMinor }, [125_000, 1_000, 1_000, 1_000])
        XCTAssertNotEqual(rows.last?.date, rows.last?.valueDate)
        XCTAssertEqual(rows.map(\.canImport), [false, true, true, true])
    }

    func testVerifiedBankTableRejectsBalanceBreakAndBothMovementColumns() {
        let initial = bankHeader(currency: true)
            + bankRow("02/12/2026", "FIRST", credit: "10.000", balance: "20.000", y: 0.63)
        let wrongBalance = bankHeader()
            + bankRow("03/12/2026", "FEE", debit: "1.000", balance: "17.500", y: 0.63)
        let both = bankHeader()
            + bankRow("03/12/2026", "UNKNOWN", debit: "1.000", credit: "1.000", balance: "20.000", y: 0.63)
        XCTAssertThrowsError(try StatementTextParser.parseOMRBankTable(pages: [initial, wrongBalance]))
        XCTAssertThrowsError(try StatementTextParser.parseOMRBankTable(pages: [initial, both]))
        XCTAssertThrowsError(try StatementTextParser.parseOMRBankTable(pages: [initial, []]))
    }
    func testExistingBankReferenceAndPossibleSameAmountAreDistinct() {
        let account = UUID()
        let inbox = UUID()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let amount = Money(amountMinor: 10_000, currency: .omr)
        let row = StatementCandidate(amount: amount, direction: .credit, date: date,
                                     merchant: nil, rawLine: "Mobile Payment from BNZWMBTest1234 BM")
        let sms = Transaction(accountId: inbox, amount: amount, direction: .credit, date: date,
                              rawMessage: "Txn Id BNZWMBTest1234")
        let unreferenced = Transaction(accountId: account, amount: amount, direction: .credit, date: date)
        let otherBank = Transaction(accountId: UUID(), amount: amount, direction: .credit, date: date)
        XCTAssertEqual(StatementLedgerMatch.evaluate(row, rowReference: "statement:file:0", accountId: account,
                                                     inboxId: inbox, transactions: [sms]), .recorded)
        XCTAssertEqual(StatementLedgerMatch.evaluate(row, rowReference: "statement:file:0", accountId: account,
                                                     inboxId: inbox, transactions: [unreferenced]), .possible([unreferenced.id]))
        XCTAssertEqual(StatementLedgerMatch.evaluate(row, rowReference: "statement:file:0", accountId: account,
                                                     inboxId: inbox, transactions: [otherBank]), .none)
    }
    func testNearbyCardSettlementWithDifferentAmountIsOnlyPossible() {
        let id = UUID()
        let inbox = UUID()
        let raw = "Card of a/c 0301XXXXXXXX4455 used for OMR 13.840 at SAMPLE MARKET on 09 DEC 2026 13:46. Avl Bal OMR 22.500."
        let auth = Transaction(accountId: inbox, amount: Money(amountMinor: 13_840, currency: .omr),
                               direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_000), rawMessage: raw)
        let row = StatementCandidate(amount: Money(amountMinor: 13_800, currency: .omr), direction: .debit,
                                     date: auth.date.addingTimeInterval(2 * 86_400),
                                     merchant: "POS 123456-SAMPLE MARKET", rawLine: "POS 123456-SAMPLE MARKET",
                                     valueDate: auth.date)
        XCTAssertEqual(StatementLedgerMatch.evaluate(row, rowReference: "statement:file:0", accountId: id,
                                                     inboxId: inbox, transactions: [auth]), .possible([auth.id]))
    }
    func testCompetingStatementImportsWriteExactRowOnceAcrossStores() async throws {
        let container = try ModelContainer(for: Schema([TransactionDTO.self, AccountDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let account = Account(name: "Synthetic bank", type: .debit, currency: .omr)
        try await AccountStore(modelContainer: container).insert(account)
        let first = TransactionStore(modelContainer: container)
        let second = TransactionStore(modelContainer: container)
        let inbox = UUID()
        let row = StatementCandidate(amount: Money(amountMinor: 2_500, currency: .omr), direction: .debit,
                                     date: Date(), merchant: "Sample", rawLine: "Sample")
        let selection = StatementImportSelection(candidate: row, reference: "statement:file:0", reviewedMatches: [])
        async let one = first.importStatement([selection], accountId: account.id, inboxId: inbox)
        async let two = second.importStatement([selection], accountId: account.id, inboxId: inbox)
        let counts = try await [one, two]
        XCTAssertEqual(counts.map(\.insertedCount).sorted(), [0, 1])
        XCTAssertEqual(counts.map(\.recordedCount).sorted(), [0, 1])
        let saved = try await TransactionStore(modelContainer: container).fetchAll()
        XCTAssertEqual(saved.count, 1)
    }

    func testChangedPossibleMatchesRequireAnotherConfirmation() async throws {
        let container = try ModelContainer(for: Schema([TransactionDTO.self, AccountDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let account = Account(name: "Synthetic bank", type: .debit, currency: .omr)
        try await AccountStore(modelContainer: container).insert(account)
        let store = TransactionStore(modelContainer: container)
        let inbox = UUID()
        let date = Date()
        let amount = Money(amountMinor: 2_500, currency: .omr)
        let old = Transaction(accountId: inbox, amount: amount, direction: .debit, date: date)
        let new = Transaction(accountId: inbox, amount: amount, direction: .debit, date: date)
        try await store.insert(old)
        try await store.insert(new)
        let row = StatementCandidate(amount: amount, direction: .debit, date: date, merchant: "Sample", rawLine: "Sample")
        let selection = StatementImportSelection(candidate: row, reference: "statement:file:0", reviewedMatches: [StatementMatchEvidence(old)])
        let wrote = try await store.importStatement([selection], accountId: account.id, inboxId: inbox)
        XCTAssertEqual(wrote.outcomes, [.needsReview(.matchesChanged([StatementMatchEvidence(old), StatementMatchEvidence(new)]))])
    }
}

extension StatementTextParserTests {
    func testIndexMatchesExhaustiveAcrossBoundariesReferencesAndSettlement() throws {
        let account = UUID(), inbox = UUID(), other = UUID()
        let date = Date(timeIntervalSince1970: 1_700_000_001)
        let amount = Money(amountMinor: 13_800, currency: .omr)
        let reference = "Ref BNZWMBTest1234"
        let card = "Card of a/c 1234 used for OMR 13.840 at SAMPLE MARKET on 09 DEC 2026"
        let row = StatementCandidate(amount: amount, direction: .debit, date: date,
                                     merchant: "POS 123456-SAMPLE", rawLine: reference,
                                     valueDate: date.addingTimeInterval(20 * 86_400))
        let boundary: TimeInterval = 6 * 86_400
        var history: [Transaction] = []
        for offset in [-boundary - 1, -boundary, 0, boundary, boundary + 1, 20 * 86_400 + boundary] {
            for id in [account, inbox, other] {
                for raw in [reference, card, "Other"] {
                    for minor: Int64 in [13_800, 13_840, 98_000] {
                        for direction in [TransactionDirection.debit, .credit] {
                            history.append(Transaction(accountId: id, amount: Money(amountMinor: minor, currency: .omr),
                                                       direction: direction, date: date.addingTimeInterval(offset),
                                                       rawMessage: raw))
                        }
                    }
                }
            }
        }
        func compare(_ transactions: [Transaction]) throws {
            let index = try StatementCandidateIndex(transactions: transactions, accountId: account, inboxId: inbox)
            let expected = StatementLedgerMatch.evaluate(row, rowReference: "source", accountId: account,
                                                         inboxId: inbox, transactions: transactions)
            XCTAssertEqual(try index.match(row, reference: "source"), expected)
        }
        for transaction in history { try compare([transaction]) }
        try compare(history)
        try compare(history.filter { $0.amount != amount })
        try compare([Transaction(accountId: account, amount: amount, direction: .credit,
                                 date: date.addingTimeInterval(99 * 86_400), reference: "source")])
    }

    func testMixedImportPartitionsEverySelectionAndRetriesOnlyChangedRows() async throws {
        let container = try ModelContainer(for: Schema([TransactionDTO.self, AccountDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let account = Account(name: "Synthetic bank", type: .debit, currency: .omr)
        try await AccountStore(modelContainer: container).insert(account)
        let store = TransactionStore(modelContainer: container)
        let inbox = UUID(), date = Date()
        func selection(_ minor: Int64, _ reference: String, _ matches: Set<StatementMatchEvidence> = []) -> StatementImportSelection {
            let candidate = StatementCandidate(amount: Money(amountMinor: minor, currency: .omr), direction: .debit,
                                               date: date, merchant: nil, rawLine: "Synthetic")
            return StatementImportSelection(candidate: candidate, reference: reference, reviewedMatches: matches)
        }
        let initial = [selection(500, "a"), selection(600, "b"), selection(700, "c"), selection(500, "a")]
        let changed = Transaction(accountId: inbox, amount: Money(amountMinor: 700, currency: .omr),
                                  direction: .debit, date: date)
        try await store.insert([changed, Transaction(accountId: account.id, amount: Money(amountMinor: 600, currency: .omr),
                                                     direction: .debit, date: date, reference: "b")])
        let result = try await store.importStatement(initial, accountId: account.id, inboxId: inbox)
        XCTAssertEqual(result.outcomes, [.inserted, .recorded, .needsReview(.matchesChanged([StatementMatchEvidence(changed)])), .recorded])
        XCTAssertEqual(result.reviewIndices, [2])
        XCTAssertEqual(result.insertedCount + result.recordedCount + result.reviewIndices.count, initial.count)
        let retry = try await store.importStatement([selection(700, "c", [StatementMatchEvidence(changed)])], accountId: account.id, inboxId: inbox)
        XCTAssertEqual(retry.outcomes, [.inserted])
        let saved = try await TransactionStore(modelContainer: container).fetchAll()
        XCTAssertEqual(saved.count, 4)
    }
}

extension StatementTextParserTests {
    func testFiveHundredRowsAgainstFiftyThousandTransactions() throws {
        let account = UUID(), inbox = UUID()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let history = (0..<50_000).map { number in
            Transaction(accountId: number.isMultiple(of: 2) ? account : inbox,
                        amount: Money(amountMinor: Int64(number + 1), currency: .omr),
                        direction: .credit, date: date.addingTimeInterval(Double(number % 365) * 86_400))
        }
        let index = try StatementCandidateIndex(transactions: history, accountId: account, inboxId: inbox)
        for number in stride(from: 0, to: history.count, by: 100) {
            let tx = history[number]
            let row = StatementCandidate(amount: tx.amount, direction: tx.direction, date: tx.date,
                                         merchant: nil, rawLine: "Synthetic")
            let result = try index.match(row, reference: "row-\(number)")
            XCTAssertEqual(result, .possible([tx.id]))
            if number.isMultiple(of: 5000) {
                XCTAssertEqual(result, StatementLedgerMatch.evaluate(row, rowReference: "row-\(number)",
                                                                     accountId: account, inboxId: inbox,
                                                                     transactions: history))
            }
        }
    }

    func testBankReferenceRepeatedInSelectionDoesNotDoublePost() async throws {
        let container = try ModelContainer(for: Schema([TransactionDTO.self, AccountDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let account = Account(name: "Synthetic bank", type: .debit, currency: .omr)
        try await AccountStore(modelContainer: container).insert(account)
        let store = TransactionStore(modelContainer: container)
        let row = StatementCandidate(amount: Money(amountMinor: 500, currency: .omr), direction: .debit,
                                     date: Date(), merchant: nil, rawLine: "Txn Id BNZWMBTest1234")
        let selections = ["first", "second"].map {
            StatementImportSelection(candidate: row, reference: $0, reviewedMatches: [])
        }
        let result = try await store.importStatement(selections, accountId: account.id, inboxId: UUID())
        XCTAssertEqual(result.outcomes, [.inserted, .recorded])
        let saved = try await store.fetchAll()
        XCTAssertEqual(saved.count, 1)
    }
}

extension StatementTextParserTests {
    func testSameIDChangedMerchantInvalidatesReview() async throws {
        let container = try ModelContainer(for: Schema([TransactionDTO.self, AccountDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let account = Account(name: "Synthetic bank", type: .debit, currency: .omr)
        try await AccountStore(modelContainer: container).insert(account)
        let store = TransactionStore(modelContainer: container)
        let amount = Money(amountMinor: 500, currency: .omr)
        var tx = Transaction(accountId: account.id, amount: amount, direction: .debit, date: Date(),
                             merchantName: "First")
        let row = StatementCandidate(amount: amount, direction: .debit, date: tx.date, merchant: nil, rawLine: "Sample")
        let selection = StatementImportSelection(candidate: row, reference: "source",
                                                 reviewedMatches: [StatementMatchEvidence(tx)])
        tx.merchantName = "Second"
        try await store.insert(tx)
        let result = try await store.importStatement([selection], accountId: account.id, inboxId: UUID())
        XCTAssertEqual(result.outcomes, [.needsReview(.matchesChanged([StatementMatchEvidence(tx)]))])
        let saved = try await store.fetchAll()
        XCTAssertEqual(saved.count, 1)
    }
}

extension StatementTextParserTests {
    func testExpiredBudgetPreventsTableParsing() {
        XCTAssertThrowsError(try StatementTextParser.parseOMRBankTable(pages: [], deadline: .now - .seconds(1))) {
            XCTAssertEqual($0 as? OnDeviceOCRError, .limitExceeded)
        }
    }
}
