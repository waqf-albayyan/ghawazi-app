// Feature B — background parse-outcome notifications (successful / needs-review) and the OPTIONAL
// untracked-balance-change push. Pure decision-engine tests: no notification center, no UI.
import XCTest
@testable import Ghawazi

final class NotificationDecisionEngineParseOutcomeTests: XCTestCase {

    private let engine = NotificationDecisionEngine()

    private func tx(
        minor: Int64 = 25_500, direction: TransactionDirection = .debit,
        merchant: String? = "Carrefour", categoryId: UUID? = nil
    ) -> Transaction {
        Transaction(
            accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
            direction: direction, date: Date(timeIntervalSince1970: 1_700_000_000),
            merchantName: merchant, categoryId: categoryId
        )
    }

    // MARK: - 61 Successful parse

    func testTransactionParsedCarriesAmountMerchantAccount() {
        let decision = engine.transactionParsed(for: tx(), accountName: "Bank Muscat ****1017", categoryName: nil)
        XCTAssertEqual(decision.kind, .transactionParsed)
        XCTAssertEqual(decision.titleKey, "notif.parsed.title")
        XCTAssertEqual(decision.bodyKey, "notif.parsed.body")
        XCTAssertEqual(decision.bodyArguments.count, 3)
        XCTAssertTrue(decision.bodyArguments.contains("Carrefour"))
        XCTAssertTrue(decision.bodyArguments.contains("Bank Muscat ****1017"))
        XCTAssertFalse(decision.isSensitive)
    }

    func testTransactionParsedWithCategoryUsesTheCategoryVariant() {
        let decision = engine.transactionParsed(for: tx(), accountName: "Bank Muscat", categoryName: "Grocery")
        XCTAssertEqual(decision.bodyKey, "notif.parsed.body.category")
        XCTAssertEqual(decision.bodyArguments.count, 4)
        XCTAssertTrue(decision.bodyArguments.contains("Grocery"))
    }

    func testTransactionParsedFallsBackWhenNamesAreMissing() {
        let decision = engine.transactionParsed(for: tx(merchant: nil), accountName: nil, categoryName: nil)
        XCTAssertEqual(decision.bodyKey, "notif.parsed.body")
        // Never blank — a missing name degrades to the "unknown" fallback, never an empty string.
        XCTAssertTrue(decision.bodyArguments.allSatisfy { !$0.isEmpty })
    }

    func testTransactionParsedIdIsStablePerTransaction() {
        let t = tx()
        let a = engine.transactionParsed(for: t, accountName: "A", categoryName: nil)
        let b = engine.transactionParsed(for: t, accountName: "A", categoryName: nil)
        XCTAssertEqual(a.id, b.id, "the same transaction must always yield the same de-dupe id")
    }

    func testTransactionParsedThreadsSensitiveFlag() {
        let decision = engine.transactionParsed(for: tx(), accountName: "A", categoryName: nil, isSensitive: true)
        XCTAssertTrue(decision.isSensitive)
    }

    // MARK: - 62 Needs review

    func testParseNeedsReviewIsAmountAndMerchantFree() {
        let decision = engine.parseNeedsReview(for: tx())
        XCTAssertEqual(decision.kind, .parseNeedsReview)
        XCTAssertTrue(decision.bodyArguments.isEmpty, "must not carry the amount/merchant even in the body arguments")
    }

    func testParseNeedsReviewIsDistinctFromTransactionParsed() {
        let t = tx()
        let success = engine.transactionParsed(for: t, accountName: "A", categoryName: nil)
        let needsReview = engine.parseNeedsReview(for: t)
        XCTAssertNotEqual(success.kind, needsReview.kind)
        XCTAssertNotEqual(success.titleKey, needsReview.titleKey)
        XCTAssertNotEqual(success.id, needsReview.id, "distinct kinds must never collide on the scheduler's id")
    }

    // MARK: - Untracked-balance-change (optional push)

    func testUntrackedBalanceChangeArrivedVsLeftWording() {
        let arrived = engine.untrackedBalanceChange(
            accountName: "Bank Muscat", delta: Money(amountMinor: 12_500, currency: .omr),
            moneyArrived: true, messageDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let left = engine.untrackedBalanceChange(
            accountName: "Bank Muscat", delta: Money(amountMinor: 12_500, currency: .omr),
            moneyArrived: false, messageDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertEqual(arrived.kind, .untrackedBalanceChange)
        XCTAssertNotEqual(arrived.bodyKey, left.bodyKey)
        XCTAssertEqual(arrived.bodyArguments.count, 2)
    }
}
