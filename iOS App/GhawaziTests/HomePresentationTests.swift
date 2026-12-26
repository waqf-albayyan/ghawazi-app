import XCTest
@testable import Ghawazi

final class HomePresentationTests: XCTestCase {
    func testTodayIsOnlyRemovedWhenTheChosenHeroAlsoShowsIt() {
        let custom: [HomeTile] = [.upcoming, .today, .balance, .insights]
        XCTAssertEqual(HomePresentation.tiles(custom, hero: .spentToday), [.upcoming, .balance, .insights])
        XCTAssertEqual(HomePresentation.tiles(custom, hero: .netThisMonth), custom)
        XCTAssertEqual(HomePresentation.tiles([.today, .insights], hero: .spentToday), [.today, .insights])
    }

    func testPairOnlyAdjacentAvailableCommitmentsInSavedOrder() {
        XCTAssertEqual(HomePresentation.groups([.today, .upcoming, .owed], owes: true, bills: true),
                       [.single(.today), .commitments(owedFirst: false)])
        XCTAssertEqual(HomePresentation.groups([.owed, .upcoming], owes: true, bills: false),
                       [.single(.owed), .single(.upcoming)])
        XCTAssertEqual(HomePresentation.groups([.owed, .insights, .upcoming], owes: true, bills: true),
                       [.single(.owed), .single(.insights), .single(.upcoming)])
    }

    func testVisiblePurchasesRespectLocksSplitsMasksAndOrderingBeforeApplyingLimit() {
        let a = Account(name: "A", type: .cash, currency: .omr)
        let b = Account(name: "B", type: .cash, currency: .omr)
        let locked = UUID()
        let child = Category(nameEn: "Example", nameAr: "مثال", direction: .expense, parentId: locked)
        func item(_ n: Int64, account: Account? = nil) -> Transaction {
            Transaction(accountId: (account ?? a).id, amount: Money(amountMinor: n, currency: .omr),
                        direction: .debit, date: Date(timeIntervalSinceReferenceDate: TimeInterval(n)),
                        note: "Omit this", isSampleData: true)
        }
        var split = item(6)
        split.splits = [TransactionSplit(categoryId: child.id, amountMinor: 6)]
        var restricted = item(7)
        restricted.categoryId = locked
        let entries = [item(1), item(8, account: b), restricted, split, item(2), item(4), item(3)]
        let items = HomePresentation.purchases(entries, accounts: [a, b], categories: [child])
        var privacy = HomePresentation.Privacy(hidden: [b.id], locked: [locked], concealed: false)
        XCTAssertEqual(privacy.visible(items).map { $0.row.amount.amountMinor }, [4, 3, 2])
        XCTAssertTrue(items.allSatisfy { $0.row.note == nil })
        privacy.concealed = true
        XCTAssertTrue(privacy.visible(items).isEmpty)
        privacy.concealed = false
        privacy.hidden = []
        XCTAssertEqual(privacy.visible(items).map { $0.row.amount.amountMinor }, [8, 4, 3])
    }

    func testInvalidVisibilityFileSuppressesPreview() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(ProtectedUUIDSetStore.snapshot(fileURL: file).canPreview)
        try Data("invalid".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertFalse(ProtectedUUIDSetStore.snapshot(fileURL: file).canPreview)
        try Data("[\"broken\"]".utf8).write(to: file)
        XCTAssertFalse(ProtectedUUIDSetStore.snapshot(fileURL: file).canPreview)
        let id = UUID()
        try JSONEncoder().encode([id]).write(to: file)
        XCTAssertEqual(ProtectedUUIDSetStore.snapshot(fileURL: file).ids, [id])
    }

    @MainActor
    func testRefreshAfterCorrectionKeepsDayRowsAndTotalInSync() async throws {
        let account = Account(name: "Test", type: .cash, currency: .omr)
        let store = InMemoryTransactionRepository()
        let now = Date(timeIntervalSince1970: 1_734_638_400)
        let id = UUID()
        func purchase(_ amount: Int64) -> Transaction {
            Transaction(id: id, accountId: account.id, amount: Money(amountMinor: amount, currency: .omr),
                        direction: .debit, date: now, merchantName: "قهوة Test", isSampleData: true)
        }
        try await store.insert(purchase(1750))
        let declined = Transaction(accountId: account.id, amount: Money(amountMinor: 15000, currency: .omr),
                                   direction: .debit, date: now, status: .declined, isSampleData: true)
        try await store.insert(declined)
        let yesterday = Transaction(accountId: account.id, amount: Money(amountMinor: 2000, currency: .omr),
                                    direction: .debit, date: now.addingTimeInterval(-86400), isSampleData: true)
        try await store.insert(yesterday)
        let viewModel = HomeViewModel(fetchAccounts: { [account] }, fetchTransactions: { try await store.fetchAll() },
                                      now: { now })
        await viewModel.load()
        XCTAssertEqual(viewModel.purchases.map(\.id), [id])
        XCTAssertEqual(viewModel.todaySpend.totals.map(\.amountMinor), [1750])
        try await store.update(purchase(2450))
        await viewModel.load()
        XCTAssertEqual(viewModel.purchases.map { $0.row.amount.amountMinor }, [2450])
        XCTAssertEqual(viewModel.todaySpend.totals.map(\.amountMinor), [2450])
        XCTAssertEqual(viewModel.todaySpend.count, 1)
    }
}
