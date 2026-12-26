// v0.7.0-alpha — AI availability + client interface.
// Done-when: with AI off/unavailable, the deterministic pipeline is unchanged.
//
// AI is premium-only and entirely optional. These tests pin down the availability model, the two
// concrete clients, and — as a regression guard — that the regex-only ParsingEngine produces the
// same result with no AI in the picture (the engine has no AIClient dependency at v0.7.0).
import XCTest
import SwiftData
@testable import Ghawazi
#if canImport(FoundationModels)
import FoundationModels
#endif

final class AIClientTests: XCTestCase {

    // MARK: - AIAvailability semantics

    func testAvailabilityIsAvailableOnlyWhenAvailable() {
        XCTAssertTrue(AIAvailability.available.isAvailable)
        XCTAssertNil(AIAvailability.available.unavailableReason)

        for reason in AIUnavailableReason.allCases {
            let a = AIAvailability.unavailable(reason)
            XCTAssertFalse(a.isAvailable)
            XCTAssertEqual(a.unavailableReason, reason)
        }
    }

    func testAvailabilityEquatable() {
        XCTAssertEqual(AIAvailability.available, .available)
        XCTAssertEqual(AIAvailability.unavailable(.requiresPremium), .unavailable(.requiresPremium))
        XCTAssertNotEqual(AIAvailability.unavailable(.requiresPremium), .unavailable(.disabledByUser))
        XCTAssertNotEqual(AIAvailability.available, .unavailable(.modelNotReady))
    }

    // MARK: - UnavailableAIClient is the AI-off default

    func testUnavailableClientDefaultsToRequiresPremium() {
        let client = UnavailableAIClient()
        XCTAssertFalse(client.isAvailable)
        XCTAssertEqual(client.availability, .unavailable(.requiresPremium))
    }

    func testUnavailableClientReportsGivenReason() {
        let client = UnavailableAIClient(reason: .deviceUnsupported)
        XCTAssertFalse(client.isAvailable)
        XCTAssertEqual(client.availability.unavailableReason, .deviceUnsupported)
    }

    // MARK: - OnDeviceAIClient availability resolution

    func testInjectedAvailabilityIsReportedVerbatim() {
        XCTAssertTrue(OnDeviceAIClient(availability: .available).isAvailable)
        XCTAssertEqual(
            OnDeviceAIClient(availability: .unavailable(.modelNotReady)).availability,
            .unavailable(.modelNotReady)
        )
    }

    func testResolveUserToggleThenDeviceCapability() {
        XCTAssertEqual(
            OnDeviceAIClient.resolve(userEnabled: false, deviceCapable: .available),
            .unavailable(.disabledByUser)
        )
        XCTAssertEqual(
            OnDeviceAIClient.resolve(userEnabled: true, deviceCapable: .unsupported),
            .unavailable(.deviceUnsupported)
        )
    }

    /// FIX-1 (audit): the third, previously-unreachable state — the model exists and is supported but is
    /// still downloading/warming up — must map onto the EXISTING `.modelNotReady` reason, not be lumped
    /// in with "unsupported".
    func testResolveModelNotReadyIsDistinctFromUnsupported() {
        XCTAssertEqual(
            OnDeviceAIClient.resolve(userEnabled: true, deviceCapable: .notReady),
            .unavailable(.modelNotReady)
        )
    }

    func testResolveAvailableWhenEnabledAndCapable() {
        XCTAssertEqual(
            OnDeviceAIClient.resolve(userEnabled: true, deviceCapable: .available),
            .available
        )
        XCTAssertTrue(
            OnDeviceAIClient.system(userEnabled: true, deviceCapable: .available).isAvailable
        )
    }

    func testSystemFactoryDefaultsUserEnabledOn() {
        // With the default toggle (on) and an explicitly capable device, AI is available.
        XCTAssertTrue(OnDeviceAIClient.system(deviceCapable: .available).isAvailable)
    }

    // MARK: - FIX-1: the real capability probe replaces the OS-version-only floor

    /// `SystemLanguageModel.Availability` -> `OnDeviceModelCapability`, tested directly by constructing
    /// each SDK case — no device/simulator needs to actually be in that state.
    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    func testCapabilityMappingAvailable() {
        XCTAssertEqual(OnDeviceModelCapabilityMapping.map(.available), .available)
    }

