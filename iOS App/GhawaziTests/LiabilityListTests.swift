// v0.5.2-alpha — Liabilities.
// Done-when: credit outstanding + installments show as a coherent owed total.
// The view body can't be unit-tested headlessly, so these exercise the pure `LiabilityCalculator`
// the view renders from.
import XCTest
@testable import Ghawazi

final class LiabilityListTests: XCTestCase {

    // MARK: - Fixtures

    private func liability(
        _ name: String = "Item",
        type: LiabilityType = .installment,
        total: Int64 = 100_000,
        remaining: Int64,
        currency: Currency = .omr,
        settled: Bool = false,
        due: Date? = nil
    ) -> Liability {
        Liability(
            name: name,
            type: type,
            totalAmount: Money(amountMinor: total, currency: currency),
            remainingAmount: Money(amountMinor: remaining, currency: currency),
            dueDate: due,
            isSettled: settled
        )
    }

    // MARK: - The done-when: credit outstanding + installments → one coherent total

    func testCreditOutstandingAndInstallmentsSumIntoOwedTotal() {
        let liabilities = [
            liability("Card", type: .creditCard, remaining: 420_000),
            liability("MacBook", type: .installment, remaining: 350_000),
        ]
        let totals = LiabilityCalculator.owedTotals(liabilities)
        XCTAssertEqual(totals.count, 1, "single currency → one total")
        XCTAssertEqual(totals.first, Money(amountMinor: 770_000, currency: .omr))
    }

    // MARK: - Owed totals

    func testSettledLiabilitiesAreExcludedFromTotal() {
        let liabilities = [
            liability("Active", remaining: 100_000),
            liability("Paid off", remaining: 0, settled: true),
            liability("Also paid", total: 50_000, remaining: 50_000, settled: true),
        ]
        let totals = LiabilityCalculator.owedTotals(liabilities)
        XCTAssertEqual(totals.first?.amountMinor, 100_000)
    }

    func testEmptyWhenNothingOwed() {
        XCTAssertTrue(LiabilityCalculator.owedTotals([]).isEmpty)
        XCTAssertTrue(LiabilityCalculator.owedTotals([liability("Paid", remaining: 0, settled: true)]).isEmpty)
    }

    func testMultiCurrencyOwedKeptSeparate() {
        let liabilities = [
            liability("OMR loan", type: .loan, remaining: 1_000_000, currency: .omr),
            liability("USD card", type: .creditCard, remaining: 5_000, currency: .usd),
        ]
        let totals = LiabilityCalculator.owedTotals(liabilities)
        XCTAssertEqual(totals.map(\.currency.code), ["OMR", "USD"], "sorted by code, no FX blend")
        XCTAssertEqual(totals.first?.amountMinor, 1_000_000)
        XCTAssertEqual(totals.last?.amountMinor, 5_000)
    }

    // MARK: - Unsettled filter

    func testUnsettledExcludesSettled() {
        let active = liability("A", remaining: 10_000)
        let done = liability("B", remaining: 0, settled: true)
        XCTAssertEqual(LiabilityCalculator.unsettled([active, done]).map(\.name), ["A"])
    }

    // MARK: - Sections

    func testSectionsGroupByTypeInStableOrder() {
        let liabilities = [
            liability("Loan", type: .loan, remaining: 1_000),
            liability("Card", type: .creditCard, remaining: 2_000),
            liability("BNPL", type: .installment, remaining: 3_000),
        ]
        let sections = LiabilityCalculator.sections(liabilities)
        XCTAssertEqual(sections.map(\.type), [.creditCard, .installment, .loan], "credit cards first, then installments, then loans")
    }

