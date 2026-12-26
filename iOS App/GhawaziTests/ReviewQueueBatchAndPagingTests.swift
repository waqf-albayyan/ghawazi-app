// NF-011 (skip/snooze + bulk-correct-to-category) and PE-064 (paged review backlog).
// Drives ReviewQueueViewModel directly (the SwiftUI body can't be tested headlessly). The in-memory
// repo double lives in ProtocolTests.swift (same target). Awaited values are computed into `let`s
// before assertion (no await inside an XCTAssert autoclosure).
import XCTest
@testable import Ghawazi

@MainActor
final class ReviewQueueBatchAndPagingTests: XCTestCase {

    private let accountId = UUID(uuidString: "D0000001-0000-0000-0000-000000000099")!

    private var accounts: [Account] {
        [Account(id: accountId, name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr)]
    }

    private func lowTx(
        merchant: String?,
        date: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: 12_500, currency: .omr),
            direction: .debit,
            date: date,
            merchantName: merchant,
            confidence: .low
        )
    }

    // MARK: - NF-011: skip / snooze

    func testSkipRemovesRowFromVisibleQueueWithoutResolving() async throws {
        let repo = InMemoryTransactionRepository()
        let low = lowTx(merchant: "Souq")
        try await repo.insert(low)

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        await viewModel.load()
        XCTAssertEqual(viewModel.rows.count, 1)

        viewModel.skip(id: low.id)
        XCTAssertTrue(viewModel.rows.isEmpty, "skipped item drops from the visible queue")

        // Snooze is in-memory, not a store write: the transaction stays low-confidence.
        let stored = try await repo.fetch(id: low.id)
        XCTAssertEqual(stored?.confidence.level, .low, "skip does not resolve the item")
    }

    func testSnoozedItemStaysHiddenAcrossReloadButResurfacesInNewSession() async throws {
        let repo = InMemoryTransactionRepository()
        let low = lowTx(merchant: "Souq")
        try await repo.insert(low)

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        await viewModel.load()
        viewModel.skip(id: low.id)
        await viewModel.load()
        XCTAssertTrue(viewModel.rows.isEmpty, "snooze persists across reloads in the same session")

        // A fresh view model (new app session) re-surfaces the still-low item.
        let fresh = ReviewQueueViewModel(repository: repo, accounts: accounts)
        await fresh.load()
        XCTAssertEqual(fresh.rows.count, 1, "snooze is per-session, not a permanent dismissal")
    }

    // MARK: - NF-011: bulk correct-to-category

    func testCorrectAllAssignsCategoryAndPromotesEachSelectedRow() async throws {
        let repo = InMemoryTransactionRepository()
        let a = lowTx(merchant: "A")
        let b = lowTx(merchant: "B")
        let c = lowTx(merchant: "C")
        try await repo.insert(a)
        try await repo.insert(b)
        try await repo.insert(c)

        let category = UUID()
        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts)
        await viewModel.load()

        await viewModel.correctAll(ids: [a.id, b.id], toCategory: category)

        // a and b are recategorized + promoted (leave the queue); c is untouched.
        let storedA = try await repo.fetch(id: a.id)
        let storedB = try await repo.fetch(id: b.id)
        let storedC = try await repo.fetch(id: c.id)
        XCTAssertEqual(storedA?.categoryId, category)
        XCTAssertEqual(storedA?.confidence.level, .high)
        XCTAssertEqual(storedB?.categoryId, category)
        XCTAssertEqual(storedB?.confidence.level, .high)
        XCTAssertNil(storedC?.categoryId, "unselected row keeps its category")
        XCTAssertEqual(storedC?.confidence.level, .low, "unselected row stays in the queue")
        XCTAssertEqual(viewModel.rows.count, 1, "only the untouched low item remains")
    }

    func testCorrectAllRecordsACorrectionPerChangedRow() async throws {
        let suite = "review-batch-tel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let telemetry = Telemetry(defaults: defaults)
        telemetry.setEnabled(true)

        let repo = InMemoryTransactionRepository()
        let a = lowTx(merchant: "A")
        let b = lowTx(merchant: "B")
        try await repo.insert(a)
        try await repo.insert(b)

        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts, telemetry: telemetry)
        await viewModel.load()
        await viewModel.correctAll(ids: [a.id, b.id], toCategory: UUID())

        XCTAssertEqual(telemetry.snapshot().correctedLow, 2, "each genuinely-changed low row is a correction")
    }

    // MARK: - FIX-4: correctAll feeds the self-feeding learning loop, once per DISTINCT merchant

    /// Two DIFFERENT merchants corrected to the same category in one bulk action must each get their own
    /// tally entry — this is the ordinary "apply the same fix to a mixed batch" case.
    func testCorrectAllRecordsOncePerDistinctMerchant() async throws {
        let repo = InMemoryTransactionRepository()
        let a = lowTx(merchant: "Souq")
        let b = lowTx(merchant: "Nesto")
        try await repo.insert(a)
        try await repo.insert(b)

        var recorded: [(merchant: String, categoryId: UUID)] = []
        let category = UUID()
        let viewModel = ReviewQueueViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { recorded.append(($0, $1)) }
        )
        await viewModel.load()
        await viewModel.correctAll(ids: [a.id, b.id], toCategory: category)

        XCTAssertEqual(recorded.count, 2, "each distinct merchant records its own learning event")
        XCTAssertEqual(Set(recorded.map(\.merchant)), ["Souq", "Nesto"])
        XCTAssertTrue(recorded.allSatisfy { $0.categoryId == category })
    }

    /// N transactions from the SAME merchant, corrected together in ONE bulk action, must collapse to
    /// ONE learning event — not N. This is the over-promotion guard: a single noisy bulk action must not
    /// alone be able to satisfy `RuleLearner`'s 2-correction promotion threshold.
    func testCorrectAllCollapsesSameMerchantToOneEventNotOnePerTransaction() async throws {
        let repo = InMemoryTransactionRepository()
        let a = lowTx(merchant: "Souq")
        let b = lowTx(merchant: "souq")   // same merchant, different case — still one signal
        let c = lowTx(merchant: "Souq")
        try await repo.insert(a)
        try await repo.insert(b)
        try await repo.insert(c)

        var recordCount = 0
        let category = UUID()
        let viewModel = ReviewQueueViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { _, _ in recordCount += 1 }
        )
        await viewModel.load()
        await viewModel.correctAll(ids: [a.id, b.id, c.id], toCategory: category)

        XCTAssertEqual(recordCount, 1, "three rows, one merchant, in one bulk action ⇒ one learning event")
    }

    /// End-to-end against the real `LearnedRuleStore`: a bulk action touching 2 rows of the SAME merchant
    /// must NOT promote a rule on its own (that would be treating one human decision as two corrections).
    /// A SECOND, separate bulk action repeating the same merchant→category mapping does promote — the
    /// threshold is satisfied by two distinct correction EVENTS, exactly as for the detail editor.
    func testCorrectAllDoesNotOverPromoteFromOneBulkActionButPromotesOnASecondOne() async throws {
        let suite = "review-batch-learn-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let category = UUID()
        let repo1 = InMemoryTransactionRepository()
        let a = lowTx(merchant: "Souq"); let b = lowTx(merchant: "Souq")
        try await repo1.insert(a); try await repo1.insert(b)
        let vm1 = ReviewQueueViewModel(
            repository: repo1, accounts: accounts,
            recordLearnedCorrection: { merchant, categoryId in
                LearnedRuleStore.record(merchant: merchant, categoryId: categoryId, defaults: defaults)
            }
        )
        await vm1.load()
        await vm1.correctAll(ids: [a.id, b.id], toCategory: category)

        XCTAssertNil(LearnedRuleStore.loadLearner(defaults: defaults).category(forMerchant: "Souq"),
                      "one bulk action on 2 same-merchant rows is ONE event — must not promote alone")

        // A second, separate bulk action (e.g. a later review session) repeats the same mapping.
        let repo2 = InMemoryTransactionRepository()
        let c = lowTx(merchant: "Souq")
        try await repo2.insert(c)
        let vm2 = ReviewQueueViewModel(
            repository: repo2, accounts: accounts,
            recordLearnedCorrection: { merchant, categoryId in
                LearnedRuleStore.record(merchant: merchant, categoryId: categoryId, defaults: defaults)
            }
        )
        await vm2.load()
        await vm2.correctAll(ids: [c.id], toCategory: category)

        XCTAssertEqual(LearnedRuleStore.loadLearner(defaults: defaults).category(forMerchant: "Souq"), category,
                        "a second, distinct correction event reaches the threshold and promotes")
    }

    /// A row whose category is already the target (no real change) must not count toward the learning
    /// signal — mirrors the existing telemetry "genuinely-changed" gate.
    func testCorrectAllDoesNotRecordLearningForUnchangedCategory() async throws {
        let repo = InMemoryTransactionRepository()
        let category = UUID()
        var already = lowTx(merchant: "Lulu"); already.categoryId = category
        try await repo.insert(already)

        var recordCount = 0
        let viewModel = ReviewQueueViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { _, _ in recordCount += 1 }
        )
        await viewModel.load()
        await viewModel.correctAll(ids: [already.id], toCategory: category)

        XCTAssertEqual(recordCount, 0, "confirming an already-correct category is not a correction")
    }

    // MARK: - PE-064: paged backlog

    func testLoadWindowsLargeBacklogAndReportsRemainder() async throws {
        let repo = InMemoryTransactionRepository()
        for i in 0..<5 {
            try await repo.insert(lowTx(merchant: "Low \(i)", date: Date(timeIntervalSince1970: 1_700_000_000 + Double(i))))
        }

        // pageSize 2 → first window shows 2, with 3 remaining.
        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts, pageSize: 2)
        await viewModel.load()
        XCTAssertEqual(viewModel.rows.count, 2, "the first page is bounded")
        XCTAssertGreaterThan(viewModel.remainingCount, 0, "a backlog remains")

        await viewModel.loadMore()
        XCTAssertEqual(viewModel.rows.count, 4, "load more grows the window by one page")

        await viewModel.loadMore()
        XCTAssertEqual(viewModel.rows.count, 5, "the whole backlog is reachable")
        XCTAssertEqual(viewModel.remainingCount, 0, "nothing left to page in")
    }
}