    @available(iOS 26.0, *)
    func testCapabilityMappingModelNotReady() {
        XCTAssertEqual(OnDeviceModelCapabilityMapping.map(.unavailable(.modelNotReady)), .notReady)
    }

    @available(iOS 26.0, *)
    func testCapabilityMappingDeviceNotEligibleIsUnsupported() {
        XCTAssertEqual(OnDeviceModelCapabilityMapping.map(.unavailable(.deviceNotEligible)), .unsupported)
    }

    @available(iOS 26.0, *)
    func testCapabilityMappingAppleIntelligenceNotEnabledIsUnsupported() {
        XCTAssertEqual(OnDeviceModelCapabilityMapping.map(.unavailable(.appleIntelligenceNotEnabled)), .unsupported)
    }
    #endif

    /// Off-SDK (or below the OS floor), the live probe must degrade to `.unsupported` rather than
    /// crashing or guessing "available" — mirrors `deviceMeetsOSFloor`'s own graceful degradation.
    func testCapabilityProbeIsSafeWithoutCrashing() {
        // Not asserting a specific value (it is environment-dependent — CI/simulator Apple Intelligence
        // state varies) — only that the probe always resolves to a valid case, never traps.
        let capability = OnDeviceModelCapabilityProbe.current()
        XCTAssertTrue([.available, .notReady, .unsupported].contains(capability))
    }

    // MARK: - Done-when: deterministic pipeline is unchanged when AI is off

    /// The free-tier path must run identically with AI unavailable. The ParsingEngine has no AIClient
    /// dependency at v0.7.0, so this guards that introducing the AI surface did not alter parsing:
    /// a Bank Muscat fixture still parses to the expected fields while the default client is AI-off.
    func testDeterministicParseUnchangedWhileAIUnavailable() async throws {
        let aiOff = UnavailableAIClient()
        XCTAssertFalse(aiOff.isAvailable, "the default client must be AI-off")

        let engine = ParsingEngine(templates: [BankMuscatTemplate()])
        let debit = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "debit" })

        let result = try await engine.parse(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        let unwrapped = try XCTUnwrap(result, "deterministic engine must still parse without any AI")

        XCTAssertEqual(unwrapped.bankId, "bank-muscat")
        XCTAssertEqual(unwrapped.direction.value?.rawValue, debit.expect.direction)
        XCTAssertEqual(unwrapped.amount.value?.amountMinor, debit.expect.amountMinor)
        XCTAssertEqual(unwrapped.amount.value?.currency.code, debit.expect.currency)
        XCTAssertEqual(unwrapped.overallConfidence.level, .high)
    }
}

// MARK: - v0.7.1 — Categorization assist
//
// Done-when: with AI on, low-confidence (here: absent) categories improve; with AI off, no change.
// There is no deterministic auto-categorizer yet (categories are nil until assigned), so "improve"
// means: the optional AI step fills the otherwise-empty category — and only that; extraction fields
// and the deterministic/free-tier path are untouched.
final class CategorizationAssistTests: XCTestCase {

    // MARK: - Test doubles

    /// An AI client that reports availability and returns a fixed suggestion (ignoring inputs), so a
    /// test can pin exactly what the optional step does.
    private struct StubAIClient: AIClient {
        let availability: AIAvailability
        let suggestion: CategorySuggestion?
        init(availability: AIAvailability = .available, suggestion: CategorySuggestion?) {
            self.availability = availability
            self.suggestion = suggestion
        }
        func suggestCategory(for result: ParseResult, from categories: [Ghawazi.Category]) async -> CategorySuggestion? {
            suggestion
        }
    }

