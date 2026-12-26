// Tests for the transaction-list feature wave (NF-001/002/003/004/006/016, PE-061/062/063).
// The SwiftUI body can't be tested headlessly, so these cover the pure, extracted logic:
//  - NF-001/002: `TransactionListView.filtered` (text search + filter chips).
//  - NF-016:     `TransactionGrouping.sections` (day grouping + Today/Yesterday headers).
//  - NF-004:     `RecentlyDeletedStore` (bin add/prune/restore round-trip) + VM `delete`.
//  - NF-006:     VM `recategorize` snapshot + `restore` revert.
//  - PE-061/062: `TransactionListViewModel.page` keyset cut + `loadNextPage` paging.
//  - PE-063:     `resolveTransaction(id:)` fetch-on-miss.
import XCTest
@testable import Ghawazi

@MainActor
final class TransactionListFeaturesTests: XCTestCase {

    private let bankAccountId = UUID(uuidString: "C0000001-0000-0000-0000-000000000001")!
    private let cashAccountId = UUID(uuidString: "C0000001-0000-0000-0000-000000000002")!
    private let unnamedBankAccountId = UUID(uuidString: "C0000001-0000-0000-0000-000000000003")!

    private var accounts: [Account] {
        [
            Account(id: bankAccountId, name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr),
            Account(id: cashAccountId, name: "Cash Wallet", bankName: nil, type: .cash, currency: .omr),
            Account(id: unnamedBankAccountId, name: "Unnamed Card", bankName: nil, type: .debit, currency: .omr)
        ]
    }

    private func tx(
        merchant: String? = "X",
        accountId: UUID? = nil,
        amountMinor: Int64 = 12_500,
        direction: TransactionDirection = .debit,
        confidence: Confidence = .high,
        categoryId: UUID? = nil,
        note: String? = nil,
        date: Date
    ) -> Transaction {
        Transaction(
            accountId: accountId ?? bankAccountId,
            amount: Money(amountMinor: amountMinor, currency: .omr),
            direction: direction,
            date: date,
            merchantName: merchant,
            categoryId: categoryId,
            confidence: confidence,
            note: note
        )
    }

    private func date(_ epoch: TimeInterval) -> Date { Date(timeIntervalSince1970: epoch) }

    private func rows(_ transactions: [Transaction]) -> [TransactionRow] {
        TransactionListViewModel.makeRows(transactions: transactions, accounts: accounts)
    }

    // MARK: - NF-001 search

    func testTextSearchMatchesMerchantFoldedAndDiacriticInsensitive() {
        let r = rows([tx(merchant: "Café Lulu", date: date(2)), tx(merchant: "Carrefour", date: date(1))])
        let out = TransactionListView.filtered(r, searchText: "cafe", chips: [])
        XCTAssertEqual(out.map(\.merchant), ["Café Lulu"], "fold makes 'cafe' match 'Café'")
    }

    func testTextSearchMatchesNoteAndAmount() {
        let r = rows([
            tx(merchant: "A", amountMinor: 99_900, note: "reimbursable", date: date(2)),
            tx(merchant: "B", amountMinor: 1_000, date: date(1))
        ])
        XCTAssertEqual(TransactionListView.filtered(r, searchText: "reimburs", chips: []).map(\.merchant), ["A"])
        XCTAssertEqual(TransactionListView.filtered(r, searchText: "99.9", chips: []).map(\.merchant), ["A"],
                       "amount string is part of the haystack")
    }

    /// PART A — the bank subtitle text is part of the search haystack (UI1-30), and that now includes
    /// the honest "Unknown" label for an account whose bank was never identified — not just real bank
    /// names — so a user can find "everything with an unidentified bank" the same way they'd search for
    /// any real one.
    func testTextSearchMatchesBankNameIncludingUnknown() {
        let r = rows([
            tx(merchant: "A", accountId: bankAccountId, date: date(2)),
            tx(merchant: "B", accountId: unnamedBankAccountId, date: date(1))
        ])
        XCTAssertEqual(TransactionListView.filtered(r, searchText: "Bank Muscat", chips: []).map(\.merchant), ["A"])
        XCTAssertEqual(TransactionListView.filtered(r, searchText: Institution.unknown.localizedName(), chips: []).map(\.merchant), ["B"],
                       "an unidentified bank is searchable by its Unknown label")
    }

    func testEmptySearchAndNoChipsReturnsAll() {
        let r = rows([tx(date: date(2)), tx(date: date(1))])
        XCTAssertEqual(TransactionListView.filtered(r, searchText: "   ", chips: []).count, 2)
    }

    // MARK: - NF-002 filter chips

