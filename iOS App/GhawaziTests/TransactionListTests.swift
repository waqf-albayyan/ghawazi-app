// v0.4.0-alpha — Transaction list.
// Done-when: the list shows stored transactions (merchant, bank, amount, date) in both light/dark.
// The SwiftUI body can't be tested headlessly, so these cover the view model's pure row mapping
// (the merchant/bank/amount/date the rows carry, fallback, ordering) and the repository-backed
// load() path. The in-memory repository double lives in ProtocolTests.swift (same target).
import XCTest
@testable import Ghawazi

@MainActor
final class TransactionListTests: XCTestCase {

    // MARK: - Fixtures

    private let bankAccountId = UUID(uuidString: "B0000001-0000-0000-0000-000000000001")!
    private let cashAccountId = UUID(uuidString: "B0000001-0000-0000-0000-000000000002")!
    /// PART A — a non-cash account whose bank was never named (as distinct from a cash wallet, which has
    /// no institution concept at all).
    private let unnamedBankAccountId = UUID(uuidString: "B0000001-0000-0000-0000-000000000003")!

    private var accounts: [Account] {
        [
            Account(id: bankAccountId, name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr),
            Account(id: cashAccountId, name: "Cash Wallet", bankName: nil, type: .cash, currency: .omr),
            Account(id: unnamedBankAccountId, name: "Unnamed Card", bankName: nil, type: .debit, currency: .omr)
        ]
    }