    /// A template that always returns a high-confidence debit transaction, optionally pre-carrying a
    /// category (to prove AI does not override a confident one). Mirrors the minimal-conformance
    /// pattern used elsewhere in the parsing tests.
    private struct TxTemplate: BankTemplate {
        let bankId = "bank-muscat"
        let displayName = "Bank Muscat"
        let senderIds = ["BankMuscat"]
        var presetCategory: ParsedField<UUID>? = nil

        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
            let base = ParseResult(
                rawMessage: rawMessage,
                senderId: senderId,
                bankId: bankId,
                importSource: source,
                amount: ParsedField(value: Money(amountMinor: 25_500, currency: .omr), confidence: .high),
                direction: ParsedField(value: .debit, confidence: .high),
                date: ParsedField(value: Date(timeIntervalSince1970: 0), confidence: .high)
            )
            return presetCategory.map(base.withCategory) ?? base
        }
    }

    private func parseOne(_ engine: ParsingEngine) async throws -> ParseResult {
        let parsed = try await engine.parse(rawMessage: "x", senderId: "BankMuscat", source: .shortcutsSMS)
        return try XCTUnwrap(parsed)
    }

    // MARK: - The AIClient surface default is no-op

    /// A conformer that reports availability and overrides nothing — the protocol-default surface.
    /// (`OnDeviceAIClient` is deliberately NOT used here any more: it now implements `suggestCategory`
    /// for real, so an available one would reach FoundationModels from a unit test.)
    private struct BareAIClient: AIClient {
        var availability: AIAvailability = .available
    }

    func testSuggestCategoryDefaultIsNil() async {
        let result = TxTemplate().extract(rawMessage: "x", senderId: "BankMuscat", source: .shortcutsSMS)!
        let fromUnavailable = await UnavailableAIClient().suggestCategory(for: result, from: SampleData.categories)
        let fromAvailableNoOverride = await BareAIClient()
            .suggestCategory(for: result, from: SampleData.categories)
        XCTAssertNil(fromUnavailable, "default suggestCategory must return nil")
        XCTAssertNil(fromAvailableNoOverride, "an available client that doesn't override stays a no-op")
    }

    /// An on-device client that reports unavailable must not attempt any generation, whatever the device
    /// supports — the gate is checked before `OnDeviceCategorySuggester` is ever reached.
    func testOnDeviceSuggestCategoryIsNilWhenUnavailable() async {
        let result = TxTemplate().extract(rawMessage: "x", senderId: "BankMuscat", source: .shortcutsSMS)!
        let client = OnDeviceAIClient(availability: .unavailable(.disabledByUser))
        let suggestion = await client.suggestCategory(for: result, from: SampleData.categories)
        XCTAssertNil(suggestion)
    }

    // MARK: - Engine: AI on improves, AI off unchanged

    func testEngineAttachesCategoryWhenAIAvailable() async throws {
        let suggestion = CategorySuggestion(categoryId: SampleData.catGroceryId,
                                            confidence: Confidence(level: .medium, score: 0.7))
        let engine = ParsingEngine(templates: [TxTemplate()],
                                   aiClient: StubAIClient(suggestion: suggestion),
                                   categories: SampleData.categories)
        let r = try await parseOne(engine)

        XCTAssertEqual(r.category.value, SampleData.catGroceryId, "AI fills the empty category")
        XCTAssertEqual(r.category.confidence.level, .medium)
        // Extraction is untouched — categorization runs after, and only on the category field.
        XCTAssertEqual(r.amount.value?.amountMinor, 25_500)
        XCTAssertEqual(r.direction.value, .debit)
        XCTAssertEqual(r.overallConfidence.level, .high)
    }

    func testEngineLeavesCategoryUnsetWhenAIOff() async throws {
        let engine = ParsingEngine(templates: [TxTemplate()])  // default UnavailableAIClient → AI off
        let r = try await parseOne(engine)
        XCTAssertNil(r.category.value, "free-tier path stays uncategorized, exactly as before")
        XCTAssertEqual(r.category.confidence.level, .low)
    }

    func testEngineLeavesCategoryUnsetWhenAIYieldsNoSuggestion() async throws {
        let engine = ParsingEngine(templates: [TxTemplate()],
                                   aiClient: StubAIClient(suggestion: nil),
                                   categories: SampleData.categories)
        let r = try await parseOne(engine)
        XCTAssertNil(r.category.value, "available AI with no suggestion changes nothing")
    }

    func testEngineDoesNotOverrideAConfidentCategory() async throws {
        // Template already assigned a confident category; AI would suggest a different one.
        let preset = ParsedField(value: SampleData.catSalaryId, confidence: .high)
        let aiSuggestion = CategorySuggestion(categoryId: SampleData.catGroceryId, confidence: .high)
        let engine = ParsingEngine(templates: [TxTemplate(presetCategory: preset)],
                                   aiClient: StubAIClient(suggestion: aiSuggestion),
                                   categories: SampleData.categories)
        let r = try await parseOne(engine)
        XCTAssertEqual(r.category.value, SampleData.catSalaryId,
                       "AI is advisory — it must not override an already-confident category")
    }

    // MARK: - The suggestion reaches the stored transaction (end-to-end through ingestion)

    private func makeStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return TransactionStore(modelContainer: try ModelContainer(for: schema, configurations: config))
    }

    func testAISuggestedCategoryReachesStoredTransaction() async throws {
        let store = try makeStore()
        let engine = ParsingEngine(
            templates: [TxTemplate()],
            aiClient: StubAIClient(suggestion: CategorySuggestion(categoryId: SampleData.catGroceryId, confidence: .high)),
            categories: SampleData.categories
        )
        let service = IngestionService(parser: engine, repository: store, resolveAccountId: { _ in UUID() })

        let outcome = try await service.ingest(rawMessage: "Bank Muscat: debited OMR 25.500", senderId: "BankMuscat")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.categoryId, SampleData.catGroceryId, "the AI category is persisted on the transaction")
    }

    func testWithoutAITransactionStaysUncategorized() async throws {
        let store = try makeStore()
        let engine = ParsingEngine(templates: [TxTemplate()])  // AI off
        let service = IngestionService(parser: engine, repository: store, resolveAccountId: { _ in UUID() })

        let outcome = try await service.ingest(rawMessage: "Bank Muscat: debited OMR 25.500", senderId: "BankMuscat")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertNil(tx.categoryId, "with AI off, the stored transaction is uncategorized as before")
    }
}