    func testIncomeChipKeepsOnlyCredits() {
        let r = rows([
            tx(direction: .credit, date: date(2)),
            tx(direction: .debit, date: date(1))
        ])
        let out = TransactionListView.filtered(r, searchText: "", chips: [.income])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.direction, .credit)
    }

    /// B1/F4 — a transfer-category move (e.g. the ATM cash leg, a `.credit` in a transfer category) is
    /// neither income nor expense: it must be excluded from BOTH the Income and Expense chips, even though
    /// its raw direction is credit/debit.
    func testChipsExcludeTransferCategoryMoves() {
        let transferCat = UUID()
        let r = TransactionListViewModel.makeRows(
            transactions: [
                tx(direction: .credit, categoryId: transferCat, date: date(3)),   // ATM cash leg (transfer)
                tx(direction: .credit, categoryId: nil, date: date(2)),            // real income
                tx(direction: .debit, categoryId: transferCat, date: date(1))      // ATM bank leg (transfer)
            ],
            accounts: accounts,
            transferCategoryIds: [transferCat]
        )
        let income = TransactionListView.filtered(r, searchText: "", chips: [.income])
        XCTAssertEqual(income.count, 1, "a transfer-category credit must not count as income")
        XCTAssertFalse(income.contains { $0.isTransfer })
        let expense = TransactionListView.filtered(r, searchText: "", chips: [.expense])
        XCTAssertTrue(expense.isEmpty, "the only debit is a transfer-category move, excluded from Expense too")
    }

    /// R3 — a non-matching search returns no rows (the reachable empty-result state the empty view renders).
    func testFilteredReturnsEmptyForNonMatchingSearch() {
        let r = rows([tx(merchant: "Carrefour", date: date(1))])
        XCTAssertTrue(TransactionListView.filtered(r, searchText: "zzqwxyz", chips: []).isEmpty)
    }

    func testLowConfidenceChipDropsHighConfidence() {
        let r = rows([
            tx(confidence: .low, date: date(3)),
            tx(confidence: .medium, date: date(2)),
            tx(confidence: .high, date: date(1))
        ])
        let out = TransactionListView.filtered(r, searchText: "", chips: [.lowConfidence])
        XCTAssertEqual(out.count, 2, "needs-review keeps low + medium, drops high")
    }

    func testUncategorizedChipKeepsOnlyUncategorized() {
        let r = rows([
            tx(categoryId: SampleData.catFoodId, date: date(2)),
            tx(categoryId: nil, date: date(1))
        ])
        let out = TransactionListView.filtered(r, searchText: "", chips: [.uncategorized])
        XCTAssertEqual(out.count, 1)
        XCTAssertNil(out.first?.categoryId)
    }

    func testAccountChipScopesToThatAccount() {
        let r = rows([
            tx(accountId: bankAccountId, date: date(2)),
            tx(accountId: cashAccountId, date: date(1))
        ])
        let out = TransactionListView.filtered(r, searchText: "", chips: [.account(cashAccountId)])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.accountId, cashAccountId)
    }

    func testChipsAndSearchCombine() {
        let r = rows([
            tx(merchant: "Salary", direction: .credit, categoryId: nil, date: date(3)),
            tx(merchant: "Bonus", direction: .credit, categoryId: SampleData.catFoodId, date: date(2)),
            tx(merchant: "Salary refund", direction: .debit, date: date(1))
        ])
        let out = TransactionListView.filtered(r, searchText: "salary", chips: [.income, .uncategorized])
        XCTAssertEqual(out.map(\.merchant), ["Salary"], "AND across families: credit + uncategorized + text")
    }

    // MARK: - NF-016 grouping

    func testSectionsGroupByDayPreservingOrder() {
        let ref = date(1_000_000)
        let sameDayA = tx(merchant: "A", date: ref)
        let sameDayB = tx(merchant: "B", date: ref.addingTimeInterval(-60))
        let prevDay  = tx(merchant: "C", date: ref.addingTimeInterval(-86_400 * 2))
        let sections = TransactionGrouping.sections(from: rows([sameDayA, sameDayB, prevDay]), referenceDate: ref)
        XCTAssertEqual(sections.count, 2, "two distinct days")
        XCTAssertEqual(sections.first?.rows.map(\.merchant), ["A", "B"], "same-day rows stay in order")
    }

    func testTodayHeaderUsesTodayLabel() {
        let now = Date()
        let sections = TransactionGrouping.sections(from: rows([tx(date: now)]), referenceDate: now)
        XCTAssertEqual(sections.first?.title, String(localized: "Today"))
    }

    func testSectionsUseMuscatDayBoundaryAndKeepStringIDsAndInputOrder() throws {
        let formatter = ISO8601DateFormatter()
        let beforeMidnight = try XCTUnwrap(formatter.date(from: "2026-10-09T19:30:00Z"))
        let afterMidnight = try XCTUnwrap(formatter.date(from: "2026-10-09T20:30:00Z"))
        let newest = tx(merchant: "After", date: afterMidnight)
        let oldest = tx(merchant: "Before", date: beforeMidnight)

        let sections = TransactionGrouping.sections(
            from: rows([newest, oldest]), referenceDate: afterMidnight,
            locale: Locale(identifier: "en_US_POSIX")
        )
        XCTAssertEqual(sections.count, 2)
        XCTAssertEqual(sections.map { $0.rows.map(\.merchant) }, [["After"], ["Before"]])
        XCTAssertEqual(sections.map(\.title), [String(localized: "Today"), String(localized: "Yesterday")])
        XCTAssertEqual(sections.map(\.id), ["2026-10-09", "2026-10-08"],
                       "legacy string IDs encode Muscat midnight as UTC calendar dates")
    }

    func testHijriHeaderUsesReportZoneWhileBucketIDRemainsGregorian() throws {
        let formatter = ISO8601DateFormatter()
        let instant = try XCTUnwrap(formatter.date(from: "2026-10-09T20:30:00Z"))
        let later = try XCTUnwrap(formatter.date(from: "2026-10-15T12:00:00Z"))
        let locale = Locale(identifier: "ar_OM")
        let section = try XCTUnwrap(TransactionGrouping.sections(
            from: rows([tx(date: instant)]), calendar: .islamicUmmAlQura,
            referenceDate: later, locale: locale
        ).first)
        let reportZone = try XCTUnwrap(TimeZone(identifier: "Asia/Muscat"))
        var reportCalendar = Calendar(identifier: .gregorian)
        reportCalendar.timeZone = reportZone
        let day = reportCalendar.startOfDay(for: instant)
        let style = DisplayDate.style(
            Date.FormatStyle(date: .abbreviated, time: .omitted),
            preference: .islamicUmmAlQura, locale: locale, timeZone: reportZone
        )
        XCTAssertEqual(section.title, day.formatted(style))
        XCTAssertEqual(section.id, "2026-10-09")
    }

    // MARK: - PE-061 keyset paging cut

    func testPageReturnsFirstWindowForNilCursor() {
        let all = (0..<10).reversed().map { tx(merchant: "T\($0)", date: date(TimeInterval($0 + 1))) }
        // newest-first input (date desc)
        let sorted = all.sorted { $0.date > $1.date }
        let page = TransactionListViewModel.page(from: sorted, after: nil, limit: 4)
        XCTAssertEqual(page.count, 4)
        XCTAssertEqual(page.first?.date, sorted.first?.date, "first page starts at the newest")
    }

    func testPageReturnsRowsStrictlyAfterCursor() {
        let sorted = (0..<6).map { tx(merchant: "T\($0)", date: date(TimeInterval(6 - $0))) } // already date desc
        let cursor = TransactionCursor(date: sorted[1].date, createdAt: sorted[1].createdAt, id: sorted[1].id)
        let page = TransactionListViewModel.page(from: sorted, after: cursor, limit: 10)
        XCTAssertFalse(page.contains { $0.id == sorted[0].id }, "newer than cursor excluded")
        XCTAssertFalse(page.contains { $0.id == sorted[1].id }, "the cursor row itself excluded")
        XCTAssertEqual(page.first?.id, sorted[2].id, "continues strictly after the cursor")
    }

    /// J1-02 regression — a run of transactions sharing the same `date` (CSV/SMS imports that only carry a
    /// date, no time) must still page deterministically by tie-breaking on `createdAt` (then `id`), never
    /// duplicating or silently dropping a row across the cursor cut.
    func testPageTieBreaksSameDateRunsByCreatedAt() {
        let sameDate = date(5_000)
        // Same `date`, distinct `createdAt` — descending createdAt is the store's actual sort order.
        let rows = (0..<5).map { i in
            Transaction(
                accountId: bankAccountId,
                amount: Money(amountMinor: 1_000, currency: .omr),
                direction: .debit,
                date: sameDate,
                merchantName: "Same\(i)",
                createdAt: date(1_000 - Double(i))   // row 0 newest createdAt … row 4 oldest
            )
        }
        let cursor = TransactionCursor(date: rows[1].date, createdAt: rows[1].createdAt, id: rows[1].id)
        let page = TransactionListViewModel.page(from: rows, after: cursor, limit: 10)
        XCTAssertEqual(page.map(\.merchantName), ["Same2", "Same3", "Same4"], "continues strictly after the cursor's createdAt, not duplicating or skipping same-date rows")
    }

    // MARK: - PE-061/062 paging through the view model

    func testLoadNextPageAppendsSubsequentPages() async throws {
        let repo = InMemoryTransactionRepository()
        // pageSize rows + a few extra so there is a second page.
        let total = TransactionListViewModel.pageSize + 5
        for i in 0..<total {
            try await repo.insert(tx(merchant: "T\(i)", date: date(TimeInterval(i + 1))))
        }
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load()
        XCTAssertEqual(vm.rows.count, TransactionListViewModel.pageSize, "first page only")
        XCTAssertTrue(vm.hasMore)

        await vm.loadNextPage()
        XCTAssertEqual(vm.rows.count, total, "second page appended; no duplicates")
        XCTAssertFalse(vm.hasMore, "fewer than a full page means we've reached the end")
        XCTAssertEqual(Set(vm.rows.map(\.id)).count, total, "no duplicate ids across pages")
    }

    // MARK: - PE-063 resolve on miss

    func testResolveTransactionFetchesWhenNotRetained() async throws {
        let repo = InMemoryTransactionRepository()
        let stored = tx(merchant: "Faulted", date: date(2))
        try await repo.insert(stored)
        // A VM whose window never loaded this id (no load() call) must still resolve it via fetch.
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        XCTAssertNil(vm.transaction(id: stored.id), "not in the retained window")
        let resolved = await vm.resolveTransaction(id: stored.id)
        XCTAssertEqual(resolved?.id, stored.id, "resolved via fetch(id:)")
    }

    // MARK: - NF-004 delete + restore

    func testDeleteRemovesRowAndReturnsEntity() async throws {
        let repo = InMemoryTransactionRepository()
        let stored = tx(merchant: "ToDelete", date: date(2))
        try await repo.insert(stored)
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load()

        let removed = try await vm.delete(id: stored.id)
        XCTAssertEqual(removed?.id, stored.id)
        XCTAssertTrue(vm.rows.isEmpty, "row gone from the list")
        let inStore = try await repo.fetch(id: stored.id)
        XCTAssertNil(inStore, "soft-delete committed the tombstone to the store")
    }

    func testRestoreReinsertsDeletedTransaction() async throws {
        let repo = InMemoryTransactionRepository()
        let stored = tx(merchant: "Recover", date: date(2))
        try await repo.insert(stored)
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load()

        let deleted = try await vm.delete(id: stored.id)
        let removed = try XCTUnwrap(deleted)
        let failedCount = await vm.restore(snapshot: [removed], deleted: true)
        XCTAssertEqual(failedCount, 0)

        XCTAssertEqual(vm.rows.map(\.id), [stored.id], "row back in the list")
        let inStore = try await repo.fetch(id: stored.id)
        XCTAssertEqual(inStore?.id, stored.id, "re-inserted into the store")
    }

    /// J1-10 regression — batch soft-delete writes in one store save, resolves ids not currently in the
    /// retained window via a fetch, and removes every deleted row from `rows` in one pass.
    func testBatchDeleteRemovesAllSelectedRows() async throws {
        let repo = InMemoryTransactionRepository()
        let a = tx(merchant: "A", date: date(3))
        let b = tx(merchant: "B", date: date(2))
        let c = tx(merchant: "C", date: date(1))
        try await repo.insert(a); try await repo.insert(b); try await repo.insert(c)
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load()

        let outcome = await vm.delete(ids: [a.id, b.id])
        XCTAssertEqual(Set(outcome.succeeded.map(\.id)), [a.id, b.id])
        XCTAssertEqual(outcome.failedCount, 0)
        XCTAssertEqual(vm.rows.map(\.id), [c.id], "only the untouched row remains")
        let remaining = try await repo.fetchAll()
        XCTAssertEqual(remaining.map(\.id), [c.id], "both selected rows removed from the store")
    }

    // MARK: - NF-006 undo of bulk recategorize

    func testRecategorizeReturnsPreEditSnapshotAndRestoreReverts() async throws {
        let repo = InMemoryTransactionRepository()
        var a = tx(merchant: "A", date: date(2)); a.categoryId = nil
        var b = tx(merchant: "B", date: date(1)); b.categoryId = SampleData.catGroceryId
        try await repo.insert(a)
        try await repo.insert(b)
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load()

        let outcome = await vm.recategorize(ids: [a.id, b.id], to: SampleData.catFoodId)
        XCTAssertEqual(Set(outcome.succeeded.map(\.id)), [a.id, b.id], "snapshot covers every changed row")
        XCTAssertEqual(outcome.failedCount, 0)
        let aCat = try await repo.fetch(id: a.id)?.categoryId
        XCTAssertEqual(aCat, SampleData.catFoodId)

        let failedCount = await vm.restore(snapshot: outcome.succeeded, deleted: false)
        XCTAssertEqual(failedCount, 0)
        let aCatAfter = try await repo.fetch(id: a.id)?.categoryId
        XCTAssertNil(aCatAfter, "A reverted to uncategorized")
        let bCatAfter = try await repo.fetch(id: b.id)?.categoryId
        XCTAssertEqual(bCatAfter, SampleData.catGroceryId, "B reverted to its old category")
    }

    func testRecategorizeNoChangeReturnsEmptySnapshot() async throws {
        let repo = InMemoryTransactionRepository()
        var a = tx(merchant: "A", date: date(1)); a.categoryId = SampleData.catFoodId
        try await repo.insert(a)
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load()
        let outcome = await vm.recategorize(ids: [a.id], to: SampleData.catFoodId)
        XCTAssertTrue(outcome.succeeded.isEmpty, "no-op recategorize → nothing to undo")
        XCTAssertEqual(outcome.failedCount, 0)
    }

    // MARK: - FIX-4: bulk recategorize feeds the self-feeding learning loop, once per DISTINCT merchant

    func testRecategorizeRecordsOncePerDistinctMerchant() async throws {
        let repo = InMemoryTransactionRepository()
        let a = tx(merchant: "Souq", date: date(2))
        let b = tx(merchant: "Nesto", date: date(1))
        try await repo.insert(a)
        try await repo.insert(b)

        var recorded: [(merchant: String, categoryId: UUID)] = []
        let vm = TransactionListViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { recorded.append(($0, $1)) }
        )
        await vm.load()
        _ = await vm.recategorize(ids: [a.id, b.id], to: SampleData.catFoodId)

        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(Set(recorded.map(\.merchant)), ["Souq", "Nesto"])
    }

    /// Same guard as the review queue's `correctAll`: N rows from the same merchant, recategorized
    /// together, is ONE learning event, not N — case/diacritic variants included, since `RuleLearner`
    /// folds them to the same internal tally key regardless of how the caller counts.
    func testRecategorizeCollapsesSameMerchantToOneEvent() async throws {
        let repo = InMemoryTransactionRepository()
        let a = tx(merchant: "Souq", date: date(3))
        let b = tx(merchant: "SOUQ", date: date(2))
        let c = tx(merchant: "Souq", date: date(1))
        try await repo.insert(a)
        try await repo.insert(b)
        try await repo.insert(c)

        var recordCount = 0
        let vm = TransactionListViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { _, _ in recordCount += 1 }
        )
        await vm.load()
        _ = await vm.recategorize(ids: [a.id, b.id, c.id], to: SampleData.catFoodId)

        XCTAssertEqual(recordCount, 1)
    }

    func testRecategorizeToNilDoesNotRecordLearning() async throws {
        let repo = InMemoryTransactionRepository()
        var a = tx(merchant: "Souq", date: date(1)); a.categoryId = SampleData.catFoodId
        try await repo.insert(a)

        var recordCount = 0
        let vm = TransactionListViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { _, _ in recordCount += 1 }
        )
        await vm.load()
        _ = await vm.recategorize(ids: [a.id], to: nil)

        XCTAssertEqual(recordCount, 0, "uncategorizing teaches nothing — there is no category to learn")
    }

    // MARK: - NF-004 Recently-Deleted bin

    func testBinAddPrunePersistRoundTrip() {
        let defaults = UserDefaults(suiteName: "test.bin.\(UUID().uuidString)")!
        let store = RecentlyDeletedStore(defaults: defaults)
        let recent = tx(merchant: "Recent", date: date(2))
        store.add(recent)
        XCTAssertEqual(store.entries.map(\.id), [recent.id])

        // A fresh store reads the same persisted bin.
        let reloaded = RecentlyDeletedStore(defaults: defaults)
        XCTAssertEqual(reloaded.entries.map(\.id), [recent.id], "bin persists on device")

        store.remove(id: recent.id)
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testBinPrunesEntriesPastRetention() {
        let now = Date()
        let old = DeletedTransaction(transaction: tx(date: date(1)), deletedAt: now.addingTimeInterval(-40 * 86_400))
        let fresh = DeletedTransaction(transaction: tx(date: date(2)), deletedAt: now.addingTimeInterval(-1 * 86_400))
        let kept = RecentlyDeletedStore.pruned([old, fresh], retention: 30 * 86_400, now: now)
        XCTAssertEqual(kept.map(\.id), [fresh.id], "entries older than the window are pruned")
    }

    // MARK: - T5 advanced filter

    func testFilterByDirectionIncludingTransfer() {
        let r = rows([
            tx(merchant: "Spend", direction: .debit, date: date(1)),
            tx(merchant: "Pay", direction: .credit, date: date(2)),
            tx(merchant: "Move", direction: .transfer, date: date(3)),
        ])
        var f = TransactionListFilter()
        f.direction = .transfer
        XCTAssertEqual(r.filter(f.matches).map(\.merchant), ["Move"])
    }

    func testFilterByAmountRangeWithinCurrency() {
        let r = rows([
            tx(merchant: "Lo", amountMinor: 5_000, date: date(1)),
            tx(merchant: "Mid", amountMinor: 20_000, date: date(2)),
            tx(merchant: "Hi", amountMinor: 90_000, date: date(3)),
        ])
        var f = TransactionListFilter()
        f.amountCurrency = .omr
        f.minAmountMinor = 10_000
        f.maxAmountMinor = 50_000
        XCTAssertEqual(r.filter(f.matches).map(\.merchant), ["Mid"])
    }

    func testFilterByDateRangeAndConfidenceCeiling() {
        let r = rows([
            tx(merchant: "Old", confidence: .high, date: date(1_000)),
            tx(merchant: "InRangeLow", confidence: .low, date: date(5_000)),
            tx(merchant: "InRangeHigh", confidence: .high, date: date(5_500)),
        ])
        var f = TransactionListFilter()
        f.startDate = date(2_000)
        f.endDate = date(6_000)
        f.maxConfidence = .low   // ceiling: only low-confidence rows
        XCTAssertEqual(r.filter(f.matches).map(\.merchant), ["InRangeLow"])
    }

    func testInactiveFilterMatchesEverything() {
        let r = rows([tx(date: date(1)), tx(direction: .credit, date: date(2))])
        let f = TransactionListFilter()
        XCTAssertFalse(f.isActive)
        XCTAssertEqual(r.filter(f.matches).count, 2)
    }

    func testTodayPresetBoundsCoverOnlyToday() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Muscat")!
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let f = TransactionListFilter.today(calendar: cal, now: now)
        let start = cal.startOfDay(for: now)
        let yesterday = start.addingTimeInterval(-1)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: start)!
        XCTAssertNotNil(f.startDate); XCTAssertNotNil(f.endDate)
        XCTAssertGreaterThanOrEqual(now, f.startDate!)
        XCTAssertLessThanOrEqual(now, f.endDate!)
        XCTAssertLessThan(yesterday, f.startDate!)
        XCTAssertGreaterThan(tomorrow, f.endDate!)
    }

    // MARK: - T4 transfer-link persistence

    func testLinkedTransferIdRoundTripsThroughCodable() throws {
        let counterpart = UUID()
        var t = tx(date: date(1))
        t.linkedTransferId = counterpart
        t.excludedFromReports = true
        let data = try JSONEncoder().encode(t)
        let decoded = try JSONDecoder().decode(Transaction.self, from: data)
        XCTAssertEqual(decoded.linkedTransferId, counterpart)
        XCTAssertTrue(decoded.excludedFromReports)
        XCTAssertEqual(decoded, t)
    }

    // MARK: - J1-07/MA-09: advanced-filter amount parsing via Money(decimalString:currency:)

    func testFilterMinorParsesArabicIndicDigitsAndDecimalSeparator() {
        // "١٢٫٥٠٠" is Arabic-Indic digits + separator for "12.500" → 12.500 OMR → 12500 minor (baisa).
        XCTAssertEqual(TransactionFilterSheet.minor("١٢٫٥٠٠", .omr), 12_500)
    }

    func testFilterMinorStripsGroupingCommas() {
        XCTAssertEqual(TransactionFilterSheet.minor("1,500", .omr), 1_500_000, "1,500 OMR, not 1.5")
    }

    func testFilterMinorRejectsTrailingGarbage() {
        XCTAssertNil(TransactionFilterSheet.minor("12.5abc", .omr), "trailing garbage is rejected, not silently truncated")
    }

    func testFilterMinorRejectsTooManyFractionalDigits() {
        XCTAssertNil(TransactionFilterSheet.minor("12.5555", .omr), "OMR only allows 3 fractional digits")
    }

    // MARK: - J1-11: SmartFilter.fold folds Arabic-Indic digits and the Arabic decimal separator

    func testSmartFilterFoldNormalizesArabicIndicDigitsAndSeparator() {
        XCTAssertEqual(SmartFilter.fold("١٢٫٥"), "12.5")
    }

    func testSearchMatchesAmountTypedWithArabicDigits() {
        let r = rows([tx(merchant: "X", amountMinor: 12_500, date: date(1))])
        // Arabic-Indic "12.500" — must match the ASCII `decimalString` haystack ("12.500").
        let out = TransactionListView.filtered(r, searchText: "١٢٫٥٠٠", chips: [])
        XCTAssertEqual(out.count, 1, "an Arabic-keyboard amount search matches the ASCII amount haystack")
    }

    // MARK: - J1-03: bounded search finds matches beyond the loaded window

    func testLoadWithActiveSearchFindsMatchBeyondFirstPage() async throws {
        let repo = InMemoryTransactionRepository()
        // A full page of non-matching (newer) rows, plus one matching row older than the whole page.
        for i in 0..<TransactionListViewModel.pageSize {
            try await repo.insert(tx(merchant: "NoMatch\(i)", date: date(TimeInterval(1_000 + i))))
        }
        try await repo.insert(tx(merchant: "Lulu Hypermarket", date: date(1)))

        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load(storeFilter: .init(searchText: "lulu"))

        XCTAssertTrue(vm.rows.contains { $0.merchant == "Lulu Hypermarket" },
                       "the match beyond the first page was found through the cursor")
    }

    /// J1-03 — the "filtered-empty-first-page" paging deadlock: a page whose rows all fail the
    /// client-only residual filter must not leave the caller stuck; `load`/`loadNextPage` keep pulling
    /// further pages (bounded) until a client-visible match turns up or the store is exhausted.
    func testLoadAutoPagesPastAnEmptyResidualPageUntilItFindsAMatch() async throws {
        let repo = InMemoryTransactionRepository()
        for i in 0..<TransactionListViewModel.pageSize {
            try await repo.insert(tx(merchant: "Exclude", date: date(TimeInterval(1_000 + i))))
        }
        try await repo.insert(tx(merchant: "Include", date: date(1)))

        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load(storeFilter: .init(searchText: "Include"))

        XCTAssertTrue(vm.rows.contains { $0.merchant == "Include" }, "auto-paged past the empty-residual first page instead of stopping")
    }

    func testOnlyMatchAt551CanResumeWithoutVisibleAnchor() async {
        let ledger = (1...551).map { tx(merchant: $0 == 551 ? "مَـقْهَى الأَمَانَة" : "Other",
                                        date: date(Double(552 - $0))) }
        let vm = paged(ledger)
        let filter = TransactionListStoreFilter(searchText: "مقهي الامانه")
        let first = await vm.load(storeFilter: filter)
        XCTAssertEqual(first, .paused)
        XCTAssertEqual(vm.scannedCount, 500)
        XCTAssertTrue(vm.rows.isEmpty)
        XCTAssertTrue(vm.hasMore)
        XCTAssertNil(vm.transaction(id: ledger[0].id))
        let last = await vm.loadNextPage()
        XCTAssertEqual(last, .exhausted)
        XCTAssertEqual(vm.rows.map(\.id), [ledger[550].id])
        XCTAssertEqual(vm.sections.flatMap(\.rows), vm.rows)
    }

    func testRefreshStopsAtOnePersistentFailureAndRetryRestoresDepth() async {
        struct Failure: Error {}
        let ledger = (1...120).map { tx(date: date(Double(121 - $0))) }
        var fail = false
        var failures = 0
        let vm = TransactionListViewModel(accounts: accounts, fetchTransactions: { [] }, fetchPage: { cursor, limit, _ in
            if fail, cursor?.id == ledger[49].id {
                failures += 1
                throw Failure()
            }
            return TransactionListViewModel.page(from: ledger, after: cursor, limit: limit)
        })
        await vm.load()
        await vm.loadNextPage()
        await vm.loadNextPage()
        fail = true
        let outcome = await vm.refresh()
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(vm.loadFailed)
        XCTAssertEqual(failures, 1)
        XCTAssertFalse(vm.isPaging)
        fail = false
        let recovered = await vm.retry()
        XCTAssertEqual(recovered, .exhausted)
        XCTAssertEqual(vm.rows.map(\.id), ledger.map(\.id))
        XCTAssertFalse(vm.loadFailed)
    }

    private func paged(_ ledger: [Transaction]) -> TransactionListViewModel {
        TransactionListViewModel(accounts: accounts, fetchTransactions: { [] }, fetchPage: { cursor, limit, _ in
            TransactionListViewModel.page(from: ledger, after: cursor, limit: limit)
        })
    }

    func testExactTimestampTiesAndSectionsAcrossPages() async {
        let timestamp = date(1_700_000_000)
        let ledger = (0..<101).map { index in
            Transaction(accountId: bankAccountId, amount: Money(amountMinor: Int64(index + 1), currency: .omr),
                        direction: .debit, date: timestamp, createdAt: timestamp)
        }.sorted { $0.id > $1.id }
        let vm = paged(ledger)
        await vm.load()
        await vm.loadNextPage()
        await vm.loadNextPage()
        XCTAssertFalse(vm.hasMore)
        XCTAssertEqual(vm.rows.map(\.id), ledger.map(\.id))
        XCTAssertEqual(vm.sections.count, 1)
        XCTAssertEqual(vm.sections.first?.rows, vm.rows)
    }

    func testRepeatedPageFailsOnceWithoutAppendingDuplicates() async {
        let ledger = (1...50).map { tx(date: date(Double(51 - $0))) }
        var calls = 0
        let vm = TransactionListViewModel(accounts: accounts, fetchTransactions: { [] }, fetchPage: { _, _, _ in
            calls += 1
            return ledger
        })
        await vm.load()
        let next = await vm.loadNextPage()
        XCTAssertEqual(next, .stalled)
        XCTAssertTrue(vm.loadFailed)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(vm.rows.map(\.id), ledger.map(\.id))
    }

    func testDelayedOldSearchAndOldContinuationCannotWin() async {
        for delayContinuation in [false, true] {
            let a = (1...51).map { tx(merchant: "Old", date: date(Double(52 - $0))) }
            let b = tx(merchant: "New", date: date(10))
            let (started, signal) = AsyncStream<Void>.makeStream()
            let (resume, release) = AsyncStream<Void>.makeStream()
            let old = TransactionListStoreFilter(searchText: "old")
            let new = TransactionListStoreFilter(searchText: "new")
            let vm = TransactionListViewModel(accounts: accounts, fetchTransactions: { [] }, fetchPage: { cursor, limit, filter in
                if filter == new { return [b] }
                if (cursor != nil) == delayContinuation {
                    signal.finish()
                    for await _ in resume {}
                }
                return TransactionListViewModel.page(from: a, after: cursor, limit: limit)
            })
            if delayContinuation { await vm.load(storeFilter: old) }
            let obsolete = Task { @MainActor in
                if delayContinuation { return await vm.loadNextPage() }
                return await vm.load(storeFilter: old)
            }
            for await _ in started {}
            let busy = await vm.refresh()
            XCTAssertEqual(busy, .busy)
            await vm.load(storeFilter: new)
            release.finish()
            let result = await obsolete.value
            XCTAssertEqual(result, .cancelled)
            XCTAssertEqual(vm.rows.map(\.id), [b.id])
            XCTAssertEqual(vm.sections.flatMap(\.rows), vm.rows)
            XCTAssertNil(vm.transaction(id: a[0].id))
            XCTAssertFalse(vm.isPaging)
            XCTAssertFalse(vm.loadFailed)
        }
    }

    func testCancelDuringFetchAndResumeWithoutAdvancingCursor() async {
        let ledger = (1...51).map { tx(date: date(Double(52 - $0))) }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let vm = TransactionListViewModel(accounts: accounts, fetchTransactions: { [] }, fetchPage: { cursor, limit, _ in
            if cursor != nil {
                signal.finish()
                for await _ in resume {}
            }
            return TransactionListViewModel.page(from: ledger, after: cursor, limit: limit)
        })
        await vm.load()
        let ongoing = Task { @MainActor in await vm.loadNextPage() }
        for await _ in started {}
        vm.cancelPaging()
        release.finish()
        let result = await ongoing.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(vm.paused)
        XCTAssertEqual(vm.scannedCount, 50)
        await vm.retry()
        XCTAssertEqual(vm.rows.map(\.id), ledger.map(\.id))
    }

    func testRevisionChangeDuringFetchAndBetweenPages() async {
        var version = TransactionListRevision(storeUUID: UUID(), epoch: 1)
        var ledger = (1...51).map { tx(date: date(Double(52 - $0))) }
        var drift = true
        let vm = TransactionListViewModel(accounts: accounts, fetchTransactions: { [] }, fetchPage: { cursor, limit, _ in
            if drift { version = TransactionListRevision(storeUUID: version.storeUUID, epoch: version.epoch + 1) }
            return TransactionListViewModel.page(from: ledger, after: cursor, limit: limit)
        }, readRevision: { version })
        let first = await vm.load()
        XCTAssertEqual(first, .invalidated)
        XCTAssertTrue(vm.rows.isEmpty)
        XCTAssertTrue(vm.loadFailed)
        drift = false
        await vm.retry()
        let removed = ledger[0]
        ledger[0] = tx(merchant: "Replacement", date: removed.date)
        version = TransactionListRevision(storeUUID: UUID(), epoch: version.epoch)
        await vm.loadNextPage()
        XCTAssertEqual(vm.rows.map(\.id), ledger.map(\.id))
        XCTAssertNil(vm.transaction(id: removed.id))
    }

    func testReopeningChecksRevisionAndPreservesWarmDepth() async {
        let ledger = (1...101).map { tx(date: date(Double(102 - $0))) }
        var version = TransactionListRevision(storeUUID: UUID(), epoch: 1)
        var reads = 0
        let vm = TransactionListViewModel(accounts: accounts, fetchTransactions: { [] }, fetchPage: { cursor, limit, _ in
            reads += 1
            return TransactionListViewModel.page(from: ledger, after: cursor, limit: limit)
        }, readRevision: { version })
        await vm.open(.init())
        await vm.loadNextPage()
        await vm.open(.init())
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(vm.rows.count, 100)
        version = TransactionListRevision(storeUUID: version.storeUUID, epoch: 2)
        await vm.open(.init())
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(vm.rows.map(\.id), ledger.prefix(100).map(\.id))
    }

    func testContinueRemainsAvailableAfterAVisiblePageAndAFullMissBatch() async {
        let ledger: [Transaction] = (1...601).map { index in
            let name = (index == 1 || index == 601) ? "Match" : "Other"
            let timestamp = date(Double(602 - index))
            return tx(merchant: name, date: timestamp)
        }
        let vm = paged(ledger)
        await vm.load(storeFilter: .init(searchText: "Match"))
        let paused = await vm.loadNextPage()
        XCTAssertEqual(paused, .paused)
        XCTAssertEqual(vm.scannedCount, 550)
        XCTAssertEqual(vm.rows.map(\.id), [ledger[0].id])
        await vm.retry()
        XCTAssertEqual(vm.rows.map(\.id), [ledger[0].id, ledger[600].id])
        let refreshing = await vm.refresh()
        XCTAssertEqual(refreshing, .paused)
        XCTAssertEqual(vm.scannedCount, 500)
        await vm.retry()
        XCTAssertFalse(vm.hasMore)
        XCTAssertEqual(vm.rows.map(\.id), [ledger[0].id, ledger[600].id])
    }

    func testArabicQueryStartsAtTokenBoundaryAndRetainsOriginalSpelling() {
        let original = "Cafe مَـقْهَى الأَمَانَة"
        let input = rows([tx(merchant: original, date: date(1))])
        XCTAssertEqual(TransactionListView.filtered(input, searchText: "مقهي", chips: []).first?.merchant, original)
        XCTAssertTrue(TransactionListView.filtered(input, searchText: "قهي", chips: []).isEmpty)
    }

    func testSearchQueryAndRowsAgreeAcrossArabicAndStructuredMetadata() async throws {
        let repo = InMemoryTransactionRepository()
        var entry = tx(merchant: "مَـقْهَى الأَمَانَة Cafe", confidence: .medium, date: date(1))
        entry.reference = "X-1234"
        entry.tags = ["مَدْرَسة"]
        entry.rawMessage = "private-only"
        try await repo.insert(entry)
        try await repo.insert(tx(merchant: "Other", date: date(2)))
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        for text in ["مقهي الامانه cafe", "Bank Muscat", "١٢٫٥٠٠", "x-١٢٣٤", "مدرسه", entry.synthesizedReference] {
            let filter = TransactionListStoreFilter(searchText: text, chips: [.lowConfidence, .expense])
            let query = filter.query(after: nil, limit: 50)
            XCTAssertFalse(query.hasTextAmountDirectionFilter)
            XCTAssertEqual(query.maxConfidenceLevel, .medium)
            await vm.load(storeFilter: filter)
            XCTAssertEqual(vm.rows.map(\.id), [entry.id], text)
        }
        await vm.load(storeFilter: .init(searchText: "private-only"))
        XCTAssertTrue(vm.rows.isEmpty)
        XCTAssertFalse(vm.hasMore)
    }

    func testUndoAfterCategoryChangeHidesLastMatch() async throws {
        let repo = InMemoryTransactionRepository()
        let entry = tx(merchant: nil, date: date(1))
        try await repo.insert(entry)
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load(storeFilter: .init(chips: [.uncategorized]))
        let edit = await vm.recategorize(ids: [entry.id], to: SampleData.catFoodId)
        XCTAssertTrue(vm.rows.isEmpty)
        let failed = await vm.restore(snapshot: edit.succeeded, deleted: false)
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(vm.rows.map(\.id), [entry.id])
        let value = try await repo.fetch(id: entry.id)
        XCTAssertNil(value?.categoryId)
    }

    // MARK: - J1-04: propagate success/failure instead of try?-flattening

    func testLoadFailureSetsDistinctLoadFailedState() async throws {
        let repo = AlwaysFailingTransactionRepository()
        let vm = TransactionListViewModel(repository: repo, accounts: accounts)
        await vm.load()
        XCTAssertTrue(vm.hasLoaded, "hasLoaded still flips so the view can stop showing a spinner")
        XCTAssertTrue(vm.loadFailed, "a thrown read is a distinct failure state, not a silently-empty ledger")
        XCTAssertTrue(vm.rows.isEmpty)
    }

    func testDeleteThrowsAndLeavesRowInPlaceOnStoreFailure() async throws {
        let repo = InMemoryTransactionRepository()
        let stored = tx(merchant: "Keep", date: date(1))
        try await repo.insert(stored)
        let failing = DeleteFailingTransactionRepository(inner: repo)
        let vm = TransactionListViewModel(repository: failing, accounts: accounts)
        await vm.load()
        XCTAssertEqual(vm.rows.count, 1)

        await XCTAssertThrowsErrorAsync(try await vm.delete(id: stored.id))
        XCTAssertEqual(vm.rows.map(\.id), [stored.id], "a failed delete write leaves the row in place — no optimistic removal")
        let stillStored = try await repo.fetch(id: stored.id)
        XCTAssertNotNil(stillStored, "the store itself was never actually touched")
    }
}

