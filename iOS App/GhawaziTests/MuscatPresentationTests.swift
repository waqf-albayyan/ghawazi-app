import XCTest
@testable import Ghawazi

@MainActor
final class MuscatPresentationTests: XCTestCase {
    private let amount = Money(amountMinor: 3_125, currency: .omr)

    private func transaction(_ direction: TransactionDirection, status: TransactionStatus = .posted,
                             linked: UUID? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: amount, direction: direction, date: Date(),
                    status: status, linkedTransferId: linked)
    }

    func testReceiptAndLedgerKeepSignedThreeDecimalAmounts() {
        for (kind, direction) in [(TransactionDirection.debit, MoneyDirectionStatus.loss), (.credit, .gain)] {
            let tx = transaction(kind)
            let label = TransactionAmountLabel(tx)
            XCTAssertEqual(label.amount, amount)
            XCTAssertEqual(label.direction, direction)
            XCTAssertEqual(label.amount?.decimalString, "3.125")
            let row = TransactionListViewModel.makeRows(transactions: [tx], accounts: [])[0]
            let ledger = TransactionAmountLabel(row, isTransfer: row.isTransfer)
            XCTAssertEqual(ledger.amount, label.amount)
            XCTAssertEqual(ledger.direction, label.direction)
        }
    }

    func testTransferLinksAndExplicitTransfersRemainNeutral() throws {
        XCTAssertEqual(TransactionAmountLabel(transaction(.debit, linked: UUID())).direction, .neutral)
        XCTAssertEqual(TransactionAmountLabel(transaction(.transfer)).direction, .neutral)
        var categorized = transaction(.debit)
        categorized.categoryId = try XCTUnwrap(ReportingService.canonicalTransfers.first)
        XCTAssertEqual(TransactionAmountLabel(categorized).direction, .neutral)
        let row = TransactionListViewModel.makeRows(transactions: [categorized], accounts: [])[0]
        XCTAssertEqual(TransactionAmountLabel(row, isTransfer: false).direction, .neutral)
    }

    func testUnconfirmedAttemptShowsNeitherFigureNorDirection() {
        let tx = transaction(.debit, status: .declined)
        let label = TransactionAmountLabel(tx)
        XCTAssertNil(label.amount)
        XCTAssertNil(label.direction)
        let row = TransactionListViewModel.makeRows(transactions: [tx], accounts: [])[0]
        XCTAssertNil(TransactionAmountLabel(row, isTransfer: false).amount)
    }

    func testUserConfirmedAttemptHasAnAmountWithoutDebitOrTransferSemantics() {
        var tx = transaction(.debit, status: .declined)
        tx.fieldProvenance = ["amount": .init(source: FieldProvenanceEntry.userSource, score: 1)]
        let label = TransactionAmountLabel(tx)
        XCTAssertEqual(label.amount, amount)
        XCTAssertNil(label.direction)
    }
}