    func testEmptyTypesAreOmittedFromSections() {
        let sections = LiabilityCalculator.sections([liability("Card", type: .creditCard, remaining: 2_000)])
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.type, .creditCard)
    }

    func testSettledLiabilitiesProduceNoSection() {
        let sections = LiabilityCalculator.sections([liability("Paid", type: .loan, remaining: 0, settled: true)])
        XCTAssertTrue(sections.isEmpty)
    }

    func testSectionSubtotalMatchesItsLiabilities() {
        let liabilities = [
            liability("Card A", type: .creditCard, remaining: 100_000),
            liability("Card B", type: .creditCard, remaining: 250_000),
            liability("Loan", type: .loan, remaining: 1_000_000),
        ]
        let sections = LiabilityCalculator.sections(liabilities)
        let cards = sections.first { $0.type == .creditCard }
        XCTAssertEqual(cards?.subtotals.first?.amountMinor, 350_000)
    }

    func testSectionSortsByDueDateThenName() {
        let soon = Date(timeIntervalSinceReferenceDate: 1_000)
        let later = Date(timeIntervalSinceReferenceDate: 2_000)
        let liabilities = [
            liability("Zebra", type: .installment, remaining: 1, due: later),
            liability("Apple", type: .installment, remaining: 1, due: soon),
            liability("Undated", type: .installment, remaining: 1, due: nil),
        ]
        let section = LiabilityCalculator.sections(liabilities).first { $0.type == .installment }
        XCTAssertEqual(section?.liabilities.map(\.name), ["Apple", "Zebra", "Undated"], "soonest due first, undated last")
    }

    // MARK: - Sample data sanity

    func testSampleLiabilitiesProduceACoherentTotal() {
        let totals = LiabilityCalculator.owedTotals(SampleData.liabilities)
        XCTAssertEqual(totals.count, 1)
        XCTAssertEqual(totals.first?.amountMinor, 3_970_000, "420.000 + 350.000 + 3200.000 OMR")
    }

    // MARK: - OPT-006 — a logged payment posts a mirroring debit Transaction

    func testDebitTransactionMirrorsThePayment() {
        let l = liability("MacBook", type: .installment, remaining: 350_000)
        let account = UUID()
        let applied = Money(amountMinor: 50_000, currency: .omr)   // the store-clamped applied amount
        let tx = LogPaymentSheet.debitTransaction(for: l, applied: applied, accountId: account, categories: [])
        XCTAssertEqual(tx.accountId, account)
        XCTAssertEqual(tx.amount, applied, "posts the APPLIED amount (post-clamp), same currency/scale")
        XCTAssertEqual(tx.direction, .debit)
        XCTAssertEqual(tx.merchantName, "MacBook")
        XCTAssertFalse(tx.excludedFromReports, "debt paydown must COUNT in reports/budgets")
        XCTAssertNil(tx.categoryId, "no Loans category supplied → uncategorized")
    }

    func testDebitTransactionFilesUnderLoansCategoryWhenPresent() {
        let l = liability("Personal loan", type: .loan, remaining: 200_000)
        let loans = Category(nameEn: "Loans", nameAr: "قروض", direction: .expense)
        let food = Category(nameEn: "Food & Drink", nameAr: "طعام وشراب", direction: .expense)
        let tx = LogPaymentSheet.debitTransaction(
            for: l, applied: Money(amountMinor: 100_000, currency: .omr),
            accountId: UUID(), categories: [food, loans]
        )
        XCTAssertEqual(tx.categoryId, loans.id, "matches the Loans expense category case-insensitively")
    }

    func testDebitTransactionIgnoresIncomeCategoryNamedLoans() {
        let l = liability("Loan", type: .loan, remaining: 100_000)
        // A same-named category with the WRONG direction must not be used (a debit payment is an expense).
        let incomeLoans = Category(nameEn: "Loans", nameAr: "قروض", direction: .income)
        let tx = LogPaymentSheet.debitTransaction(
            for: l, applied: Money(amountMinor: 10_000, currency: .omr),
            accountId: UUID(), categories: [incomeLoans]
        )
        XCTAssertNil(tx.categoryId)
    }
}
