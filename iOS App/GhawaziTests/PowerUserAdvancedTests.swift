// Pure-logic tests for the Power-user / Advanced features (#108–#115).
import XCTest
@testable import Ghawazi

final class PowerUserAdvancedTests: XCTestCase {

    private func tx(
        merchant: String? = nil,
        amount: Int64 = 10_000,
        currency: Currency = .omr,
        direction: TransactionDirection = .debit,
        category: UUID? = nil,
        confidence: Confidence = .high,
        note: String? = nil,
        raw: String? = nil,
        date: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> Transaction {
        Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: amount, currency: currency),
            direction: direction,
            date: date,
            merchantName: merchant,
            categoryId: category,
            confidence: confidence,
            note: note,
            rawMessage: raw
        )
    }

    // MARK: - #115 Confidence thresholds

    func testDefaultThresholdsReproduceShippedBanding() {
        let t = ConfidenceThresholds.default
        XCTAssertEqual(t.level(forScore: 0.9), .high)
        XCTAssertEqual(t.level(forScore: 0.8), .high)
        XCTAssertEqual(t.level(forScore: 0.6), .medium)
        XCTAssertEqual(t.level(forScore: 0.5), .medium)
        XCTAssertEqual(t.level(forScore: 0.4), .low)
    }

    func testThresholdsClampAndEnforceMinimumGap() {
        // Inverted input: reviewBelow pushed below trustAbove by at least minGap.
        let t = ConfidenceThresholds(trustAbove: 0.5, reviewBelow: 0.9)
        XCTAssertGreaterThan(t.trustAbove, t.reviewBelow)
        XCTAssertGreaterThanOrEqual(t.trustAbove - t.reviewBelow, ConfidenceThresholds.minGap - 1e-9)
    }

    func testThresholdsRespectGlobalBounds() {
        let t = ConfidenceThresholds(trustAbove: 5, reviewBelow: -3)
        XCTAssertLessThanOrEqual(t.trustAbove, ConfidenceThresholds.upperBound)
        XCTAssertGreaterThanOrEqual(t.reviewBelow, ConfidenceThresholds.lowerBound)
    }

    func testStricterThresholdsRouteMoreToReview() {
        let strict = ConfidenceThresholds(trustAbove: 0.9, reviewBelow: 0.85)
        // A 0.8 score is high under default banding, low under strict.
        XCTAssertEqual(ConfidenceThresholds.default.level(forScore: 0.8), .high)
        XCTAssertEqual(strict.level(forScore: 0.8), .low)
        XCTAssertTrue(strict.routesToReview(Confidence(level: .high, score: 0.8)))
    }

    func testRebandKeepsScoreChangesLevel() {
        let strict = ConfidenceThresholds(trustAbove: 0.9, reviewBelow: 0.85)
        let rebanded = strict.reband(Confidence(level: .high, score: 0.8))
        XCTAssertEqual(rebanded.score, 0.8, accuracy: 1e-9)
        XCTAssertEqual(rebanded.level, .low)
    }

    // MARK: - #111 Merchant direction override

    func testDirectionResolverForcesOverride() {
        let overrides = [MerchantDirectionOverride(merchant: "Government Salary", direction: .credit)]
        let resolver = MerchantDirectionResolver(overrides: overrides)
        XCTAssertEqual(resolver.direction(forMerchant: "government salary"), .credit)   // fold-insensitive
        XCTAssertNil(resolver.direction(forMerchant: "Carrefour"))
        XCTAssertNil(resolver.direction(forMerchant: nil))
    }

    func testDirectionResolverFlipsParseResultPreservingConfidence() {
        let resolver = MerchantDirectionResolver(overrides: [
            MerchantDirectionOverride(merchant: "Refund Co", direction: .credit)
        ])
        let result = ParseResult(
            rawMessage: "x", importSource: .manual,
            amount: ParsedField(value: try! Money(decimalString: "5.000", currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: Confidence(level: .high, score: 0.95)),
            date: ParsedField(value: Date(), confidence: .high),
            merchant: ParsedField(value: "Refund Co", confidence: .high)
        )
        let applied = resolver.apply(to: result)
        XCTAssertEqual(applied.direction.value, .credit)
        XCTAssertEqual(applied.direction.confidence.score, 0.95, accuracy: 1e-9)  // confidence preserved
        XCTAssertEqual(applied.amount.value?.amountMinor, 5_000)                  // amount untouched
    }

    func testDirectionResolverNoOpWhenAlreadyCorrect() {
        let resolver = MerchantDirectionResolver(overrides: [
            MerchantDirectionOverride(merchant: "Shop", direction: .debit)
        ])
        let result = ParseResult(
            rawMessage: "x", importSource: .manual,
            amount: ParsedField(value: try! Money(decimalString: "1.000", currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(), confidence: .high),
            merchant: ParsedField(value: "Shop", confidence: .high)
        )
        XCTAssertEqual(resolver.apply(to: result), result)
    }

    // MARK: - #110 Bulk rule-to-history

    func testBulkCategoryChangesOnlyTouchesMismatches() {
        let target = UUID()
        let txns = [
            tx(merchant: "Carrefour", category: nil),
            tx(merchant: "carrefour", category: target),   // already target → skipped
            tx(merchant: "Other", category: nil),          // different merchant → skipped
        ]
        let changes = BulkRuleApplicator().categoryChanges(merchant: "Carrefour", categoryId: target, in: txns)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.after.categoryId, target)
        XCTAssertEqual(changes.first?.before.merchantName, "Carrefour")
    }

    func testBulkDirectionChangesFlipPreservingIdentity() {
        let txns = [tx(merchant: "Salary", direction: .debit)]
        let changes = BulkRuleApplicator().directionChanges(merchant: "Salary", direction: .credit, in: txns)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.after.direction, .credit)
        XCTAssertEqual(changes.first?.after.id, txns[0].id)            // identity preserved
        XCTAssertEqual(changes.first?.after.createdAt, txns[0].createdAt)
        XCTAssertEqual(changes.first?.after.amount, txns[0].amount)
    }

    func testBulkRuleEntryPointIgnoresSenderToAccount() {
        let rule = Rule(type: .senderToAccount, pattern: "BankMuscat", accountId: UUID())
        XCTAssertTrue(BulkRuleApplicator().changes(for: rule, in: [tx(merchant: "x")]).isEmpty)
    }

    func testBulkRuleEntryPointAppliesMerchantToCategory() {
        let cat = UUID()
        let rule = Rule.learnedMerchantToCategory(merchant: "Spar", categoryId: cat)
        let changes = BulkRuleApplicator().changes(for: rule, in: [tx(merchant: "SPAR", category: nil)])
        XCTAssertEqual(changes.first?.after.categoryId, cat)
    }

    // MARK: - #109 Smart filters

    func testSmartFilterAndCombinesPredicates() {
        let cat = UUID()
        let filter = SmartFilter(
            name: "Dining > 10",
            direction: .debit,
            categoryId: cat,
            minAmountMinor: 10_000,
            amountCurrency: .omr
        )
        XCTAssertTrue(filter.matches(tx(merchant: "Cafe", amount: 12_000, direction: .debit, category: cat)))
        XCTAssertFalse(filter.matches(tx(amount: 12_000, direction: .credit, category: cat)))   // wrong direction
        XCTAssertFalse(filter.matches(tx(amount: 9_000, direction: .debit, category: cat)))     // below min
        XCTAssertFalse(filter.matches(tx(amount: 12_000, direction: .debit, category: UUID()))) // wrong category
    }

    func testSmartFilterAmountBoundIgnoresOtherCurrencies() {
        let filter = SmartFilter(name: "OMR over 5", minAmountMinor: 5_000, amountCurrency: .omr)
        XCTAssertFalse(filter.matches(tx(amount: 100_000, currency: .usd)))   // different currency → excluded
        XCTAssertTrue(filter.matches(tx(amount: 6_000, currency: .omr)))
    }

    func testSmartFilterUncategorizedOnly() {
        let filter = SmartFilter(name: "Needs category", uncategorizedOnly: true)
        XCTAssertTrue(filter.matches(tx(category: nil)))
        XCTAssertFalse(filter.matches(tx(category: UUID())))
    }

    func testSmartFilterConfidenceCeiling() {
        let filter = SmartFilter(name: "Review", maxConfidenceLevel: .medium)
        XCTAssertTrue(filter.matches(tx(confidence: .low)))
        XCTAssertTrue(filter.matches(tx(confidence: .medium)))
        XCTAssertFalse(filter.matches(tx(confidence: .high)))
    }

    func testSmartFilterTextSearchFoldsAndScansMerchantAndNote() {
        let filter = SmartFilter(name: "find", searchText: "café")
        XCTAssertTrue(filter.matches(tx(merchant: "CAFE Latte")))           // fold case + diacritic
        XCTAssertTrue(filter.matches(tx(merchant: "x", note: "nice cafe")))  // also scans note
        XCTAssertFalse(filter.matches(tx(merchant: "Bakery", note: "bread")))
    }

    // MARK: - #113 Field-mapping presets

    func testPresetValidationRequiresAmountAndValidRegex() {
        XCTAssertEqual(FieldMappingPreset(name: "p", amountPattern: "").validate(), .emptyAmountPattern)
        XCTAssertEqual(
            FieldMappingPreset(name: "p", amountPattern: "([\\d.]+)", balancePattern: "([invalid").validate(),
            .invalidRegex(field: "balance")
        )
        XCTAssertNil(FieldMappingPreset(name: "p", amountPattern: "([\\d.]+)").validate())
    }

    func testPresetMakesTemplateAndExtracts() {
        let preset = FieldMappingPreset(
            name: "Test bank",
            amountPattern: #"debited\D{0,10}?([\d,]+\.\d{1,3})"#,
            debitKeyword: "debited",
            defaultDirection: .debit
        )
        let template = preset.makeTemplate()
        XCTAssertNotNil(template)
        // A realistic bank SMS carries a date; the deterministic engine requires one to produce a result.
        let result = preset.testExtract(on: "Your account was debited OMR 6.432 on 01/06/2026")
        XCTAssertEqual(result?.amount.value?.amountMinor, 6_432)              // OMR 3-decimal
        XCTAssertEqual(result?.direction.value, .debit)
    }

    func testPresetStoreProducesTemplates() {
        let defaults = UserDefaults(suiteName: "preset.test.\(UUID().uuidString)")!
        defaults.set(
            try! JSONEncoder().encode([
                FieldMappingPreset(name: "ok", amountPattern: "([\\d,]+\\.\\d{1,3})"),
                FieldMappingPreset(name: "bad", amountPattern: "")   // invalid → dropped
            ]),
            forKey: FieldMappingPresetStore.storageKey
        )
        XCTAssertEqual(FieldMappingPresetStore.templates(defaults: defaults).count, 1)
    }

    // MARK: - #114 Regex sandbox

    func testRegexSandboxTalliesMatchesAndConfidence() {
        let template = CustomTemplate(
            name: "t",
            amountPattern: #"debited\D{0,10}?([\d,]+\.\d{1,3})"#,
            debitKeyword: "debited",
            defaultDirection: .debit
        )
        let corpus = [
            "Your account was debited OMR 5.000 on 01/06/2026 12:00",
            "Your account was debited OMR 9.500 on 02/06/2026 13:00",
            "This is just a promo message, win a prize!"
        ]
        let run = RegexSandbox().run(template: template, over: corpus)
        XCTAssertEqual(run.summary.total, 3)
        XCTAssertEqual(run.summary.matched, 2)
        XCTAssertEqual(run.matches.count, 2)
        XCTAssertEqual(run.summary.matchRate, 2.0 / 3.0, accuracy: 1e-9)
    }

    func testRegexSandboxCorpusDropsManualAndEmpty() {
        let txns = [
            tx(raw: "msg one"),
            tx(raw: nil),         // manual entry → excluded
            tx(raw: "   "),       // blank → excluded
        ]
        XCTAssertEqual(RegexSandbox().corpus(from: txns), ["msg one"])
    }

    func testRegexSandboxRespectsLimit() {
        let template = CustomTemplate(name: "t", amountPattern: "([\\d,]+\\.\\d{1,3})")
        let corpus = Array(repeating: "OMR 1.000", count: 10)
        XCTAssertEqual(RegexSandbox().run(template: template, over: corpus, limit: 3).summary.total, 3)
    }

    // MARK: - #112 Transaction-landed event

    func testLandedEventCarriesMinorUnitsAndDecimalString() {
        let event = TransactionLandedEvent(transaction: tx(amount: 1_250, currency: .omr, direction: .debit))
        XCTAssertEqual(event.amountMinor, 1_250)
        XCTAssertEqual(event.currencyCode, "OMR")
        XCTAssertEqual(event.amountDecimalString, "1.250")   // OMR 3-decimal presentation
        XCTAssertEqual(event.direction, .debit)
    }

    func testLandedEventEmitRespectsEnabledFlagAndRing() {
        let defaults = UserDefaults(suiteName: "landed.test.\(UUID().uuidString)")!
        // Disabled → no-op.
        TransactionLandedEventStore.emit(transaction: tx(), defaults: defaults)
        XCTAssertTrue(TransactionLandedEventStore.load(defaults: defaults).isEmpty)
        // Enabled → records, newest first, ring-capped.
        defaults.set(true, forKey: TransactionLandedEventStore.enabledKey)
        for i in 0..<(TransactionLandedEventStore.ringSize + 5) {
            TransactionLandedEventStore.emit(transaction: tx(amount: Int64(i + 1)), defaults: defaults)
        }
        let events = TransactionLandedEventStore.load(defaults: defaults)
        XCTAssertEqual(events.count, TransactionLandedEventStore.ringSize)
        XCTAssertEqual(events.first?.amountMinor, Int64(TransactionLandedEventStore.ringSize + 5))
    }

    // MARK: - Store round-trips (#109/#111)

    @MainActor
    func testSmartFilterStoreRoundTrip() {
        let defaults = UserDefaults(suiteName: "sf.test.\(UUID().uuidString)")!
        let store = SmartFilterStore(defaults: defaults)
        let filter = SmartFilter(name: "f", direction: .credit)
        store.save(filter)
        XCTAssertEqual(SmartFilterStore.load(defaults: defaults).first?.name, "f")
        store.remove(filter)
        XCTAssertTrue(SmartFilterStore.load(defaults: defaults).isEmpty)
    }

    @MainActor
    func testDirectionOverrideStoreDedupesByMerchantKey() {
        let defaults = UserDefaults(suiteName: "do.test.\(UUID().uuidString)")!
        let store = MerchantDirectionOverrideStore(defaults: defaults)
        store.set(merchant: "Salary", direction: .debit)
        store.set(merchant: "salary", direction: .credit)   // same folded key → replaces
        XCTAssertEqual(store.overrides.count, 1)
        XCTAssertEqual(store.overrides.first?.direction, .credit)
    }
}