// MARK: - J1-04 test doubles

/// Every read throws — exercises the distinct `loadFailed` state instead of a silently-empty ledger.
private actor AlwaysFailingTransactionRepository: TransactionRepository {
    struct Failure: Error {}
    func insert(_ transaction: Transaction) async throws { throw Failure() }
    func update(_ transaction: Transaction) async throws { throw Failure() }
    func delete(id: UUID) async throws { throw Failure() }
    func deleteRawMessage(id: UUID) async throws { throw Failure() }
    func fetch(id: UUID) async throws -> Transaction? { throw Failure() }
    func fetch(query: TransactionQuery) async throws -> [Transaction] { throw Failure() }
    func fetchAll() async throws -> [Transaction] { throw Failure() }
}

/// Delegates every call to `inner` except `delete(id:)`, which always throws — exercises the "roll back /
/// leave the row in place" contract on a write failure.
private actor DeleteFailingTransactionRepository: TransactionRepository {
    struct Failure: Error {}
    let inner: InMemoryTransactionRepository
    init(inner: InMemoryTransactionRepository) { self.inner = inner }
    func insert(_ transaction: Transaction) async throws { try await inner.insert(transaction) }
    func update(_ transaction: Transaction) async throws { try await inner.update(transaction) }
    func delete(id: UUID) async throws { throw Failure() }
    func deleteRawMessage(id: UUID) async throws { try await inner.deleteRawMessage(id: id) }
    func fetch(id: UUID) async throws -> Transaction? { try await inner.fetch(id: id) }
    func fetch(query: TransactionQuery) async throws -> [Transaction] { try await inner.fetch(query: query) }
    func fetchAll() async throws -> [Transaction] { try await inner.fetchAll() }
}

/// Small async-aware `XCTAssertThrowsError` — the stdlib macro doesn't accept an `async throws` autoclosure.
private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error to be thrown", file: file, line: line)
    } catch {
        // Expected.
    }
}
