// Task 52 — ATM cash reconciliation pure logic.
import XCTest
@testable import Ghawazi

final class ATMReconciliationTests: XCTestCase {

    private let svc = ATMReconciliation()
    private let cashCat = UUID()

    private func tx(_ minor: Int64, merchant: String?, category: UUID? = nil,
                    raw: String? = nil, dir: TransactionDirection = .debit) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr), direction: dir,
                    date: Date(), merchantName: merchant, categoryId: category, rawMessage: raw)
    }

    func testWithdrawalDetectionByMarker() {
        XCTAssertTrue(ATMReconciliation.isATMWithdrawal(tx(10_000, merchant: "ATM WITHDRAWAL MUSCAT")))
        XCTAssertTrue(ATMReconciliation.isATMWithdrawal(tx(10_000, merchant: nil, raw: "CASH WDL OMR 10.000")))
        XCTAssertFalse(ATMReconciliation.isATMWithdrawal(tx(10_000, merchant: "Lulu Hypermarket")))
        XCTAssertFalse(ATMReconciliation.isATMWithdrawal(tx(10_000, merchant: "ATM", dir: .credit)))
    }

    func testReconcileSubtractsLoggedCashSpend() {
        let txns = [
            tx(100_000, merchant: "ATM WDL"),                  // withdrawn 100.000
            tx(40_000,  merchant: "Local Souq", category: cashCat),   // cash spend 40.000
            tx(20_000,  merchant: "Cafe", category: cashCat),         // cash spend 20.000
            tx(99_000,  merchant: "Lulu"),                    // card spend, irrelevant
        ]
        let r = svc.reconcile(currency: .omr, transactions: txns, cashSpendCategoryId: cashCat)
        XCTAssertEqual(r.withdrawn.amountMinor, 100_000)
        XCTAssertEqual(r.accountedFor.amountMinor, 60_000)
        XCTAssertEqual(r.unaccounted.amountMinor, 40_000)
        XCTAssertEqual(r.withdrawalCount, 1)
        XCTAssertFalse(r.isReconciled)
    }

    func testUnaccountedFlooredAtZero() {
        let txns = [
            tx(50_000, merchant: "ATM"),
            tx(80_000, merchant: "Souq", category: cashCat),   // over-logged
        ]
        let r = svc.reconcile(currency: .omr, transactions: txns, cashSpendCategoryId: cashCat)
        XCTAssertEqual(r.unaccounted.amountMinor, 0)
        XCTAssertTrue(r.isReconciled)
    }

    func testWithdrawalNotDoubleCountedAsSpend() {
        // A tx that is an ATM withdrawal AND tagged to the cash category counts only as a withdrawal.
        let txns = [tx(50_000, merchant: "ATM WDL", category: cashCat)]
        let r = svc.reconcile(currency: .omr, transactions: txns, cashSpendCategoryId: cashCat)
        XCTAssertEqual(r.withdrawn.amountMinor, 50_000)
        XCTAssertEqual(r.accountedFor.amountMinor, 0)
        XCTAssertEqual(r.unaccounted.amountMinor, 50_000)
    }
}
