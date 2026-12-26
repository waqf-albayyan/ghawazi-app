// Verifies v0.1.2 domain models: Transaction, Account, Category — value types, stable ids,
// correct use of Money/TransactionDirection/Confidence/CategoryDirection.
import XCTest
@testable import Ghawazi

final class DomainModelTests: XCTestCase {

    // MARK: - AccountType raw-value stability

    func testAccountTypeRawValues() {
        XCTAssertEqual(AccountType.debit.rawValue,   "debit")
        XCTAssertEqual(AccountType.credit.rawValue,  "credit")
        XCTAssertEqual(AccountType.savings.rawValue, "savings")
        XCTAssertEqual(AccountType.cash.rawValue,    "cash")
    }

    // MARK: - Account

    func testAccountIdIsStable() {
        let fixed = UUID()
        let a = Account(id: fixed, name: "BankMuscat Current", type: .debit, currency: .omr)
        XCTAssertEqual(a.id, fixed)
    }

    func testAccountDefaultsToNotArchived() {
        let a = Account(name: "Savings", type: .savings, currency: .omr)
        XCTAssertFalse(a.isArchived)
    }

    func testAccountCreditCardFlag() {
        let card = Account(name: "Visa", type: .credit, currency: .omr)
        XCTAssertTrue(card.isCreditCard)
        XCTAssertFalse(card.isCash)
    }

    func testAccountCashFlag() {
        let wallet = Account(name: "Wallet", type: .cash, currency: .omr)
        XCTAssertTrue(wallet.isCash)
        XCTAssertFalse(wallet.isCreditCard)
    }

    func testAccountCodableRoundTrip() throws {
        let a = Account(name: "Test", bankName: "Alizz", type: .debit, currency: .omr)
        let data = try JSONEncoder().encode(a)
        let decoded = try JSONDecoder().decode(Account.self, from: data)
        XCTAssertEqual(decoded, a)
    }

    // MARK: - Category

    func testCategoryIdIsStable() {
        let fixed = UUID()
        let c = Category(id: fixed, nameEn: "Food", nameAr: "طعام", direction: .expense)
        XCTAssertEqual(c.id, fixed)
    }

    func testCategoryIsTopLevel() {
        let parent = Category(nameEn: "Food", nameAr: "طعام", direction: .expense)
        XCTAssertTrue(parent.isTopLevel)
        let child = Category(nameEn: "Coffee", nameAr: "قهوة", direction: .expense, parentId: parent.id)
        XCTAssertFalse(child.isTopLevel)
        XCTAssertEqual(child.parentId, parent.id)
    }

    func testCategoryLocalizedNameArabic() {
        let c = Category(nameEn: "Salaries", nameAr: "رواتب", direction: .income)
        let arLocale = Locale(identifier: "ar")
        XCTAssertEqual(c.localizedName(locale: arLocale), "رواتب")
    }

    func testCategoryLocalizedNameEnglishFallback() {
        let c = Category(nameEn: "Salaries", nameAr: "رواتب", direction: .income)
        let enLocale = Locale(identifier: "en")
        XCTAssertEqual(c.localizedName(locale: enLocale), "Salaries")
    }

    func testCategoryIncomeDirection() {
        let c = Category(nameEn: "Salary", nameAr: "راتب", direction: .income)
        XCTAssertEqual(c.direction, .income)
    }

    func testCategoryTransferDirection() {
        let c = Category(nameEn: "ATM", nameAr: "صراف", direction: .transfer)
        XCTAssertEqual(c.direction, .transfer)
    }

    func testCategoryCodableRoundTrip() throws {
        let c = Category(nameEn: "Grocery", nameAr: "بقالة", direction: .expense)
        let data = try JSONEncoder().encode(c)
        let decoded = try JSONDecoder().decode(Category.self, from: data)
        XCTAssertEqual(decoded, c)
    }

    // MARK: - Transaction

    func testTransactionIdIsStable() {
        let fixed = UUID()
        let t = makeTransaction(id: fixed)
        XCTAssertEqual(t.id, fixed)
    }

    func testTransactionUsesMoneyCorrectly() {
        let amount = Money(amountMinor: 5500, currency: .omr)   // OMR 5.500
        let t = makeTransaction(amount: amount)
        XCTAssertEqual(t.amount.amountMinor, 5500)
        XCTAssertEqual(t.amount.currency, .omr)
    }

    func testTransactionDebitDirection() {
        let t = makeTransaction(direction: .debit)
        XCTAssertTrue(t.isDebit)
        XCTAssertFalse(t.isCredit)
        XCTAssertEqual(t.signedAmountMinor, -t.amount.amountMinor)
    }

    func testTransactionCreditDirection() {
        let t = makeTransaction(direction: .credit)
        XCTAssertTrue(t.isCredit)
        XCTAssertFalse(t.isDebit)
        XCTAssertEqual(t.signedAmountMinor, t.amount.amountMinor)
    }

    /// T1 — the single most safety-critical invariant of the transfer addition: an internal move is
    /// balance-neutral. signedAmountMinor must be 0, and the amount-display sign must be empty.
    func testTransactionTransferDirectionIsNeutral() {
        let t = makeTransaction(direction: .transfer)
        XCTAssertTrue(t.isTransfer)
        XCTAssertFalse(t.isDebit)
        XCTAssertFalse(t.isCredit)
        XCTAssertEqual(t.signedAmountMinor, 0)
        XCTAssertEqual(t.displaySignPrefix, "")
    }

    func testTransactionLowConfidencePreserved() {
        let t = makeTransaction(confidence: .low)
        XCTAssertEqual(t.confidence.level, .low)
    }

    func testTransactionDefaultConfidenceIsHigh() {
        let t = Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 1000, currency: .omr),
            direction: .debit,
            date: Date()
        )
        XCTAssertEqual(t.confidence.level, .high)
    }

    func testTransactionCodableRoundTrip() throws {
        let t = makeTransaction()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(t)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Transaction.self, from: data)
        XCTAssertEqual(decoded, t)
    }

    // MARK: - Helpers

    private func makeTransaction(
        id: UUID = UUID(),
        amount: Money = Money(amountMinor: 2500, currency: .omr),
        direction: TransactionDirection = .debit,
        confidence: Confidence = .high
    ) -> Transaction {
        Transaction(
            id: id,
            accountId: UUID(),
            amount: amount,
            direction: direction,
            date: Date(timeIntervalSinceReferenceDate: 0),
            merchantName: "Test Merchant",
            confidence: confidence,
            createdAt: Date(timeIntervalSinceReferenceDate: 0)
        )
    }
}