    private func tx(
        merchant: String?,
        accountId: UUID,
        amountMinor: Int64 = 12_500,
        direction: TransactionDirection = .debit,
        confidence: Confidence = .high,
        date: Date
    ) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: amountMinor, currency: .omr),
            direction: direction,
            date: date,
            merchantName: merchant,
            confidence: confidence
        )
    }

    private func date(_ epoch: TimeInterval) -> Date { Date(timeIntervalSince1970: epoch) }

    // MARK: - Pure mapping (merchant, bank, amount, date)

    func testRowCarriesMerchantBankAmountAndDate() throws {
        let when = date(1_700_000_000)
        let transaction = tx(merchant: "Lulu Hypermarket", accountId: bankAccountId, amountMinor: 12_500, date: when)

        let rows = TransactionListViewModel.makeRows(transactions: [transaction], accounts: accounts)

        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.id, transaction.id)
        XCTAssertEqual(row.merchant, "Lulu Hypermarket")
        XCTAssertEqual(row.bankName, "Bank Muscat", "bank is resolved from the owning account")
        XCTAssertEqual(row.amount.amountMinor, 12_500)
        XCTAssertEqual(row.amount.currency.code, "OMR")
        XCTAssertEqual(row.date, when)
        XCTAssertEqual(row.direction, .debit)
    }

    func testMissingMerchantGetsFallback() {
        let rows = TransactionListViewModel.makeRows(
            transactions: [tx(merchant: nil, accountId: bankAccountId, date: date(1))],
            accounts: accounts
        )
        XCTAssertEqual(rows.first?.merchant, TransactionListViewModel.unknownMerchant)
    }

    func testBlankMerchantGetsFallback() {
        let rows = TransactionListViewModel.makeRows(
            transactions: [tx(merchant: "   ", accountId: bankAccountId, date: date(1))],
            accounts: accounts
        )
        XCTAssertEqual(rows.first?.merchant, TransactionListViewModel.unknownMerchant)
    }

    func testCashAccountHasNoBankName() {
        let rows = TransactionListViewModel.makeRows(
            transactions: [tx(merchant: "Souq", accountId: cashAccountId, date: date(1))],
            accounts: accounts
        )
        XCTAssertNil(rows.first?.bankName, "a cash wallet has no institution concept at all — stays nil")
    }

    /// PART A — a non-cash account whose `bankName` is nil (never named) resolves to the honest
    /// `Institution.unknown` label instead of silently omitting the bank subtitle.
    func testUnnamedBankAccountShowsUnknownBank() {
        let rows = TransactionListViewModel.makeRows(
            transactions: [tx(merchant: "X", accountId: unnamedBankAccountId, date: date(1))],
            accounts: accounts
        )
        XCTAssertEqual(rows.first?.bankName, Institution.unknown.localizedName())
    }

    /// PART A — no matching account resolved at all (a stale/unmapped `accountId`) is likewise a genuine
    /// "bank not identified" case, not the cash-wallet exemption — it also shows Unknown.
    func testUnknownAccountShowsUnknownBank() {
        let rows = TransactionListViewModel.makeRows(
            transactions: [tx(merchant: "X", accountId: UUID(), date: date(1))],
            accounts: accounts
        )
        XCTAssertEqual(rows.first?.bankName, Institution.unknown.localizedName(),
                       "no matching account → the bank couldn't be identified, but the row still shows")
        XCTAssertEqual(rows.count, 1)
    }

    func testMakeRowsPreservesStoreOrder() {
        // PERF-11: sorting moved into the store (TransactionStore.fetch(query:) returns newest-first),
        // so makeRows is now a pure mapping that PRESERVES the given order rather than re-sorting. The
        // newest-first guarantee is exercised end-to-end in testLoadPopulatesRowsFromRepository.
        let newest = tx(merchant: "Newest", accountId: bankAccountId, date: date(3_000))
        let middle = tx(merchant: "Middle", accountId: bankAccountId, date: date(2_000))
        let oldest = tx(merchant: "Oldest", accountId: bankAccountId, date: date(1_000))

        let rows = TransactionListViewModel.makeRows(transactions: [newest, middle, oldest], accounts: accounts)

        XCTAssertEqual(rows.map(\.merchant), ["Newest", "Middle", "Oldest"])
    }

    func testCreditDirectionIsCarried() {
        let rows = TransactionListViewModel.makeRows(
            transactions: [tx(merchant: "Employer", accountId: bankAccountId, direction: .credit, date: date(1))],
            accounts: accounts
        )
        XCTAssertEqual(rows.first?.direction, .credit)
    }

    // MARK: - Confidence level (drives the inline low/medium badge — v0.4.2)

    func testRowCarriesConfidenceLevel() {
        let levels: [ConfidenceLevel: Confidence] = [.high: .high, .medium: .medium, .low: .low]
        for (level, confidence) in levels {
            let rows = TransactionListViewModel.makeRows(
                transactions: [tx(merchant: "X", accountId: bankAccountId, confidence: confidence, date: date(1))],
                accounts: accounts
            )
            XCTAssertEqual(rows.first?.confidenceLevel, level, "row should carry the transaction's confidence level")
        }
    }

    // MARK: - Repository-backed load (the done-when path)

    func testLoadPopulatesRowsFromRepository() async throws {
        let repo = InMemoryTransactionRepository()
        try await repo.insert(tx(merchant: "Carrefour", accountId: bankAccountId, date: date(2_000)))
        try await repo.insert(tx(merchant: "Employer", accountId: bankAccountId, direction: .credit, date: date(3_000)))

        let viewModel = TransactionListViewModel(repository: repo, accounts: accounts)
        XCTAssertFalse(viewModel.hasLoaded)

        await viewModel.load()

        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertEqual(viewModel.rows.count, 2)
        XCTAssertEqual(viewModel.rows.map(\.merchant), ["Employer", "Carrefour"], "newest first")
        XCTAssertEqual(viewModel.rows.first?.bankName, "Bank Muscat")
    }

    func testLoadWithNoTransactionsLeavesRowsEmpty() async {
        let viewModel = TransactionListViewModel(accounts: accounts, fetchTransactions: { [] })
        await viewModel.load()
        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertTrue(viewModel.rows.isEmpty)
    }

    // MARK: - Row → detail lookup (tapping a row pushes its full transaction)

    func testTransactionLookupReturnsLoadedTransaction() async throws {
        let repo = InMemoryTransactionRepository()
        let stored = tx(merchant: "Lulu", accountId: bankAccountId, confidence: .low, date: date(2_000))
        try await repo.insert(stored)

        let viewModel = TransactionListViewModel(repository: repo, accounts: accounts)
        XCTAssertNil(viewModel.transaction(id: stored.id), "nothing resolves before load")

        await viewModel.load()

        let found = try XCTUnwrap(viewModel.transaction(id: stored.id), "a loaded row resolves to its full transaction")
        XCTAssertEqual(found, stored)
        XCTAssertNil(viewModel.transaction(id: UUID()), "an unknown id resolves to nil")
    }

    // MARK: - Bulk recategorization (v0.4.5) — the done-when: selecting N and applying updates all N

    func testRecategorizeUpdatesAllSelectedTransactions() async throws {
        let repo = InMemoryTransactionRepository()
        let ids = try await seed(into: repo, count: 3)

        let viewModel = TransactionListViewModel(repository: repo, accounts: accounts)
        await viewModel.load()

        await viewModel.recategorize(ids: Set(ids), to: SampleData.catFoodId)

        for id in ids {
            let stored = try await repo.fetch(id: id)
            XCTAssertEqual(stored?.categoryId, SampleData.catFoodId, "every selected transaction is recategorized")
        }
    }

    func testRecategorizeLeavesUnselectedUntouched() async throws {
        let repo = InMemoryTransactionRepository()
        let selected = tx(merchant: "Selected", accountId: bankAccountId, date: date(2))
        let other = tx(merchant: "Other", accountId: bankAccountId, date: date(1))
        try await repo.insert(selected)
        try await repo.insert(other)

        let viewModel = TransactionListViewModel(repository: repo, accounts: accounts)
        await viewModel.load()

        await viewModel.recategorize(ids: [selected.id], to: SampleData.catGroceryId)

        let storedSelected = try await repo.fetch(id: selected.id)
        let storedOther = try await repo.fetch(id: other.id)
        XCTAssertEqual(storedSelected?.categoryId, SampleData.catGroceryId)
        XCTAssertNil(storedOther?.categoryId, "an unselected transaction is left alone")
    }

    func testRecategorizeToNilClearsCategory() async throws {
        let repo = InMemoryTransactionRepository()
        var transaction = tx(merchant: "A", accountId: bankAccountId, date: date(1))
        transaction.categoryId = SampleData.catFoodId
        try await repo.insert(transaction)

        let viewModel = TransactionListViewModel(repository: repo, accounts: accounts)
        await viewModel.load()

        await viewModel.recategorize(ids: [transaction.id], to: nil)

        let stored = try await repo.fetch(id: transaction.id)
        XCTAssertNil(stored?.categoryId, "clearing applies across the selection")
    }

    func testRecategorizeIgnoresUnknownIds() async throws {
        let repo = InMemoryTransactionRepository()
        let known = tx(merchant: "A", accountId: bankAccountId, date: date(1))
        try await repo.insert(known)

        let viewModel = TransactionListViewModel(repository: repo, accounts: accounts)
        await viewModel.load()

        // A stray id (never loaded) is silently skipped; the known one still updates.
        await viewModel.recategorize(ids: [known.id, UUID()], to: SampleData.catMedicalId)

        let stored = try await repo.fetch(id: known.id)
        XCTAssertEqual(stored?.categoryId, SampleData.catMedicalId)
    }

    /// Inserts `count` uncategorized transactions; returns their ids.
    @discardableResult
    private func seed(into repo: InMemoryTransactionRepository, count: Int) async throws -> [UUID] {
        var ids: [UUID] = []
        for i in 0..<count {
            let transaction = tx(merchant: "Tx \(i)", accountId: bankAccountId, date: date(TimeInterval(i + 1)))
            try await repo.insert(transaction)
            ids.append(transaction.id)
        }
        return ids
    }
}
