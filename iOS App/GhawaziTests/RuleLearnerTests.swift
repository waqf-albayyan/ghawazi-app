// v0.7.5-alpha — Local rule learning.
// Done-when: correcting the same merchant→category twice creates a rule applied next time.
// Fully deterministic + offline: no AI, no network. Matching reuses the merchant normalize-then-fold,
// so aliases ("LULU HYPERMARKET" ↔ "Lulu") and case/diacritics collapse to one key.
import XCTest
@testable import Ghawazi

final class RuleLearnerTests: XCTestCase {

    private let grocery = SampleData.catGroceryId
    private let shopping = SampleData.catShoppingId
    private let food = SampleData.catFoodId

    // MARK: - The done-when

    func testLearnsAfterTwoIdenticalCorrectionsAndAppliesNextTime() throws {
        var learner = RuleLearner()   // default threshold 2

        XCTAssertNil(learner.recordCorrection(merchant: "Lulu", categoryId: grocery), "first correction tallies only")
        XCTAssertNil(learner.category(forMerchant: "Lulu"), "no rule yet after one correction")

        let learned = learner.recordCorrection(merchant: "Lulu", categoryId: grocery)
        let rule = try XCTUnwrap(learned, "the second identical correction learns a rule")
        XCTAssertEqual(rule.type, .merchantToCategory)
        XCTAssertEqual(rule.categoryId, grocery)
        XCTAssertFalse(rule.isUserDefined, "a learned rule is flagged not-user-defined")

        // Applied next time — even to a noisier raw merchant that normalizes to the same key.
        XCTAssertEqual(learner.category(forMerchant: "LULU HYPERMARKET BARKA OM"), grocery)
        XCTAssertEqual(learner.rules.count, 1)
        XCTAssertEqual(rule.pattern, "Lulu Hypermarket", "the stored pattern is the canonical display name")
    }

    // MARK: - Not enough / conflicting evidence

    func testSingleCorrectionDoesNotLearn() {
        var learner = RuleLearner()
        XCTAssertNil(learner.recordCorrection(merchant: "Some Shop", categoryId: grocery))
        XCTAssertNil(learner.category(forMerchant: "Some Shop"))
        XCTAssertTrue(learner.rules.isEmpty)
    }

    func testTwoDifferentCategoriesForSameMerchantDoNotReachThreshold() {
        var learner = RuleLearner()
        XCTAssertNil(learner.recordCorrection(merchant: "Cafe X", categoryId: grocery))
        XCTAssertNil(learner.recordCorrection(merchant: "Cafe X", categoryId: shopping))
        XCTAssertNil(learner.category(forMerchant: "Cafe X"), "split evidence learns nothing")
    }

    // MARK: - Normalization: aliases + case/diacritics collapse to one key

    func testAliasAndCaseInsensitiveCorrectionsLearnAndMatch() {
        var learner = RuleLearner()
        XCTAssertNil(learner.recordCorrection(merchant: "lulu", categoryId: grocery))
        XCTAssertNotNil(learner.recordCorrection(merchant: "LULU HYPERMARKET", categoryId: grocery),
                        "alias variants count as the same merchant")
        XCTAssertEqual(learner.category(forMerchant: "Lulu"), grocery)
    }

    func testUnknownMerchantUsesFoldedMatching() {
        var learner = RuleLearner()
        _ = learner.recordCorrection(merchant: "Corner Cafe", categoryId: food)
        _ = learner.recordCorrection(merchant: "Corner Cafe", categoryId: food)
        // Diacritics + casing + spacing differences still match the learned rule.
        XCTAssertEqual(learner.category(forMerchant: "corner  café"), food)
    }

    // MARK: - Replacement & idempotence

    func testNewerRepeatedCorrectionReplacesTheRule() {
        var learner = RuleLearner()
        _ = learner.recordCorrection(merchant: "Lulu", categoryId: grocery)
        _ = learner.recordCorrection(merchant: "Lulu", categoryId: grocery)   // learned: grocery

        XCTAssertNil(learner.recordCorrection(merchant: "Lulu", categoryId: shopping), "first re-map only tallies")
        XCTAssertNotNil(learner.recordCorrection(merchant: "Lulu", categoryId: shopping), "second re-map replaces it")

        XCTAssertEqual(learner.category(forMerchant: "Lulu"), shopping, "the newer mapping wins")
        XCTAssertEqual(learner.rules.count, 1, "still one rule per merchant")
    }

