// v0.5.3-alpha — Cash account support.
// Done-when: a cash account participates in balance scopes.
// Ties the account editor's cash output (`AccountDraft`, type .cash) to `BalanceService` scopes,
// proving a bankless cash wallet is a first-class participant in balances.
import XCTest
@testable import Ghawazi

final class CashAccountTests: XCTestCase {

    private let service = BalanceService()

    // MARK: - Editor output

    func testCashDraftBuildsBanklessCashAccount() throws {
        let cash = try AccountDraft(name: "Wallet", bankName: "ignored", type: .cash, currency: .omr, isArchived: false)
            .makeAccount().get()
        XCTAssertEqual(cash.type, .cash)
        XCTAssertTrue(cash.isCash)
        XCTAssertNil(cash.bankName, "a cash wallet has no institution")
    }

    // MARK: - Fixtures

    /// A cash account built the way the editor builds it, plus a bank account, with transactions.
    private func cashScenario() throws -> (cash: Account, bank: Account, txs: [Transaction]) {
        let cash = try AccountDraft(name: "Wallet", bankName: "", type: .cash, currency: .omr, isArchived: false)
            .makeAccount().get()
        let bank = Account(name: "Current", bankName: "Bank Muscat", type: .debit, currency: .omr)
        let txs = [
            tx(cash.id, 50_000, .credit),   // cash funded: +50.000
            tx(cash.id, 5_000, .debit),     // cash spent:  -5.000
            tx(bank.id, 100_000, .credit),  // unrelated bank income
        ]
        return (cash, bank, txs)
    }

    private func tx(_ accountId: UUID, _ minor: Int64, _ direction: TransactionDirection) -> Transaction {
        Transaction(accountId: accountId, amount: Money(amountMinor: minor, currency: .omr), direction: direction, date: Date())
    }

    // MARK: - Participation in scopes

    func testCashParticipatesInCombinedCashScope() throws {
        let s = try cashScenario()
        let result = service.balance(for: .combinedCash, accounts: [s.cash, s.bank], transactions: s.txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 45_000, "only the cash wallet: 50.000 − 5.000")
    }

    func testCashParticipatesInCombinedAllScope() throws {
        let s = try cashScenario()
        let result = service.balance(for: .combinedAll, accounts: [s.cash, s.bank], transactions: s.txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 145_000, "cash 45.000 + bank 100.000")
    }

    func testCashParticipatesInItsOwnAccountScope() throws {
        let s = try cashScenario()
        let result = service.balance(for: .account(s.cash.id), accounts: [s.cash, s.bank], transactions: s.txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 45_000)
    }

    func testArchivedCashExcludedFromCombinedCashButIncludedWhenSelected() throws {
        var s = try cashScenario()
        s.cash.isArchived = true
        let accounts = [s.cash, s.bank]

        let combined = service.balance(for: .combinedCash, accounts: accounts, transactions: s.txs)
        XCTAssertTrue(combined.isEmpty, "archived cash drops out of the combined-cash scope")

        let explicit = service.balance(for: .account(s.cash.id), accounts: accounts, transactions: s.txs)
        XCTAssertEqual(explicit.amount(in: .omr).amountMinor, 45_000, "still reachable when named explicitly")
    }

    // MARK: - Sample data

    func testSampleDataCashWalletShowsInCombinedCash() {
        let cashAccounts = BalanceScope.combinedCash.resolve(against: SampleData.accounts)
        XCTAssertEqual(cashAccounts.count, 1, "sample set includes a cash wallet")
        XCTAssertEqual(cashAccounts.first?.type, .cash)

        let result = service.balance(for: .combinedCash, accounts: SampleData.accounts, transactions: SampleData.transactions)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 50_000, "the sample cash credit")
    }
}