// MARK: - v0.7.2 — Extraction validation
//
// Done-when: AI never silently overrides; disagreements lower confidence → review.
// The AI verdict is value-free: the engine maps it to confidence changes only, so the extracted
// amount/direction/date are preserved while a disagreement drops the parse to the review queue.
final class ExtractionValidationTests: XCTestCase {

    // MARK: - Test doubles

    /// Reports availability and returns a fixed validation verdict (ignoring input). `suggestCategory`
    /// uses the no-op default, so categorization is out of the way for these tests.
    private struct ValidatingAIClient: AIClient {
        let availability: AIAvailability = .available
        let verdict: ExtractionValidation?
        func validateExtraction(_ result: ParseResult) async -> ExtractionValidation? { verdict }
    }

    /// A template that returns a debit transaction with a configurable amount confidence (so a
    /// confirmation has a not-yet-high field to raise). Direction/date are always high.
    private struct FixedTemplate: BankTemplate {
        let bankId = "bank-muscat"
        let displayName = "Bank Muscat"
        let senderIds = ["BankMuscat"]
        var amountConfidence: Confidence = .high

        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
            ParseResult(
                rawMessage: rawMessage,
                senderId: senderId,
                bankId: bankId,
                importSource: source,
                amount: ParsedField(value: Money(amountMinor: 25_500, currency: .omr), confidence: amountConfidence),
                direction: ParsedField(value: .debit, confidence: .high),
                date: ParsedField(value: Date(timeIntervalSince1970: 0), confidence: .high)
            )
        }
    }

    private func parseOne(_ engine: ParsingEngine) async throws -> ParseResult {
        let parsed = try await engine.parse(rawMessage: "x", senderId: "BankMuscat", source: .shortcutsSMS)
        return try XCTUnwrap(parsed)
    }

    // MARK: - Disagreement lowers confidence (→ review) and never overrides the value

    func testDisagreementLowersConfidenceButKeepsValue() async throws {
        let engine = ParsingEngine(
            templates: [FixedTemplate()],
            aiClient: ValidatingAIClient(verdict: ExtractionValidation(disagreements: [.amount]))
        )
        let r = try await parseOne(engine)

        XCTAssertEqual(r.amount.value?.amountMinor, 25_500, "AI must NOT overwrite the extracted value")
        XCTAssertEqual(r.amount.confidence.level, .low, "disagreed field's confidence is lowered")
        XCTAssertEqual(r.overallConfidence.level, .low, "→ overall drops to low so it routes to review")
        XCTAssertEqual(r.direction.confidence.level, .high, "fields AI didn't dispute are untouched")
        XCTAssertEqual(r.date.confidence.level, .high)
    }

    // MARK: - Confirmation raises a not-yet-high field; value untouched

    func testConfirmationRaisesMediumFieldToHigh() async throws {
        let template = FixedTemplate(amountConfidence: Confidence(level: .medium, score: 0.6))
        let engine = ParsingEngine(
            templates: [template],
            aiClient: ValidatingAIClient(verdict: ExtractionValidation(confirmations: [.amount]))
        )
        let r = try await parseOne(engine)

        XCTAssertEqual(r.amount.value?.amountMinor, 25_500, "value preserved on confirmation too")
        XCTAssertEqual(r.amount.confidence.level, .high, "AI confirmation raises a not-yet-high field")
        XCTAssertEqual(r.overallConfidence.level, .high)
    }

    // MARK: - A field in both is treated as a disagreement (safety first)

    func testDisagreementWinsOverConfirmation() async throws {
        let engine = ParsingEngine(
            templates: [FixedTemplate()],
            aiClient: ValidatingAIClient(verdict: ExtractionValidation(disagreements: [.amount], confirmations: [.amount]))
        )
        let r = try await parseOne(engine)
        XCTAssertEqual(r.amount.confidence.level, .low, "disagreement must win")
        XCTAssertEqual(r.amount.value?.amountMinor, 25_500)
    }

    // MARK: - No change when AI is off / has no opinion

    func testNoChangeWhenAIOff() async throws {
        let engine = ParsingEngine(templates: [FixedTemplate(amountConfidence: Confidence(level: .medium, score: 0.6))])
        let r = try await parseOne(engine)
        XCTAssertEqual(r.amount.confidence.level, .medium, "free-tier path keeps regex confidence")
    }

    func testNoChangeForEmptyOrNilVerdict() async throws {
        let empty = ParsingEngine(templates: [FixedTemplate()],
                                  aiClient: ValidatingAIClient(verdict: ExtractionValidation()))
        let none = ParsingEngine(templates: [FixedTemplate()],
                                 aiClient: ValidatingAIClient(verdict: nil))
        let r1 = try await parseOne(empty)
        let r2 = try await parseOne(none)
        XCTAssertEqual(r1.overallConfidence.level, .high)
        XCTAssertEqual(r2.overallConfidence.level, .high)
    }

    // MARK: - The default surface is a no-op

    func testValidateExtractionDefaultIsNil() async {
        let result = FixedTemplate().extract(rawMessage: "x", senderId: "BankMuscat", source: .shortcutsSMS)!
        let a = await UnavailableAIClient().validateExtraction(result)
        let b = await OnDeviceAIClient(availability: .available).validateExtraction(result)
        XCTAssertNil(a)
        XCTAssertNil(b)
    }

    // MARK: - End-to-end: a disagreement routes the stored transaction to review

    func testDisagreementRoutesStoredTransactionToReview() async throws {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let store = TransactionStore(modelContainer: try ModelContainer(for: schema, configurations: config))

        let engine = ParsingEngine(
            templates: [FixedTemplate()],   // would otherwise parse high-confidence and store quietly
            aiClient: ValidatingAIClient(verdict: ExtractionValidation(disagreements: [.date]))
        )
        let service = IngestionService(parser: engine, repository: store, resolveAccountId: { _ in UUID() })

        let outcome = try await service.ingest(rawMessage: "Bank Muscat: debited OMR 25.500", senderId: "BankMuscat")

        guard case .storedForReview(let tx, let review) = outcome else {
            return XCTFail("AI disagreement should drop confidence and route to review, got \(outcome)")
        }
        XCTAssertEqual(tx.confidence.level, .low)
        XCTAssertEqual(tx.amount.amountMinor, 25_500, "the extracted value is preserved through review routing")
        XCTAssertEqual(review.transactionId, tx.id)
    }
}

