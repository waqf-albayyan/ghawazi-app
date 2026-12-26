// v0.13.6 — the self-feeding learning loop: persistence, cold-start seeding, deterministic apply, scoring.
import XCTest
@testable import Ghawazi

final class LearningPipelineTests: XCTestCase {

    private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "test.\(UUID().uuidString)")! }

    // MARK: - RuleLearner persistence (rules + not-yet-promoted tallies survive a relaunch)

    func testLearnerCodableRoundTripsRules() throws {
        var learner = RuleLearner(threshold: 2)
        let cat = UUID()
        _ = learner.recordCorrection(merchant: "Lulu", categoryId: cat)   // tally 1
        let learned = learner.recordCorrection(merchant: "Lulu", categoryId: cat)   // tally 2 → promote
        XCTAssertNotNil(learned)

        let data = try JSONEncoder().encode(learner)
        let restored = try JSONDecoder().decode(RuleLearner.self, from: data)
        XCTAssertEqual(restored.category(forMerchant: "LULU HYPERMARKET"), cat)
    }

    func testLearnerCodablePreservesPendingTallyAcrossRelaunch() throws {
        // One correction now (tally 1, below threshold 2) must survive a round-trip so an identical
        // correction after "relaunch" still crosses the threshold — the cold-start requirement.
        var before = RuleLearner(threshold: 2)
        let cat = UUID()
        XCTAssertNil(before.recordCorrection(merchant: "Spar", categoryId: cat))   // tally 1, not learned

        let data = try JSONEncoder().encode(before)
        var after = try JSONDecoder().decode(RuleLearner.self, from: data)
        XCTAssertNil(after.category(forMerchant: "Spar"))                          // not learned yet
        let learned = after.recordCorrection(merchant: "Spar", categoryId: cat)    // tally 1+1 → promote
        XCTAssertNotNil(learned)
        XCTAssertEqual(after.category(forMerchant: "Spar"), cat)
    }

    // MARK: - LearnedRuleStore (the persisted wrapper)

    func testStoreStaticRecordPersistsAndLoads() {
        let defaults = freshDefaults()
        let cat = UUID()
        XCTAssertNil(LearnedRuleStore.record(merchant: "Nesto", categoryId: cat, defaults: defaults))   // tally 1
        let learned = LearnedRuleStore.record(merchant: "Nesto", categoryId: cat, defaults: defaults)   // tally 2 → rule
        XCTAssertNotNil(learned)
        XCTAssertEqual(LearnedRuleStore.loadLearner(defaults: defaults).category(forMerchant: "Nesto"), cat)
    }

    @MainActor func testStoreInstanceRecordAndForget() {
        let defaults = freshDefaults()
        let store = LearnedRuleStore(defaults: defaults)
        let cat = UUID()
        _ = store.recordCorrection(merchant: "Carrefour", categoryId: cat)
        let rule = store.recordCorrection(merchant: "Carrefour", categoryId: cat)
        XCTAssertNotNil(rule)
        XCTAssertEqual(store.category(forMerchant: "Carrefour"), cat)
        store.forget(rule!)
        XCTAssertNil(store.category(forMerchant: "Carrefour"))
        // Forget persisted, so a fresh instance also no longer knows the rule.
        XCTAssertNil(LearnedRuleStore(defaults: defaults).category(forMerchant: "Carrefour"))
    }

    // MARK: - Cold-start seeding

    func testSeedingCategorizesCommonMerchantsOnDayOne() {
        let defaults = freshDefaults()
        LearnedRuleStore.seedIfNeeded(categories: SampleData.categories, defaults: defaults)
        let learner = LearnedRuleStore.loadLearner(defaults: defaults)
        // A noisy real merchant string normalizes to the canonical key the seed is stored under.
        XCTAssertEqual(learner.category(forMerchant: "LULU HYPERMARKET BARKA OM"), SampleData.catGroceryId)
        XCTAssertEqual(learner.category(forMerchant: "OMAN OIL STN 14"), SampleData.catTransportId)
        XCTAssertEqual(learner.category(forMerchant: "NETFLIX.COM"), SampleData.catEntertainmentId)
        // v0.13.7 expanded brands resolve too.
        XCTAssertEqual(learner.category(forMerchant: "GRAND HYPER WADI KABIR"), SampleData.catGroceryId)
        XCTAssertEqual(learner.category(forMerchant: "VOX CINEMAS CITY CENTRE"), SampleData.catEntertainmentId)
    }

    func testSeedingIsIdempotent() {
        let defaults = freshDefaults()
        LearnedRuleStore.seedIfNeeded(categories: SampleData.categories, defaults: defaults)
        let first = LearnedRuleStore.loadLearner(defaults: defaults).rules.count
        LearnedRuleStore.seedIfNeeded(categories: SampleData.categories, defaults: defaults)
        let second = LearnedRuleStore.loadLearner(defaults: defaults).rules.count
        XCTAssertEqual(first, second)
        XCTAssertGreaterThan(first, 0)
    }

    func testUserCorrectionOverridesSeed() {
        let defaults = freshDefaults()
        LearnedRuleStore.seedIfNeeded(categories: SampleData.categories, defaults: defaults)
        // Lulu seeds to Grocery; the user repeatedly files it under Shopping → user wins.
        _ = LearnedRuleStore.record(merchant: "Lulu Hypermarket", categoryId: SampleData.catShoppingId, defaults: defaults)
        _ = LearnedRuleStore.record(merchant: "Lulu Hypermarket", categoryId: SampleData.catShoppingId, defaults: defaults)
        XCTAssertEqual(LearnedRuleStore.loadLearner(defaults: defaults).category(forMerchant: "LULU HYPERMARKET BARKA"),
                       SampleData.catShoppingId)
    }

    // MARK: - Engine applies the learned category deterministically (free-tier, no AI)

    func testEngineAppliesLearnedCategoryWithNoAI() async throws {
        let merchantCat = SampleData.catGroceryId
        let engine = ParsingEngine(
            templates: [],
            heuristicParser: HeuristicParser(),
            learnedCategory: { result in result.merchant.value == "MEGA MART" ? merchantCat : nil }
        )
        let raw = "9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000"
        let result = try await engine.parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.merchant.value, "MEGA MART")
        XCTAssertEqual(result?.category.value, merchantCat)
        XCTAssertEqual(result?.category.confidence.level, .high)
    }

    func testEngineDoesNotOverrideAConfidentCategory() async throws {
        let pre = SampleData.catFoodId
        let other = SampleData.catShoppingId
        let template = StubTemplate(result: Self.makeResult(amountScore: 0.9, merchant: "X",
                                                            category: ParsedField(value: pre, confidence: .high)))
        let engine = ParsingEngine(templates: [template], learnedCategory: { _ in other })
        let result = try await engine.parse(rawMessage: "anything", senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.category.value, pre)   // learned rule never overrides a confident category
    }

    // MARK: - Template scoring (best match, not first match)

    func testEnginePicksHigherConfidenceTemplate() async throws {
        let low  = StubTemplate(result: Self.makeResult(amountScore: 0.6, amountMinor: 1_000, merchant: nil))
        let high = StubTemplate(result: Self.makeResult(amountScore: 0.9, amountMinor: 2_000, merchant: "ACME"))
        // `low` is first in the array; the engine must still prefer `high`.
        let engine = ParsingEngine(templates: [low, high])
        let result = try await engine.parse(rawMessage: "msg", senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.amount.value?.amountMinor, 2_000)
    }

    func testEngineBreaksTieByOptionalFieldCompleteness() async throws {
        let bare = StubTemplate(result: Self.makeResult(amountScore: 0.6, amountMinor: 1_000, merchant: nil))
        let rich = StubTemplate(result: Self.makeResult(amountScore: 0.6, amountMinor: 2_000, merchant: "ACME"))
        let engine = ParsingEngine(templates: [bare, rich])
        let result = try await engine.parse(rawMessage: "msg", senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.amount.value?.amountMinor, 2_000)   // richer optional set wins the tie
    }

    // MARK: - Helpers

    /// A template that returns a fixed result for any message (or nil). For scoring/category tests.
    private struct StubTemplate: BankTemplate {
        let bankId = "stub"
        let displayName = "Stub"
        let senderIds: [String] = ["STUB"]
        let result: ParseResult?
        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? { result }
    }

    private static func makeResult(
        amountScore: Double,
        amountMinor: Int64 = 1_000,
        merchant: String?,
        category: ParsedField<UUID> = ParsedField(value: nil, confidence: .low)
    ) -> ParseResult {
        let conf = Confidence(level: amountScore >= 0.8 ? .high : .medium, score: amountScore)
        return ParseResult(
            rawMessage: "raw",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: amountMinor, currency: .omr), confidence: conf),
            direction: ParsedField(value: .debit, confidence: conf),
            date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: conf),
            merchant: ParsedField(value: merchant, confidence: merchant == nil ? .low : conf),
            category: category
        )
    }
}