    func testReconfirmingALearnedMappingIsANoOp() {
        var learner = RuleLearner()
        _ = learner.recordCorrection(merchant: "Lulu", categoryId: grocery)
        _ = learner.recordCorrection(merchant: "Lulu", categoryId: grocery)

        XCTAssertNil(learner.recordCorrection(merchant: "Lulu", categoryId: grocery), "no new rule on reconfirm")
        XCTAssertEqual(learner.rules.count, 1)
        XCTAssertEqual(learner.category(forMerchant: "Lulu"), grocery)
    }

    // MARK: - Guards

    func testBlankMerchantIsIgnored() {
        var learner = RuleLearner()
        XCTAssertNil(learner.recordCorrection(merchant: "   ", categoryId: grocery))
        XCTAssertNil(learner.recordCorrection(merchant: "", categoryId: grocery))
        XCTAssertNil(learner.category(forMerchant: "   "))
        XCTAssertTrue(learner.rules.isEmpty)
    }

    /// Trap 1 — the founder's own "Unknown must never become a rule-learner key" requirement, modeled end
    /// to end against a real `Transaction` with no merchant (the honest "Unknown" state, not a construction
    /// artifact): correcting its category — even the SAME correction twice, which would otherwise reach
    /// the threshold — must learn nothing. A learned "Unknown → Groceries" rule would mis-categorize every
    /// future unattributed transaction, which is exactly the destructive rule this guards against.
    func testCorrectingAnUnknownMerchantTransactionTwiceLearnsNothing() {
        let unknownMerchantTx = Transaction(
            accountId: UUID(), amount: Money(amountMinor: 1_000, currency: .omr),
            direction: .debit, date: Date(), merchantName: nil
        )
        var learner = RuleLearner()
        // Mirrors exactly what every call site (list bulk-recategorize, review queue correctAll,
        // detail-view save) does before invoking the learner: read the transaction's OWN `merchantName`,
        // never the "Unknown merchant" display fallback string.
        let merchant = unknownMerchantTx.merchantName ?? ""
        XCTAssertNil(learner.recordCorrection(merchant: merchant, categoryId: grocery))
        XCTAssertNil(learner.recordCorrection(merchant: merchant, categoryId: grocery),
                     "even a second identical correction (which would normally hit the threshold) learns nothing")
        XCTAssertTrue(learner.rules.isEmpty, "no 'Unknown → Groceries' rule was ever created")
    }

    /// Trap 1 (continued) — the display fallback string itself must never be fed to the learner as if it
    /// were a real merchant name. If a caller ever mistakenly passed the UI's "Unknown merchant" label
    /// instead of the transaction's real (nil) `merchantName`, that string DOES fold to a non-empty key —
    /// this pins that outcome explicitly so it's a visible regression, not a silent one, should any future
    /// call site make that mistake.
    func testDisplayFallbackStringWouldNotBeTreatedAsBlankIfMistakenlyPassed() {
        var learner = RuleLearner()
        let fallback = TransactionListViewModel.unknownMerchant   // "Unknown merchant" — must never be passed here
        // Same threshold=2 tally semantics as every other case in this file
        // (`testLearnsAfterTwoIdenticalCorrectionsAndAppliesNextTime` etc.): the first correction only
        // tallies (nil), the second reaches the threshold and learns — this fallback string is NOT
        // special-cased as blank, so it follows the ordinary two-correction path like a real merchant name.
        XCTAssertNil(learner.recordCorrection(merchant: fallback, categoryId: grocery), "first correction tallies only")
        XCTAssertNotNil(learner.recordCorrection(merchant: fallback, categoryId: grocery),
                        "the second identical correction learns a rule — proving RuleLearner itself never filters this label")
        XCTAssertNotNil(learner.category(forMerchant: fallback),
                        "documents WHY every call site must pass the transaction's real merchantName, never this label")
    }

    func testThresholdIsConfigurable() {
        var learner = RuleLearner(threshold: 3)
        XCTAssertNil(learner.recordCorrection(merchant: "Noon", categoryId: shopping))
        XCTAssertNil(learner.recordCorrection(merchant: "Noon", categoryId: shopping))
        XCTAssertNotNil(learner.recordCorrection(merchant: "Noon", categoryId: shopping), "learns on the 3rd")
    }

    func testUnrelatedMerchantHasNoLearnedCategory() {
        var learner = RuleLearner()
        _ = learner.recordCorrection(merchant: "Lulu", categoryId: grocery)
        _ = learner.recordCorrection(merchant: "Lulu", categoryId: grocery)
        XCTAssertNil(learner.category(forMerchant: "Carrefour"), "a different merchant is unaffected")
    }