// MARK: - v0.7.3 — Parsing modes
//
// Done-when: mode selection changes which AI steps run. A single client offers BOTH a validation
// verdict and a category suggestion, so each mode is identified by which effects appear:
//   .fast            → neither (amount stays high, category stays nil)
//   .balanced        → categorization only (category set, amount unchanged)
//   .maximumAccuracy → both (validation lowers amount confidence, category set)
final class ParsingModeTests: XCTestCase {

    /// Available client that offers a validation verdict *and* a category suggestion.
    private struct FullAIClient: AIClient {
        let availability: AIAvailability = .available
        let verdict: ExtractionValidation?
        let suggestion: CategorySuggestion?
        func validateExtraction(_ result: ParseResult) async -> ExtractionValidation? { verdict }
        func suggestCategory(for result: ParseResult, from categories: [Ghawazi.Category]) async -> CategorySuggestion? {
            suggestion
        }
    }

    private struct HighTemplate: BankTemplate {
        let bankId = "bank-muscat"
        let displayName = "Bank Muscat"
        let senderIds = ["BankMuscat"]
        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
            ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: ParsedField(value: Money(amountMinor: 25_500, currency: .omr), confidence: .high),
                direction: ParsedField(value: .debit, confidence: .high),
                date: ParsedField(value: Date(timeIntervalSince1970: 0), confidence: .high)
            )
        }
    }

    private func engine(mode: ParsingMode) -> ParsingEngine {
        ParsingEngine(
            templates: [HighTemplate()],
            aiClient: FullAIClient(
                verdict: ExtractionValidation(disagreements: [.amount]),
                suggestion: CategorySuggestion(categoryId: SampleData.catGroceryId, confidence: .high)
            ),
            categories: SampleData.categories,
            mode: mode
        )
    }

    private func parse(_ mode: ParsingMode) async throws -> ParseResult {
        let parsed = try await engine(mode: mode).parse(rawMessage: "x", senderId: "BankMuscat", source: .shortcutsSMS)
        return try XCTUnwrap(parsed)
    }

    func testFastRunsNoAISteps() async throws {
        let r = try await parse(.fast)
        XCTAssertEqual(r.amount.confidence.level, .high, "fast skips extraction validation")
        XCTAssertNil(r.category.value, "fast skips categorization")
    }

    func testBalancedRunsCategorizationOnly() async throws {
        let r = try await parse(.balanced)
        XCTAssertEqual(r.amount.confidence.level, .high, "balanced does not run extraction validation")
        XCTAssertEqual(r.category.value, SampleData.catGroceryId, "balanced runs categorization")
    }

    func testMaximumAccuracyRunsAllAISteps() async throws {
        let r = try await parse(.maximumAccuracy)
        XCTAssertEqual(r.amount.confidence.level, .low, "maximum accuracy runs validation (disagreement lowers it)")
        XCTAssertEqual(r.overallConfidence.level, .low)
        XCTAssertEqual(r.category.value, SampleData.catGroceryId, "maximum accuracy runs categorization")
    }

    func testEngineDefaultsToMaximumAccuracy() async throws {
        // No mode argument → both AI steps run, preserving the v0.7.1/v0.7.2 default behaviour.
        let parsed = try await ParsingEngine(
            templates: [HighTemplate()],
            aiClient: FullAIClient(verdict: ExtractionValidation(disagreements: [.amount]),
                                   suggestion: CategorySuggestion(categoryId: SampleData.catGroceryId, confidence: .high)),
            categories: SampleData.categories
        ).parse(rawMessage: "x", senderId: "BankMuscat", source: .shortcutsSMS)
        let r = try XCTUnwrap(parsed)
        XCTAssertEqual(r.amount.confidence.level, .low)
        XCTAssertEqual(r.category.value, SampleData.catGroceryId)
    }

    func testModeCapabilities() {
        XCTAssertFalse(ParsingMode.fast.runsAIValidation)
        XCTAssertFalse(ParsingMode.fast.runsAICategorization)
        XCTAssertFalse(ParsingMode.balanced.runsAIValidation)
        XCTAssertTrue(ParsingMode.balanced.runsAICategorization)
        XCTAssertTrue(ParsingMode.maximumAccuracy.runsAIValidation)
        XCTAssertTrue(ParsingMode.maximumAccuracy.runsAICategorization)
    }

    @MainActor
    func testFeatureFlagsExposesParsingMode() {
        let flags = FeatureFlags()
        let original = flags.parsingMode
        defer { flags.parsingMode = original }

        flags.parsingMode = .maximumAccuracy
        XCTAssertEqual(flags.parsingMode, .maximumAccuracy, "set persists and reads back")
        flags.parsingMode = .fast
        XCTAssertEqual(flags.parsingMode, .fast)
    }
}

