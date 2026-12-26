// Task 49 (alias merge resolver) + Task 50 (auto-categorize-future plan) + Task 46 (logo resolver fallback).
import XCTest
@testable import Ghawazi

final class MerchantAliasAndAutoCategorizeTests: XCTestCase {

    // MARK: - Task 49 alias resolver

    func testAliasResolverFoldsAndMatches() {
        let alias = MerchantAlias(canonical: "My Cafe",
                                  foldedSources: [MerchantNormalizer.fold("My Cafe"),
                                                  MerchantNormalizer.fold("MY CAFE LLC")])
        let resolver = MerchantAliasResolver(aliases: [alias])
        XCTAssertEqual(resolver.canonical(for: "my cafe llc"), "My Cafe")
        XCTAssertEqual(resolver.canonical(for: "My  Cafe"), "My Cafe")
        XCTAssertNil(resolver.canonical(for: "Other Place"))
    }

    func testNewestAliasWinsForOverlappingSource() {
        let old = MerchantAlias(canonical: "Old", foldedSources: [MerchantNormalizer.fold("Shop")],
                                createdAt: Date(timeIntervalSince1970: 1))
        let new = MerchantAlias(canonical: "New", foldedSources: [MerchantNormalizer.fold("Shop")],
                                createdAt: Date(timeIntervalSince1970: 2))
        let resolver = MerchantAliasResolver(aliases: [old, new])
        XCTAssertEqual(resolver.canonical(for: "shop"), "New")
    }

    func testNormalizerAppliesAliasOverlay() {
        let alias = MerchantAlias(canonical: "Lulu Mega",
                                  foldedSources: [MerchantNormalizer.fold("Lulu Hypermarket")])
        let resolver = MerchantAliasResolver(aliases: [alias])
        let normalizer = MerchantNormalizer()
        // Base normalize → "Lulu Hypermarket"; alias overlay → "Lulu Mega".
        XCTAssertEqual(normalizer.normalize("LULU HYPERMARKET BARKA", applying: resolver), "Lulu Mega")
    }

    // MARK: - Task 50 auto-categorize-future plan

    private func tx(merchant: String?, category: UUID? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: 1, currency: .omr), direction: .debit,
                    date: Date(), merchantName: merchant, categoryId: category)
    }

    func testPlanNoopWhenToggleOff() {
        let edited = tx(merchant: "LULU")
        let plan = AutoCategorizeFuture().plan(for: edited, categoryId: UUID(), applyToFuture: false, allTransactions: [edited])
        XCTAssertEqual(plan, .noop)
    }

    func testPlanBackfillsOnlyUncategorizedSameMerchant() {
        let cat = UUID()
        let edited = tx(merchant: "LULU")
        let sameUncategorized = tx(merchant: "Lulu Hypermarket")
        let sameAlreadyCategorized = tx(merchant: "LULU", category: UUID())
        let otherMerchant = tx(merchant: "Carrefour")
        let all = [edited, sameUncategorized, sameAlreadyCategorized, otherMerchant]
        let plan = AutoCategorizeFuture().plan(for: edited, categoryId: cat, applyToFuture: true, allTransactions: all)
        XCTAssertTrue(plan.shouldLearnRule)
        XCTAssertEqual(plan.merchantKey, "Lulu Hypermarket")
        XCTAssertEqual(plan.backfillTransactionIds, [sameUncategorized.id])
    }

    func testPlanNoopWhenMerchantUnresolvable() {
        let edited = tx(merchant: nil)
        let plan = AutoCategorizeFuture().plan(for: edited, categoryId: UUID(), applyToFuture: true, allTransactions: [edited])
        XCTAssertEqual(plan, .noop)
    }

    /// Trap 6 — "Unknown" (nil/blank merchant) must never be treated as a merchant identity that OTHER
    /// unattributed transactions get swept into. Editing a REAL merchant's transaction must never
    /// back-fill an unrelated Unknown-merchant row, even though both are "uncategorized" — there is no
    /// merchant key an Unknown row could ever match on.
    func testPlanNeverBackfillsUnknownMerchantTransactions() {
        let cat = UUID()
        let edited = tx(merchant: "LULU")
        let sameRealMerchantUncategorized = tx(merchant: "Lulu Hypermarket")
        let unknownMerchantNil = tx(merchant: nil)
        let unknownMerchantBlank = tx(merchant: "   ")
        let all = [edited, sameRealMerchantUncategorized, unknownMerchantNil, unknownMerchantBlank]

        let plan = AutoCategorizeFuture().plan(for: edited, categoryId: cat, applyToFuture: true, allTransactions: all)
        XCTAssertEqual(plan.backfillTransactionIds, [sameRealMerchantUncategorized.id],
                       "only the same REAL merchant back-fills — the two Unknown rows are never swept in")
    }

    /// Task 49 — a user-authored alias merge unifies the back-fill too: two spellings the user explicitly
    /// merged are treated as the SAME merchant, not just spellings the built-in `MerchantNormalizer` table
    /// already recognized (that's `testPlanBackfillsOnlyUncategorizedSameMerchant`, above).
    func testPlanBackfillsAcrossUserMergedAlias() {
        let alias = MerchantAlias(canonical: "My Cafe",
                                  foldedSources: [MerchantNormalizer.fold("My Cafe"),
                                                  MerchantNormalizer.fold("MY CAFE LLC")])
        let resolver = MerchantAliasResolver(aliases: [alias])
        let cat = UUID()
        let edited = tx(merchant: "My Cafe")
        let mergedSpellingUncategorized = tx(merchant: "MY CAFE LLC")
        let unrelated = tx(merchant: "Other Place")
        let all = [edited, mergedSpellingUncategorized, unrelated]

        let plan = AutoCategorizeFuture(resolver: resolver)
            .plan(for: edited, categoryId: cat, applyToFuture: true, allTransactions: all)
        XCTAssertTrue(plan.shouldLearnRule)
        XCTAssertEqual(plan.merchantKey, "My Cafe")
        XCTAssertEqual(plan.backfillTransactionIds, [mergedSpellingUncategorized.id])
    }

    // MARK: - Task 46 logo resolver fallback

    func testLogoResolverFallsBackToMonogram() {
        let resolver = MerchantLogoResolver(manifest: nil, packDirectory: FileManager.default.temporaryDirectory)
        XCTAssertNil(resolver.logoURL(for: "Lulu Hypermarket"))
        XCTAssertEqual(MerchantLogoResolver.monogram(for: "Lulu Hypermarket"), "LH")
        XCTAssertEqual(MerchantLogoResolver.monogram(for: "Amazon"), "A")
        XCTAssertEqual(MerchantLogoResolver.monogram(for: ""), "#")
    }

    func testLogoSwatchIndexIsStableAndBounded() {
        let a = MerchantLogoResolver.swatchIndex(for: "Lulu Hypermarket")
        let b = MerchantLogoResolver.swatchIndex(for: "lulu  hypermarket")   // folds to same key
        XCTAssertEqual(a, b)
        XCTAssertTrue((0..<10).contains(a))
    }
}
