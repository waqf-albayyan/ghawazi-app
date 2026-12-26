import XCTest
import SwiftData
@testable import Ghawazi

@MainActor
final class AccountListViewModelReHomeTests: XCTestCase {
    private let source = Account(name: "Source", type: .debit, currency: .omr, isArchived: true)
    private let target = Account(name: "Target", type: .debit, currency: .omr)
    private enum Fault: Error { case injected }

    private func fixture() async throws -> (AccountStore, TransactionStore, Transaction) {
        let schema = Schema([AccountDTO.self, TransactionDTO.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let accounts = AccountStore(modelContainer: container)
        let rows = TransactionStore(modelContainer: container)
        try await accounts.insert(source)
        try await accounts.insert(target)
        let tx = Transaction(accountId: source.id, amount: Money(amountMinor: 3_125, currency: .omr),
                             originalAmount: Money(amountMinor: 810, currency: .usd),
                             direction: .debit, date: Date(), isSampleData: true, tags: ["Sample"],
                             reference: "fixture", fieldProvenance: ["amount": .init(source: "user", score: 1)])
        try await rows.insert(tx)
        return (accounts, rows, tx)
    }

    func testDeleteWithReassignMovesOnlyTheDeletedAccountsTransactions() async throws {
        let (accounts, rows, tx) = try await fixture()
        let untouched = Transaction(accountId: target.id, amount: tx.amount, direction: .credit, date: Date())
        try await rows.insert(untouched)
        let vm = AccountListViewModel(repository: accounts, transactionRepository: rows)
        await vm.load()
        let success = await vm.delete(id: source.id, destination: .account(target))
        XCTAssertTrue(success)
        let remaining = try await accounts.fetchAll(includeArchived: true)
        XCTAssertEqual(remaining, [target])
        let intents = try await accounts.removalIntents()
        XCTAssertEqual(intents.map(\.id), [source.id])
        XCTAssertEqual(intents.first?.movedTo, target.id)
        let moved = try await rows.fetch(id: tx.id)
        XCTAssertEqual(moved, tx.withAccountId(target.id))
        XCTAssertEqual(moved?.fieldProvenance, tx.fieldProvenance)
        XCTAssertEqual(moved?.isSampleData, true)
        let other = try await rows.fetch(id: untouched.id)
        XCTAssertEqual(other, untouched)
        let staleWriter = TransactionStore(modelContainer: rows.modelContainer)
        do {
            try await staleWriter.insert(Transaction(accountId: source.id, amount: tx.amount, direction: .debit, date: Date()))
            XCTFail("Late ingest recreated a dangling reference")
        } catch TransactionStoreError.removedAccount { }
    }

    func testExplicitUnassignedUsesRealInbox() async throws {
        let (accounts, rows, tx) = try await fixture()
        let ids = try await accounts.removeAccount(source, destination: .unassigned, expectedRows: [tx])
        XCTAssertEqual(ids, [tx.id])
        let inbox = try await accounts.fetch(id: IngestionComposition.unassignedAccountId)
        let moved = try await rows.fetch(id: tx.id)
        XCTAssertNotNil(inbox)
        XCTAssertEqual(moved?.accountId, inbox?.id)
    }

    func testDeleteWithReassignSkipsBatchWhenNothingMatches() async throws {
        let (accounts, rows, tx) = try await fixture()
        try await rows.delete(id: tx.id)
        let ids = try await accounts.removeAccount(source, destination: .account(target), expectedRows: [])
        XCTAssertTrue(ids.isEmpty)
        let remaining = try await accounts.fetchAll(includeArchived: true)
        XCTAssertEqual(remaining, [target])
    }

    func testInjectedFailuresLeaveBothTablesUnchanged() async throws {
        let (accounts, rows, tx) = try await fixture()
        for failure in AccountRemovalStep.allCases {
            do {
                _ = try await accounts.removeAccount(source, destination: .account(target), expectedRows: [tx]) {
                    if $0 == failure { throw Fault.injected }
                }
                XCTFail("Unexpected success at \(failure)")
            } catch Fault.injected { }
            let after = try await AccountStore(modelContainer: rows.modelContainer).fetch(id: source.id)
            let ledger = try await TransactionStore(modelContainer: rows.modelContainer).fetchAll()
            XCTAssertEqual(after, source)
            XCTAssertEqual(ledger, [tx])
            let intents = try await accounts.removalIntents()
            XCTAssertTrue(intents.isEmpty)
        }
    }

    func testStaleSnapshotCurrencyMismatchAndConcurrentInsertAbort() async throws {
        let (accounts, rows, tx) = try await fixture()
        let foreign = Account(name: "USD", type: .debit, currency: .usd)
        try await accounts.insert(foreign)
        var changed = target
        changed.name = "Other"
        for destination in [foreign, changed, source] {
            do {
                _ = try await accounts.removeAccount(source, destination: .account(destination), expectedRows: [tx])
                XCTFail("Invalid destination accepted")
            } catch is AccountStoreError { }
        }
        let vm = AccountListViewModel(repository: accounts, transactionRepository: rows)
        await vm.load()
        let concurrent = Transaction(accountId: source.id, amount: tx.amount, direction: .credit, date: Date())
        try await TransactionStore(modelContainer: rows.modelContainer).insert(concurrent)
        let success = await vm.delete(id: source.id, destination: .account(target))
        XCTAssertFalse(success)
        let original = try await accounts.fetch(id: source.id)
        let ledger = try await rows.fetchAll()
        XCTAssertEqual(original, source)
        XCTAssertEqual(Set(ledger), [tx, concurrent])
    }

    func testPreservesBothTransferLegsAndRejectsCollapseOrAnchoredMove() async throws {
        let (accounts, rows, tx) = try await fixture()
        let other = Account(name: "Other", type: .debit, currency: .omr)
        try await accounts.insert(other)
        let credit = Transaction(accountId: other.id, amount: tx.amount, direction: .credit, date: tx.date,
                                 linkedTransferId: tx.id)
        var debit = tx
        debit.linkedTransferId = credit.id
        try await rows.update(debit)
        try await rows.insert(credit)
        var anchored = target
        anchored.openingBalance = Money(amountMinor: 1_000, currency: .omr)
        anchored.openingBalanceAsOf = tx.date.addingTimeInterval(30)
        try await accounts.update(anchored)
        for destination in [other, anchored] {
            do {
                try await accounts.removeAccount(source, destination: .account(destination), expectedRows: [debit])
                XCTFail("Unsafe move")
            } catch is AccountStoreError { }
        }
        try await accounts.update(target)
        try await accounts.removeAccount(source, destination: .account(target), expectedRows: [debit])
        let persisted = try await rows.fetchAll()
        XCTAssertEqual(Set(persisted), [debit.withAccountId(target.id), credit])
        let balance = BalanceService().balance(for: .combinedAll, accounts: [target, other], transactions: persisted)
        XCTAssertEqual(balance.amount(in: .omr).amountMinor, 0)
    }

    func testFailedReadNeverRecordsHistoryAndRetryRecovers() async {
        let account = target
        let tx = Transaction(accountId: target.id, amount: Money(amountMinor: 1_000, currency: .omr),
                             direction: .credit, date: Date())
        var failed = 0
        var records = 0
        let vm = AccountListViewModel(
            fetchAccounts: { if failed == 0 { throw Fault.injected }; return [account] },
            fetchTransactions: { if failed == 1 { throw Fault.injected }; return [tx] },
            fetchSnapshots: { if failed == 2 { throw Fault.injected }; return [] },
            netWorthAccess: .init(points: { [] }, record: { _, _ in records += 1 })
        )
        for step in 0...2 {
            failed = step
            await vm.load()
            XCTAssertTrue(vm.loadFailed)
            XCTAssertNil(vm.balancesById[account.id])
            XCTAssertEqual(records, 0)
        }
        failed = 3
        await vm.load()
        XCTAssertFalse(vm.loadFailed)
        XCTAssertEqual(vm.balancesById[account.id], tx.amount)
        XCTAssertEqual(records, 1)
    }
}