// MARK: - v0.7.6 — Cloud AI client (server fallback; no key on device)

final class CloudAIClientTests: XCTestCase {

    private let config = SupabaseConfig(url: URL(string: "https://api.example.com")!, anonKey: "ANON")

    func testEndpointUnderFunctionsGateway() {
        XCTAssertEqual(CloudAIClient.endpoint(config).absoluteString,
                       "https://api.example.com/functions/v1/ai-categorize")
        let trailing = SupabaseConfig(url: URL(string: "https://api.example.com/")!, anonKey: "ANON")
        XCTAssertEqual(CloudAIClient.endpoint(trailing).absoluteString,
                       "https://api.example.com/functions/v1/ai-categorize")
    }

    func testConfidenceMapping() {
        XCTAssertEqual(CloudAIClient.confidence("high").level, .high)
        XCTAssertEqual(CloudAIClient.confidence("medium").level, .medium)
        XCTAssertEqual(CloudAIClient.confidence("low").level, .low)
        XCTAssertEqual(CloudAIClient.confidence("garbage").level, .low, "unknown labels are treated as low")
    }

    func testAvailabilityReflectsToken() {
        // SEC-12: availability also requires the explicit cloud-AI opt-in (cloudConsent).
        let signedIn = CloudAIClient(config: config, accessToken: { "tok" }, cloudConsent: { true })
        XCTAssertTrue(signedIn.isAvailable)

        let signedOut = CloudAIClient(config: config, accessToken: { nil })
        XCTAssertFalse(signedOut.isAvailable)
        XCTAssertEqual(signedOut.availability, .unavailable(.requiresPremium))
    }