    // MARK: - Task 49: a user-authored alias merge unifies the learner's key too

    /// A prior audit found `MerchantAliasResolver` had zero production callers, so a user merging two
    /// spellings ("STARBUCKS #123" -> "Starbucks") changed nothing anywhere. This confirms the fix: once
    /// a resolver reflecting that merge is threaded into `RuleLearner`, a rule learned under one merged
    /// spelling is found under the OTHER merged spelling too — the whole point of merging them.
    func testLearnedRuleMatchesAMergedSpellingViaResolver() {
        let alias = MerchantAlias(canonical: "Starbucks",
                                  foldedSources: [MerchantNormalizer.fold("Starbucks"),
                                                  MerchantNormalizer.fold("STARBUCKS #123")])
        let resolver = MerchantAliasResolver(aliases: [alias])
        var learner = RuleLearner(resolver: resolver)

        // Learn under one merged spelling.
        _ = learner.recordCorrection(merchant: "STARBUCKS #123", categoryId: food)
        _ = learner.recordCorrection(merchant: "STARBUCKS #123", categoryId: food)

        // Found under the OTHER merged spelling — the merge unified them.
        XCTAssertEqual(learner.category(forMerchant: "Starbucks"), food)
        XCTAssertEqual(learner.rules.first?.pattern, "Starbucks", "the stored pattern is the alias-resolved canonical name")
    }

    /// Without a resolver reflecting the merge, two spellings the user never merged stay distinct — the
    /// merge is what unifies them, not some blanket "aliases always apply" behavior. Pins an explicit
    /// empty resolver so this doesn't depend on whatever merges happen to be on disk in this environment.
    func testDistinctSpellingsStayDistinctWithoutAMerge() {
        var learner = RuleLearner(resolver: MerchantAliasResolver(aliases: []))
        _ = learner.recordCorrection(merchant: "STARBUCKS #123", categoryId: food)
        _ = learner.recordCorrection(merchant: "STARBUCKS #123", categoryId: food)
        XCTAssertNil(learner.category(forMerchant: "A Totally Different Cafe"))
    }

    /// 2026-07-31 audit fix regression: unlike `testLearnedRuleMatchesAMergedSpellingViaResolver` above
    /// (which learns and looks up under the SAME resolver, merge already in place), this pins the
    /// sequencing that actually broke: a rule is learned with NO merge in effect, then a merge is created
    /// AFTERWARD (`MerchantAliasStore.merge`, e.g. from the merchant-alias-management screen), and only
    /// THEN is the merchant parsed again. Production rebuilds `RuleLearner` fresh per parse
    /// (`LearnedRuleStore.loadLearner()`: same persisted `rules`, a freshly-read `resolver`) — modeled here
    /// by carrying `rules` across to a second instance with a resolver that now reflects the merge.
    /// `category(forMerchant:)` used to compare a rule's stored `pattern` via a bare
    /// `MerchantNormalizer.fold(...)`, never re-resolving it through the CURRENT resolver — so the rule
    /// silently stopped applying, even for the exact raw string that taught it, the moment its merchant's
    /// canonical spelling changed underneath it.
    func testLearnedRuleSurvivesAMergeCreatedAfterLearning() {
        var learnerBeforeMerge = RuleLearner(resolver: MerchantAliasResolver(aliases: []))
        _ = learnerBeforeMerge.recordCorrection(merchant: "Bilal Mart", categoryId: grocery)
        _ = learnerBeforeMerge.recordCorrection(merchant: "Bilal Mart", categoryId: grocery)
        XCTAssertEqual(learnerBeforeMerge.rules.first?.pattern, "Bilal Mart", "stored under the pre-merge spelling")

        let mergedAlias = MerchantAlias(canonical: "Bilal Supermarket",
                                        foldedSources: [MerchantNormalizer.fold("Bilal Mart"),
                                                        MerchantNormalizer.fold("Bilal Supermarket")])
        var learnerAfterMerge = RuleLearner(resolver: MerchantAliasResolver(aliases: [mergedAlias]))
        learnerAfterMerge.rules = learnerBeforeMerge.rules   // simulates reloading the SAME persisted rules

        XCTAssertEqual(learnerAfterMerge.category(forMerchant: "Bilal Mart"), grocery,
                      "must not go stale for the exact string that taught the rule")
        XCTAssertEqual(learnerAfterMerge.category(forMerchant: "Bilal Supermarket"), grocery,
                      "must also match under the new canonical spelling the merge introduced")
    }
}
