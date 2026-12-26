// v0.5.1-alpha — Selectable balance scopes.
// Done-when: switching scope recomputes a correct balance from transactions + snapshots.
// BalanceService is pure, so these exercise it directly with in-memory fixtures.
import XCTest
import SwiftData
@testable import Ghawazi

final class BalanceServiceTests: XCTestCase {

    private let service = BalanceService()

    // MARK: - Fixtures

    private let debitId  = UUID()
    private let cashId   = UUID()
    private let creditId = UUID()
    private let usdId    = UUID()

    private func account(_ id: UUID, type: AccountType, currency: Currency = .omr, archived: Bool = false) -> Account {
        Account(id: id, name: "acct-\(type)", bankName: type == .cash ? nil : "Bank", type: type, currency: currency, isArchived: archived)
    }

    private let base = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private func at(_ daysOffset: Int) -> Date { base.addingTimeInterval(Double(daysOffset) * 86_400) }

    private func tx(_ accountId: UUID, _ minor: Int64, _ direction: TransactionDirection, currency: Currency = .omr,
                    date: Date? = nil, status: TransactionStatus = .posted) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: minor, currency: currency),
            direction: direction,
            date: date ?? base,
            status: status
        )
    }

    private func snapshot(_ accountId: UUID, _ minor: Int64, currency: Currency = .omr, at capturedAt: Date) -> BalanceSnapshot {
        BalanceSnapshot(accountId: accountId, balance: Money(amountMinor: minor, currency: currency), capturedAt: capturedAt, source: .shortcutsSMS)
    }

    // MARK: - Running total (no snapshot)

    func testPerAccountRunningTotalFromZero() {
        let accounts = [account(debitId, type: .debit)]
        let txs = [
            tx(debitId, 100_000, .credit),   // +100.000
            tx(debitId, 30_000, .debit),     // -30.000
            tx(debitId, 20_000, .debit),     // -20.000
        ]
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: txs)
        XCTAssertTrue(result.isSingleCurrency)
        XCTAssertEqual(result.amount(in: .omr), Money(amountMinor: 50_000, currency: .omr))
    }

    func testDebitsSubtractCreditsAdd() {
        let accounts = [account(debitId, type: .debit)]
        let txs = [tx(debitId, 7_500, .debit)]   // -7.500
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, -7_500)
    }

    /// T1 — a transfer-typed entry must contribute 0 to a running balance (it is neutral).
    func testTransferIsNeutralInRunningBalance() {
        let accounts = [account(debitId, type: .debit)]
        let withTransfer = [
            tx(debitId, 50_000, .credit),    // +50.000
            tx(debitId, 20_000, .transfer),  //   0 (internal move)
            tx(debitId, 10_000, .debit),     // -10.000
        ]
        let withoutTransfer = [
            tx(debitId, 50_000, .credit),
            tx(debitId, 10_000, .debit),
        ]
        let a = service.balance(for: .account(debitId), accounts: accounts, transactions: withTransfer)
        let b = service.balance(for: .account(debitId), accounts: accounts, transactions: withoutTransfer)
        XCTAssertEqual(a.amount(in: .omr).amountMinor, 40_000)
        XCTAssertEqual(a.amount(in: .omr).amountMinor, b.amount(in: .omr).amountMinor)
    }

    func testEmptyAccountReportsZeroInItsCurrency() {
        let accounts = [account(debitId, type: .debit)]
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: [])
        XCTAssertFalse(result.isEmpty, "a known account always yields a (zero) figure")
        XCTAssertEqual(result.amount(in: .omr), Money.zero(in: .omr))
    }

    func testUnknownAccountScopeIsEmpty() {
        let result = service.balance(for: .account(UUID()), accounts: [account(debitId, type: .debit)], transactions: [])
        XCTAssertTrue(result.isEmpty)
    }

    func testAccountOpeningAnchorUsesInclusiveDateInLedgerAndProjection() {
        var bank = account(debitId, type: .debit)
        bank.openingBalance = Money(amountMinor: 10_000, currency: .omr)
        bank.openingBalanceAsOf = at(0)
        let txs = [
            tx(debitId, 8_000, .credit, date: at(-1)),
            tx(debitId, 1_000, .debit, date: at(0)),
            tx(debitId, 500, .credit, date: at(1))
        ]
        XCTAssertEqual(service.ledgerBalance(for: bank, transactions: txs).amountMinor, 9_500)
        let rows = txs.map { TransactionDTO(transaction: $0).analyticRow }
        XCTAssertEqual(service.balance(for: .account(bank.id), accounts: [bank], rows: rows).amount(in: .omr).amountMinor, 9_500)
        XCTAssertEqual(service.balance(for: .account(bank.id), accounts: [bank], summands: txs.map(BalanceSummand.init))
            .amount(in: .omr).amountMinor, 9_500)
        let legacy = BalanceSummand(accountId: bank.id, currencyCode: "OMR", currencyScale: 3, signedAmountMinor: 7_500)
        XCTAssertEqual(service.balance(for: .account(bank.id), accounts: [bank], summands: [legacy])
            .amount(in: .omr).amountMinor, 7_500)
    }

    func testNewerSnapshotSupersedesOpeningAndExcludesItsOwnMovement() {
        var bank = account(debitId, type: .debit)
        bank.openingBalance = Money(amountMinor: 10_000, currency: .omr)
        bank.openingBalanceAsOf = at(0)
        let txs = [
            tx(debitId, 1_000, .debit, date: at(1)),
            tx(debitId, 500, .credit, date: at(2))
        ]
        let old = snapshot(debitId, 1_000, at: at(-1))
        let newer = snapshot(debitId, 20_000, at: at(1))
        XCTAssertEqual(service.ledgerBalance(for: bank, transactions: txs, snapshots: [old]).amountMinor, 9_500)
        XCTAssertEqual(service.ledgerBalance(for: bank, transactions: txs, snapshots: [old, newer]).amountMinor, 20_500)
    }

    // MARK: - Snapshot anchoring

    func testSnapshotAnchorPlusLaterTransactions() {
        let accounts = [account(debitId, type: .debit)]
        let snaps = [snapshot(debitId, 100_000, at: at(0))]   // balance 100.000 at day 0
        let txs = [
            tx(debitId, 50_000, .debit, date: at(-1)),   // before snapshot — already reflected, ignored
            tx(debitId, 10_000, .debit, date: at(0)),    // exactly at snapshot — ignored (no double count)
            tx(debitId, 5_000,  .credit, date: at(1)),   // after snapshot — +5.000
        ]
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: txs, snapshots: snaps)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 105_000)
    }

    func testMostRecentSnapshotWins() {
        let accounts = [account(debitId, type: .debit)]
        let snaps = [
            snapshot(debitId, 100_000, at: at(0)),
            snapshot(debitId, 80_000,  at: at(5)),   // newer anchor
        ]
        let txs = [tx(debitId, 2_000, .credit, date: at(6))]  // after newest snapshot
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: txs, snapshots: snaps)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 82_000)
    }

    // MARK: - J2-11 declined rows never move the balance

    func testDeclinedTransactionIsExcludedFromRunningTotal() {
        let accounts = [account(debitId, type: .debit)]
        let txs = [
            tx(debitId, 100_000, .credit),
            tx(debitId, 40_000, .debit, status: .declined),   // attempt rejected — no money moved
        ]
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 100_000, "the declined debit must not reduce the balance")
    }

    func testDeclinedTransactionIsExcludedAfterAnAnchor() {
        let accounts = [account(debitId, type: .debit)]
        let snaps = [snapshot(debitId, 100_000, at: at(0))]
        let txs = [
            tx(debitId, 40_000, .debit, date: at(1), status: .declined),   // after anchor, but declined
            tx(debitId, 5_000, .credit, date: at(2)),
        ]
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: txs, snapshots: snaps)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 105_000, "declined row excluded even past the anchor")
    }

    // MARK: - J2-11 the summand path excludes declined rows too

    func testSummandBalanceExcludesDeclinedRows() {
        let acct = account(debitId, type: .debit)
        let summands = [
            BalanceSummand(accountId: debitId, currencyCode: "OMR", currencyScale: 3, signedAmountMinor: 100_000),
            BalanceSummand(accountId: debitId, currencyCode: "OMR", currencyScale: 3, signedAmountMinor: -40_000, isDeclined: true),
        ]
        let result = service.balance(for: .account(debitId), accounts: [acct], summands: summands)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 100_000)
    }

    // MARK: - J2-02 hero display ordering (home-currency-first, then largest absolute)

    func testHeroOrderedPutsHomeCurrencyFirstEvenWhenNotAlphabeticallyFirst() {
        let totals = [
            Money(amountMinor: 500, currency: .aed),        // AED 5.00 — sorts before OMR alphabetically
            Money(amountMinor: 2_400_000, currency: .omr),  // OMR 2,400.000 — the real dominant balance
        ]
        let ordered = BalanceService.heroOrdered(totals, homeCurrency: .omr)
        XCTAssertEqual(ordered.map(\.currency.code), ["OMR", "AED"])
    }

    func testHeroOrderedFallsBackToLargestAbsoluteWhenNoHomeCurrencyMatch() {
        let totals = [
            Money(amountMinor: 500, currency: .aed),
            Money(amountMinor: 50_000, currency: .usd),
        ]
        let ordered = BalanceService.heroOrdered(totals, homeCurrency: .omr)
        XCTAssertEqual(ordered.map(\.currency.code), ["USD", "AED"], "neither is home currency, so largest absolute leads")
    }

    // MARK: - Combined scopes

    func testCombinedCashOnlySumsCashAccounts() {
        let accounts = [account(debitId, type: .debit), account(cashId, type: .cash)]
        let txs = [
            tx(debitId, 100_000, .credit),
            tx(cashId, 25_000, .credit),
        ]
        let result = service.balance(for: .combinedCash, accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 25_000)
    }

    func testCombinedAllSumsEveryActiveAccount() {
        let accounts = [account(debitId, type: .debit), account(cashId, type: .cash)]
        let txs = [
            tx(debitId, 100_000, .credit),
            tx(cashId, 25_000, .credit),
        ]
        let result = service.balance(for: .combinedAll, accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 125_000)
    }

    func testCombinedAllExcludesArchived() {
        let accounts = [
            account(debitId, type: .debit),
            account(cashId, type: .cash, archived: true),
        ]
        let txs = [tx(debitId, 100_000, .credit), tx(cashId, 25_000, .credit)]
        let result = service.balance(for: .combinedAll, accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 100_000, "archived account is excluded")
    }

    func testCustomScopeSumsOnlyListedAccounts() {
        let accounts = [account(debitId, type: .debit), account(cashId, type: .cash), account(creditId, type: .credit)]
        let txs = [
            tx(debitId, 100_000, .credit),
            tx(cashId, 25_000, .credit),
            tx(creditId, 40_000, .debit),
        ]
        let result = service.balance(for: .custom([debitId, cashId]), accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 125_000)
    }

    // MARK: - Credit-card sign convention

    func testCreditCardSpendingIsNegative() {
        let accounts = [account(creditId, type: .credit)]
        let txs = [tx(creditId, 40_000, .debit)]   // a purchase on a card
        let result = service.balance(for: .account(creditId), accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, -40_000, "spending on a card shows as owed (negative)")
    }

    // MARK: - Multi-currency (no implicit FX)

    func testCombinedScopeKeepsCurrenciesSeparate() {
        let accounts = [account(debitId, type: .debit, currency: .omr), account(usdId, type: .debit, currency: .usd)]
        let txs = [
            tx(debitId, 100_000, .credit, currency: .omr),   // OMR 100.000
            tx(usdId, 5_000, .credit, currency: .usd),       // USD 50.00
        ]
        let result = service.balance(for: .combinedAll, accounts: accounts, transactions: txs)
        XCTAssertFalse(result.isSingleCurrency)
        XCTAssertEqual(result.totals.count, 2)
        XCTAssertEqual(result.totals.map(\.currency.code), ["OMR", "USD"], "sorted by code")
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 100_000)
        XCTAssertEqual(result.amount(in: .usd).amountMinor, 5_000)
        XCTAssertEqual(result.amount(in: .eur), Money.zero(in: .eur), "absent currency reads as zero")
    }

    func testForeignCurrencyTransactionIsIgnoredForAccount() {
        // A transaction in a different currency than its account must not corrupt the total.
        let accounts = [account(debitId, type: .debit, currency: .omr)]
        let txs = [
            tx(debitId, 100_000, .credit, currency: .omr),   // counted
            tx(debitId, 5_000, .debit, currency: .usd),      // ignored (no FX)
        ]
        let result = service.balance(for: .account(debitId), accounts: accounts, transactions: txs)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 100_000)
    }

    // MARK: - Scope resolution & identity

    func testAccountScopeIncludesArchived() {
        let accounts = [account(debitId, type: .debit, archived: true)]
        XCTAssertEqual(BalanceScope.account(debitId).resolve(against: accounts).map(\.id), [debitId])
    }

    func testCombinedCashExcludesArchivedCash() {
        let accounts = [account(cashId, type: .cash, archived: true)]
        XCTAssertTrue(BalanceScope.combinedCash.resolve(against: accounts).isEmpty)
    }

    func testCustomScopeIgnoresUnknownIds() {
        let accounts = [account(debitId, type: .debit)]
        let resolved = BalanceScope.custom([debitId, UUID()]).resolve(against: accounts)
        XCTAssertEqual(resolved.map(\.id), [debitId])
    }

    func testCustomScopeIdIsOrderIndependent() {
        let a = UUID(), b = UUID()
        XCTAssertEqual(BalanceScope.custom([a, b]).id, BalanceScope.custom([b, a]).id)
    }

    func testAggregateScopeIdsAreStable() {
        XCTAssertEqual(BalanceScope.combinedAll.id, "combinedAll")
        XCTAssertEqual(BalanceScope.combinedCash.id, "combinedCash")
    }

    // MARK: - Repository convenience

    func testRepositoryConvenienceMatchesPureComputation() async throws {
        let store = try makeTransactionStore()
        let accounts = [account(debitId, type: .debit)]
        let t = tx(debitId, 60_000, .credit)
        try await store.insert(t)

        let viaRepo = try await service.balance(for: .account(debitId), accounts: accounts, using: store)
        XCTAssertEqual(viaRepo.amount(in: .omr).amountMinor, 60_000)
    }

    private func makeTransactionStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return TransactionStore(modelContainer: container)
    }
}