    func testNoSuggestionWithoutToken() async {
        // Guards short-circuit before any network call when there is no session token.
        let client = CloudAIClient(config: config, accessToken: { nil })
        let result = ParseResult(
            rawMessage: "x", importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 100, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSince1970: 0), confidence: .high),
            merchant: ParsedField(value: "Lulu", confidence: .high)
        )
        let suggestion = await client.suggestCategory(for: result, from: SampleData.categories)
        XCTAssertNil(suggestion)
    }

    // MARK: - AI-1: cacheKeyInput — a narrower/different `known` must not collide with an unrelated cache hit

    func testCacheKeyInputWithEmptyKnownIsUnchanged() {
        XCTAssertEqual(CloudAIClient.cacheKeyInput(sanitizedRawMessage: "hash-of-message", known: .none),
                       "hash-of-message", "empty known must reproduce the pre-AI-1 cache key input exactly")
    }

    func testCacheKeyInputDiffersForDifferentKnownSets() {
        let base = "hash-of-message"
        let noneKnown = CloudAIClient.cacheKeyInput(sanitizedRawMessage: base, known: .none)
        let merchantMissing = CloudAIClient.cacheKeyInput(
            sanitizedRawMessage: base,
            known: AIContract.AIKnownFields(amount: "5.000", direction: "debit", date: "2026-06-12")
        )
        let onlyAmountKnown = CloudAIClient.cacheKeyInput(
            sanitizedRawMessage: base, known: AIContract.AIKnownFields(amount: "5.000")
        )
        XCTAssertNotEqual(noneKnown, merchantMissing, "a fully-known request is not the same call as an unknown one")
        XCTAssertNotEqual(merchantMissing, onlyAmountKnown, "different known SETS for the same message must not collide")
    }

    func testCacheKeyInputIsDeterministicForTheSameKnownSet() {
        let known = AIContract.AIKnownFields(amount: "5.000", currency: "OMR", direction: "debit",
                                             date: "2026-06-12", merchant: "LULU")
        let a = CloudAIClient.cacheKeyInput(sanitizedRawMessage: "m", known: known)
        let b = CloudAIClient.cacheKeyInput(sanitizedRawMessage: "m", known: known)
        XCTAssertEqual(a, b, "the same known set must always produce the same key input, field order included")
    }
}
