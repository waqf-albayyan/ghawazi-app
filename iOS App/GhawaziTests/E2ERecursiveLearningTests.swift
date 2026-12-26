// v0.13.9 — 2026-07-31 audit: proves the recursive-learning loop end to end (parse -> user correction ->
// tally -> promotion -> the NEXT parse applies the learned rule BEFORE any AI categorization step), then
// the specific paths the audit brief called out: bulk "correct all" (review queue) and bulk recategorize
// (list feed) must tally once per DISTINCT merchant, not once per transaction; a learned rule must survive
// a later merchant-alias merge; an Unknown/blank merchant must learn nothing; and the whole loop must be
// identical with telemetry OFF (the default). Every merchant/category name below is invented for this pass.
import XCTest
@testable import Ghawazi

@MainActor
final class E2ERecursiveLearningTests: XCTestCase {

    private let grocery = SampleData.catGroceryId
    private let shopping = SampleData.catShoppingId

    private let accountId = UUID(uuidString: "E2E00001-0000-0000-0000-000000000001")!
    private var accounts: [Account] {
        [Account(id: accountId, name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr)]
    }

    // MARK: - A precise-template stub that reports a fixed merchant, uncategorized (low confidence)

    private struct MerchantStubTemplate: BankTemplate {
        let bankId = "stub"
        let displayName = "Stub"
        let senderIds: [String] = ["STUB"]
        let merchant: String

        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
            ParseResult(
                rawMessage: rawMessage, importSource: source,
                amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high),
                direction: ParsedField(value: .debit, confidence: .high),
                date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: .high),
                merchant: ParsedField(value: merchant, confidence: .high)
                // category is left at its default (nil, .low) — exactly what a deterministic template
                // produces; categorization is not this stub's job.
            )
        }
    }

    /// Counts calls and always suggests the WRONG category — so a test asserting "AI was never consulted"
    /// fails loudly (a different category would leak through) if the learned-category gate is ever
    /// reordered or dropped, rather than passing by accident.
    private final class SpyAIClient: AIClient, @unchecked Sendable {
        let availability: AIAvailability = .available
        private(set) var suggestCategoryCallCount = 0
        let wrongCategoryId: UUID

        init(wrongCategoryId: UUID) { self.wrongCategoryId = wrongCategoryId }

        func suggestCategory(for result: ParseResult, from categories: [Ghawazi.Category]) async -> CategorySuggestion? {
            suggestCategoryCallCount += 1
            return CategorySuggestion(categoryId: wrongCategoryId, confidence: Confidence(level: .high, score: 0.9))
        }
    }

    // MARK: - 1. Full closed loop: parse -> correct -> tally -> promote -> next parse applies BEFORE AI

    /// Reference-type wrapper so a `@Sendable` closure can read the LATEST learner state without
    /// capturing a mutable `var` directly (Swift 6 concurrency-safety; `RuleLearner` itself is a value
    /// type mutated only from this single test's synchronous `await` sequence, never concurrently).
    private final class LearnerBox: @unchecked Sendable {
        var learner = RuleLearner()   // default threshold 2, no AI/network involved anywhere in this type
    }

    func testFullLoopParseCorrectPromoteAppliesBeforeAI() async throws {
        let merchant = "Zeta Bakery"
        let box = LearnerBox()
        let spyAI = SpyAIClient(wrongCategoryId: shopping)   // "AI" always suggests the WRONG category

        func engine() -> ParsingEngine {
            ParsingEngine(
                templates: [MerchantStubTemplate(merchant: merchant)],
                aiClient: spyAI,
                categories: SampleData.categories,
                mode: .maximumAccuracy,   // AI categorization fully enabled — the learned rule must still win
                learnedCategory: { result in box.learner.category(forMerchant: result.merchant.value ?? "") }
            )
        }

        // Before any correction: no learned rule yet, so the (wrong-suggesting) AI DOES get a turn and its
        // suggestion is what the pipeline reports — proving the gate genuinely depends on a learned rule
        // existing, not on some other short-circuit.
        let firstParse = try await engine().parse(rawMessage: "raw 1", senderId: "STUB", source: .shortcutsSMS)
        XCTAssertEqual(firstParse?.category.value, shopping, "with nothing learned yet, AI's suggestion stands")
        XCTAssertEqual(spyAI.suggestCategoryCallCount, 1)

        // User correction #1 — tallies only, does not yet promote.
        XCTAssertNil(box.learner.recordCorrection(merchant: merchant, categoryId: grocery), "first correction only tallies")
        let afterFirstCorrection = try await engine().parse(rawMessage: "raw 2", senderId: "STUB", source: .shortcutsSMS)
        XCTAssertEqual(afterFirstCorrection?.category.value, shopping, "still no rule -> AI's (wrong) suggestion still stands")

        // User correction #2 — SAME merchant, SAME category: reaches the threshold and promotes a rule.
        let promoted = box.learner.recordCorrection(merchant: merchant, categoryId: grocery)
        XCTAssertNotNil(promoted, "the second identical correction promotes a learned rule")

        // The VERY NEXT parse of the same merchant applies the learned rule, at HIGH confidence, and never
        // even asks AI — `ParsingEngine.finish` runs `applyLearnedCategory` before `categorize`, and
        // `categorize` itself skips whenever the category is no longer `.low` confidence.
        let callsBeforeThirdParse = spyAI.suggestCategoryCallCount
        let afterPromotion = try await engine().parse(rawMessage: "raw 3", senderId: "STUB", source: .shortcutsSMS)
        XCTAssertEqual(afterPromotion?.category.value, grocery, "the learned rule now wins over AI's suggestion")
        XCTAssertEqual(afterPromotion?.category.confidence.level, .high, "a learned rule is applied at high confidence")
        XCTAssertEqual(spyAI.suggestCategoryCallCount, callsBeforeThirdParse,
                       "AI categorization was never even invoked once a learned rule applied")
    }

    // MARK: - 2. Bulk "correct all" in the review queue: once per DISTINCT merchant, not once per transaction

    func testReviewQueueBulkCorrectAllTalliesOncePerDistinctMerchant() async throws {
        let repo = InMemoryTransactionRepository()
        func lowConfTx(merchant: String) -> Transaction {
            Transaction(accountId: accountId, amount: Money(amountMinor: 3_000, currency: .omr),
                       direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_000),
                       merchantName: merchant, confidence: .low)
        }
        // THREE rows, same merchant (two spelling variants that fold to the same key) — one bulk tap.
        let t1 = lowConfTx(merchant: "Yalla Grill")
        let t2 = lowConfTx(merchant: "YALLA GRILL")
        let t3 = lowConfTx(merchant: "yalla  grill")
        try await repo.insert(t1); try await repo.insert(t2); try await repo.insert(t3)

        final class LearnedCorrectionSpy: @unchecked Sendable {
            private(set) var calls: [(merchant: String, categoryId: UUID)] = []
            func record(_ merchant: String, _ categoryId: UUID) { calls.append((merchant, categoryId)) }
        }
        let spy = LearnedCorrectionSpy()
        let viewModel = ReviewQueueViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { spy.record($0, $1) }
        )
        await viewModel.load()
        XCTAssertEqual(viewModel.rows.count, 3)

        let failed = await viewModel.correctAll(ids: [t1.id, t2.id, t3.id], toCategory: grocery)
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(spy.calls.count, 1,
                       "3 rows from the SAME merchant corrected in ONE bulk tap must tally as ONE correction, not 3")
        XCTAssertEqual(spy.calls.first?.categoryId, grocery)

        // Prove it end-to-end against the REAL RuleLearner too: one bulk tap alone (even across 3 rows)
        // must NOT reach the threshold-2 promotion by itself.
        var learner = RuleLearner()
        for call in spy.calls { _ = learner.recordCorrection(merchant: call.merchant, categoryId: call.categoryId) }
        XCTAssertNil(learner.category(forMerchant: "Yalla Grill"), "one bulk action alone must not promote a rule")

        // A SECOND, separate bulk correction (a distinct human decision, on new rows) of the SAME merchant
        // reaches the threshold and promotes.
        let t4 = lowConfTx(merchant: "Yalla Grill")
        try await repo.insert(t4)
        await viewModel.load()
        _ = await viewModel.correctAll(ids: [t4.id], toCategory: grocery)
        XCTAssertEqual(spy.calls.count, 2)
        for call in spy.calls { _ = learner.recordCorrection(merchant: call.merchant, categoryId: call.categoryId) }
        XCTAssertEqual(learner.category(forMerchant: "Yalla Grill"), grocery,
                       "two SEPARATE bulk corrections of the same merchant DO promote — this is 2 human decisions, not 1")
    }

    // MARK: - 3. Bulk recategorize in the transaction list: same per-merchant dedup contract

    func testTransactionListBulkRecategorizeTalliesOncePerDistinctMerchant() async throws {
        let repo = InMemoryTransactionRepository()
        func tx(merchant: String) -> Transaction {
            Transaction(accountId: accountId, amount: Money(amountMinor: 4_000, currency: .omr),
                       direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_000),
                       merchantName: merchant, categoryId: shopping, confidence: .high)
        }
        let t1 = tx(merchant: "Noor Pharmacy")
        let t2 = tx(merchant: "NOOR PHARMACY")
        try await repo.insert(t1); try await repo.insert(t2)

        final class LearnedCorrectionSpy: @unchecked Sendable {
            private(set) var calls: [(merchant: String, categoryId: UUID)] = []
            func record(_ merchant: String, _ categoryId: UUID) { calls.append((merchant, categoryId)) }
        }
        let spy = LearnedCorrectionSpy()
        let viewModel = TransactionListViewModel(
            repository: repo, accounts: accounts,
            recordLearnedCorrection: { spy.record($0, $1) }
        )
        await viewModel.load()

        let outcome = await viewModel.recategorize(ids: [t1.id, t2.id], to: grocery)
        XCTAssertEqual(outcome.failedCount, 0)
        XCTAssertEqual(spy.calls.count, 1,
                       "2 rows, same merchant, one bulk recategorize -> exactly ONE learning event")
        XCTAssertEqual(spy.calls.first?.categoryId, grocery)

        // Clearing a category (`to: nil`) must never feed the learner — "uncategorizing teaches nothing".
        let t3 = tx(merchant: "Noor Pharmacy")
        try await repo.insert(t3)
        await viewModel.load()
        _ = await viewModel.recategorize(ids: [t3.id], to: nil)
        XCTAssertEqual(spy.calls.count, 1, "clearing a category must not record a learning event")
    }

    // MARK: - 4. A learned rule survives a LATER user-merged merchant alias

    func testLearnedRuleMatchesAMerchantAliasMergedAfterLearning() async {
        // Learn a rule BEFORE any merge exists — mirrors production: `LearnedRuleStore` persists `rules`
        // across relaunches, while `MerchantAliasStore.loadResolver()` is re-read fresh on every launch, so
        // a merge created any time after learning is picked up by the NEXT `RuleLearner` construction, not
        // by mutating the one that learned the rule.
        var learnerBeforeMerge = RuleLearner(resolver: MerchantAliasResolver(aliases: []))
        _ = learnerBeforeMerge.recordCorrection(merchant: "Bilal Mart", categoryId: grocery)
        _ = learnerBeforeMerge.recordCorrection(merchant: "Bilal Mart", categoryId: grocery)
        XCTAssertEqual(learnerBeforeMerge.category(forMerchant: "Bilal Mart"), grocery)

        // The user now merges "Bilal Mart" into a new canonical spelling — simulated exactly as
        // `LearnedRuleStore.loadLearner()` would rebuild it: same persisted `rules`, a FRESH resolver.
        let mergedAlias = MerchantAlias(canonical: "Bilal Supermarket",
                                        foldedSources: [MerchantNormalizer.fold("Bilal Mart"),
                                                        MerchantNormalizer.fold("Bilal Supermarket")])
        let resolverAfterMerge = MerchantAliasResolver(aliases: [mergedAlias])
        var learnerAfterMerge = RuleLearner(resolver: resolverAfterMerge)
        learnerAfterMerge.rules = learnerBeforeMerge.rules   // the persisted half of the loop

        // The rule must still fire for the SAME raw string that taught it...
        XCTAssertEqual(learnerAfterMerge.category(forMerchant: "Bilal Mart"), grocery,
                       "a rule learned before a merge must not go silently stale after the merge")
        // ...and now ALSO under the new canonical spelling — the whole point of merging them.
        XCTAssertEqual(learnerAfterMerge.category(forMerchant: "Bilal Supermarket"), grocery,
                       "the merge should unify lookup under the new canonical name too")
    }

    // MARK: - 5. Unknown / blank merchant learns NOTHING, end to end through the review queue

    func testUnknownMerchantThroughReviewQueueLearnsNothing() async throws {
        let repo = InMemoryTransactionRepository()
        // The honest "no merchant identified" state is `merchantName == nil` — never the UI's
        // "Unknown merchant" display fallback string (see RuleLearnerTests for that distinction).
        let blank1 = Transaction(accountId: accountId, amount: Money(amountMinor: 2_000, currency: .omr),
                                 direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_000),
                                 merchantName: nil, confidence: .low)
        let blank2 = Transaction(accountId: accountId, amount: Money(amountMinor: 2_500, currency: .omr),
                                 direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_100),
                                 merchantName: nil, confidence: .low)
        try await repo.insert(blank1); try await repo.insert(blank2)

        final class LearnedCorrectionSpy: @unchecked Sendable {
            private(set) var callCount = 0
            func record(_ merchant: String, _ categoryId: UUID) { callCount += 1 }
        }
        let spy = LearnedCorrectionSpy()
        let viewModel = ReviewQueueViewModel(repository: repo, accounts: accounts,
                                             recordLearnedCorrection: { spy.record($0, $1) })
        await viewModel.load()
        _ = await viewModel.correctAll(ids: [blank1.id, blank2.id], toCategory: grocery)

        XCTAssertEqual(spy.callCount, 0, "an Unknown/blank merchant must never reach the learner, even in bulk")
    }

    // MARK: - 6. Telemetry OFF (the default) — learning behaves identically

    func testLearningIsIdenticalWithTelemetryOff() async throws {
        let defaults = UserDefaults(suiteName: "E2ERecursiveLearningTests.telemetryOff.\(UUID())")!
        defer { defaults.removePersistentDomain(forName: defaults.description) }
        let telemetry = Telemetry(defaults: defaults)
        XCTAssertFalse(telemetry.isEnabled, "telemetry defaults OFF")

        let repo = InMemoryTransactionRepository()
        func lowConfTx(merchant: String) -> Transaction {
            Transaction(accountId: accountId, amount: Money(amountMinor: 1_500, currency: .omr),
                       direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_000),
                       merchantName: merchant, confidence: .low)
        }
        let t1 = lowConfTx(merchant: "Fanoos Cafe")
        try await repo.insert(t1)

        var learner = RuleLearner()
        let viewModel = ReviewQueueViewModel(
            repository: repo, accounts: accounts, telemetry: telemetry,
            recordLearnedCorrection: { merchant, categoryId in
                _ = learner.recordCorrection(merchant: merchant, categoryId: categoryId)
            }
        )
        await viewModel.load()
        _ = await viewModel.correctAll(ids: [t1.id], toCategory: grocery)
        XCTAssertNil(learner.category(forMerchant: "Fanoos Cafe"), "first correction only tallies")

        let t2 = lowConfTx(merchant: "Fanoos Cafe")
        try await repo.insert(t2)
        await viewModel.load()
        _ = await viewModel.correctAll(ids: [t2.id], toCategory: grocery)

        XCTAssertEqual(learner.category(forMerchant: "Fanoos Cafe"), grocery,
                       "the tally -> promote -> apply loop works identically with telemetry OFF")
        XCTAssertFalse(telemetry.isEnabled, "telemetry is still off — the loop does not depend on it")
    }
}
