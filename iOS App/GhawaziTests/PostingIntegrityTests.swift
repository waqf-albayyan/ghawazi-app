import SwiftData
import XCTest
@testable import Ghawazi

final class PostingIntegrityTests: XCTestCase {
    func testReviewCorrectionMovesOnlyAnUnchangedSinglePosting() async throws {
        let schema = Schema([AccountDTO.self, TransactionDTO.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let store = TransactionStore(modelContainer: container)
        let accounts = AccountStore(modelContainer: container)
        let inbox = Account(id: IngestionComposition.unassignedAccountId, name: "Inbox", type: .debit, currency: .omr)
        var cash = Account(name: "Wallet", type: .cash, currency: .omr)
        let usd = Account(name: "Foreign", type: .debit, currency: .usd)
        for value in [inbox, cash, usd] { try await accounts.insert(value) }
        let pending = Transaction(accountId: inbox.id, amount: Money(amountMinor: 5_500, currency: .omr),
                                  direction: .debit, date: Date(), confidence: .low)
        try await store.insert(pending)
        let moved = pending.withAccountId(cash.id)
        func refuse(_ updated: Transaction, replacing initial: Transaction, account: Account) async throws {
            do {
                try await store.updatePosting(updated, replacing: initial, expectedAccount: account)
                XCTFail("Accepted an invalid account correction")
            } catch TransactionStoreError.stalePosting { }
        }
        try await refuse(pending.withAccountId(usd.id), replacing: pending, account: usd)
        var stale = pending
        stale.note = "Outdated"
        try await refuse(moved, replacing: stale, account: cash)
        try await store.updatePosting(moved, replacing: pending, expectedAccount: cash)
        try await refuse(pending, replacing: moved, account: inbox)
        let pair = Transaction(accountId: inbox.id, amount: pending.amount, direction: .debit,
                               date: Date(), linkedTransferId: UUID())
        try await store.insert(pair)
        try await refuse(pair.withAccountId(cash.id), replacing: pair, account: cash)
        let old = cash
        cash.isArchived = true
        try await accounts.update(cash)
        let next = Transaction(accountId: inbox.id, amount: pending.amount, direction: .credit, date: Date())
        try await store.insert(next)
        try await refuse(next.withAccountId(cash.id), replacing: next, account: old)
        let saved = try await store.fetchAll()
        XCTAssertEqual(saved.count, 3)
        XCTAssertTrue(saved.contains(moved))
        XCTAssertTrue(saved.contains(next))
        XCTAssertTrue(saved.contains(pair))
    }

    func testForeignPurchaseRequiresActualSettlementAndPreservesBothAmounts() throws {
        let account = Account(name: "Wallet", type: .debit, currency: .omr)
        var draft = ManualEntryDraft(accountId: account.id, currency: .usd, amountText: "٨٫١٠", direction: .debit,
                                     date: Date(), merchantName: "", note: "", categoryId: nil)
        let locale = Locale(identifier: "ar_OM")
        for invalid in ["", "0", "-1", "3.1251", "3,1251"] {
            draft.bookedAmountText = invalid
            XCTAssertThrowsError(try draft.makeTransaction(accountCurrency: account.currency, locale: locale).get())
        }
        draft.bookedAmountText = "٣٫١٢٥"
        let row = try draft.makeTransaction(accountCurrency: .omr, locale: locale).get()
        let original = Money(amountMinor: 810, currency: .usd)
        XCTAssertEqual(row.amount, Money(amountMinor: 3_125, currency: .omr))
        XCTAssertEqual(row.originalAmount, original)
        XCTAssertEqual(row.signedAmountMinor, -3_125)
        XCTAssertEqual(try TransactionEditDraft(transaction: row).makeTransaction().get(), row)
        XCTAssertEqual(BulkRuleApplicator.withDirection(row, .credit).originalAmount, original)
        let dto = TransactionDTO(transaction: row)
        XCTAssertEqual(dto.domainModel, row)
        XCTAssertEqual(dto.analyticRow.signedAmountMinor, -3_125)
        let legacy = Transaction(id: row.id, accountId: row.accountId, amount: row.amount,
                                 direction: .debit, date: row.date)
        dto.update(from: legacy)
        XCTAssertEqual(dto.domainModel.originalAmount, original)
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(Transaction.self, from: JSONEncoder().encode(legacy)).originalAmount)
        XCTAssertEqual(try decoder.decode(Transaction.self, from: JSONEncoder().encode(row)), row)
        let balance = BalanceService().balance(for: .account(account.id), accounts: [account], transactions: [row])
        XCTAssertEqual(balance.amount(in: .omr).amountMinor, -3_125)
    }

    func testSettlementRechecksAccountAndCanUndoOnlyTheReviewedRow() async throws {
        let schema = Schema([AccountDTO.self, TransactionDTO.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let store = TransactionStore(modelContainer: container)
        let accounts = AccountStore(modelContainer: container)
        let account = Account(name: "Source", type: .cash, currency: .omr)
        try await accounts.insert(account)
        let legacy = Transaction(accountId: account.id, amount: Money(amountMinor: 810, currency: .usd),
                                 direction: .debit, date: Date())
        try await store.insert(legacy)
        let booked = try XCTUnwrap(legacy.booking(Money(amountMinor: 3_125, currency: .omr), on: account))
        try await store.updatePosting(booked, replacing: legacy, expectedAccount: account)
        let projected = try await store.fetchAnalyticRows(query: TransactionQuery())
        XCTAssertEqual(BalanceService().balance(for: .combinedAll, accounts: [account], rows: projected)
            .amount(in: .omr).amountMinor, -3_125)
        try await store.undoSettlement(booked, restoring: legacy)
        let restored = try await store.fetchAll()
        XCTAssertEqual(restored, [legacy])
        try await store.updatePosting(booked, replacing: legacy, expectedAccount: account)
        var edited = booked
        edited.note = "Later edit"
        try await store.update(edited)
        do {
            try await store.undoSettlement(booked, restoring: legacy)
            XCTFail("Undo overwrote a later edit")
        } catch TransactionStoreError.stalePosting { }
        var archived = account
        archived.isArchived = true
        try await accounts.update(archived)
        do {
            try await store.insertManual(Transaction(accountId: account.id, amount: booked.amount, direction: .credit,
                                                     date: Date()), expectedAccount: account)
            XCTFail("Posted to a stale account")
        } catch TransactionStoreError.stalePosting { }
        let final = try await store.fetchAll()
        XCTAssertEqual(final, [edited])
    }

    func testReadFailureDoesNotProduceOpeningBalanceOrCheckpoint() async throws {
        let account = Account(name: "Source", type: .cash, currency: .omr,
                              openingBalance: Money(amountMinor: 12_345, currency: .omr))
        let service = BalanceService()
        do {
            _ = try await service.balance(for: .combinedAll, accounts: [account], using: FailedLedger())
            XCTFail("Failed ledger returned an opening balance")
        } catch FailedLedger.Failure.injected { }
        let result = await service.checkpointedAccountBalances(accounts: [account], repository: FailedLedger())
        XCTAssertTrue(result.loadFailed)
        XCTAssertTrue(result.accountBalances.isEmpty)
    }

    private struct FailedLedger: TransactionRepository {
        enum Failure: Error { case injected }
        func insert(_ transaction: Transaction) async throws { throw Failure.injected }
        func update(_ transaction: Transaction) async throws { throw Failure.injected }
        func delete(id: UUID) async throws { throw Failure.injected }
        func deleteRawMessage(id: UUID) async throws { throw Failure.injected }
        func fetch(id: UUID) async throws -> Transaction? { throw Failure.injected }
        func fetch(query: TransactionQuery) async throws -> [Transaction] { throw Failure.injected }
        func fetchAll() async throws -> [Transaction] { throw Failure.injected }
    }

    func testExactTimestampTiesAreExhaustiveInEveryCursorBranch() async throws {
        let schema = Schema([AccountDTO.self, TransactionDTO.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let store = TransactionStore(modelContainer: container)
        let account = Account(name: "Source", type: .cash, currency: .omr)
        try await AccountStore(modelContainer: container).insert(account)
        let category = UUID()
        let date = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let rows = (0..<101).map { _ in
            Transaction(accountId: account.id, amount: Money(amountMinor: 1, currency: .omr),
                        direction: .debit, date: date, categoryId: category, createdAt: date)
        }
        try await store.insert(rows)
        let reference = rows.map(\.id).sorted { $0.uuidString > $1.uuidString }
        for filter in [TransactionQuery(), TransactionQuery(accountId: account.id),
                       TransactionQuery(categoryId: category), TransactionQuery(accountId: account.id, categoryId: category)] {
            var query = filter
            query.limit = 50
            var actual: [UUID] = []
            for _ in 0..<4 {
                let page = try await store.fetch(query: query)
                let projected = try await store.fetchAnalyticRows(query: query)
                let count = try await store.count(query: query)
                XCTAssertEqual(projected.map(\.id), page.map(\.id))
                XCTAssertEqual(count, page.count)
                guard let last = page.last else { break }
                actual += page.map(\.id)
                query.cursor = TransactionCursor(date: last.date, createdAt: last.createdAt, id: last.id)
            }
            XCTAssertEqual(actual, reference)
        }
    }
}
