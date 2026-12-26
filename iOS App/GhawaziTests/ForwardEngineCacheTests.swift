// PE-077: ForwardMessageIntent's DynamicParser caches the assembled ParsingEngine per
// (cloud identity, device capability, aiEnabled, customTemplateSignature) so a backlog forward in a memory-tight background
// launch builds the engine object graph (+ AI client wiring) once instead of N times. ParsingEngine
// is a value type, so the cache can't be observed via reference identity; instead these tests assert
// the *behavioural* contract: the engine returned for a given key wires the expected inputs, the same
// inputs yield an equivalent engine, and a changed input is reflected.
//
// Pure/deterministic: `engine(...)` reads only its arguments (no Keychain/UserDefaults), so it is
// unit-tested directly without a headless AppIntent run.
import XCTest
@testable import Ghawazi

final class ForwardEngineCacheTests: XCTestCase {

    private typealias Parser = IngestionComposition.DynamicParser

    func testLocalEngineDoesNotAuthorizeHostedAI() throws {
        CloudAIComposition.clearVerifiedAccess()
        let engine = Parser.engine(aiEnabled: true, customTemplates: [])
        let client = try XCTUnwrap(engine.aiClient as? CompositeAIClient)
        XCTAssertNil(client.cloud)
    }

    func testIdenticalInputsYieldEquivalentEngine() {
        // Two reads with the same key return engines wired with the same shared, deterministic tiers
        // (templates routed through the one shared resolver, the same fallback tiers) — i.e. the cache
        // returns a consistent engine rather than a freshly-divergent one.
        let first = Parser.engine(aiEnabled: false, customTemplates: [])
        let second = Parser.engine(aiEnabled: false, customTemplates: [])
        XCTAssertEqual(first.customTemplates.count, second.customTemplates.count)
        XCTAssertTrue(first.aiClient is CompositeAIClient)
        XCTAssertTrue(second.aiClient is CompositeAIClient)
        XCTAssertNotNil(first.heuristicParser)
        XCTAssertNotNil(first.genericTemplate)
    }

    func testCustomTemplateSignatureIsReflectedInEngine() {
        // A different custom-template set is a different cache key; the engine must carry that set so a
        // newly-taught template takes effect on the next forward.
        let none = Parser.engine(aiEnabled: false, customTemplates: [])
        XCTAssertEqual(none.customTemplates.count, 0)

        let templates = CustomTemplateStore.load()   // whatever is persisted; count is the observable
        let withSet = Parser.engine(aiEnabled: false, customTemplates: templates)
        XCTAssertEqual(withSet.customTemplates.count, templates.count,
                       "Engine must carry the custom-template set it was keyed on")
    }

    func testEngineUsesTheSharedDeterministicResolver() {
        // PERF-01: the engine routes through the one shared, process-built sender resolver, not a
        // per-call rebuild. A known launch sender must resolve, confirming the shared resolver is wired.
        let engine = Parser.engine(aiEnabled: false, customTemplates: [])
        let resolvesKnown = engine.resolver.isKnownSender("BankMuscat")
        XCTAssertTrue(resolvesKnown, "Cached engine must use the shared resolver covering launch banks")
    }

    // MARK: - P-03 regression: the user's parsing-mode preference must reach the engine

    func testParsingModeIsWiredIntoTheEngine() {
        // P-03: previously `persistedParsingMode` was never read here, so every background parse ran
        // `.maximumAccuracy` (ParsingEngine's bare default) no matter what the user picked in Settings.
        let fast = Parser.engine(aiEnabled: false, customTemplates: [], parsingMode: .fast)
        XCTAssertEqual(fast.mode, .fast, "the requested parsing mode must be wired into the engine, not silently dropped")
    }

    func testDifferentParsingModeIsADifferentCacheKey() {
        // A changed mode must not reuse a cached engine built for a different mode (PERF-077's cache key
        // must include it) — otherwise flipping the Settings toggle would have no effect until something
        // else in the key also changed.
        let fast = Parser.engine(aiEnabled: false, customTemplates: [], parsingMode: .fast)
        XCTAssertEqual(fast.mode, .fast)
        let maximum = Parser.engine(aiEnabled: false, customTemplates: [], parsingMode: .maximumAccuracy)
        XCTAssertEqual(maximum.mode, .maximumAccuracy, "a different parsing mode must yield a differently-keyed engine")
    }

    // MARK: - FIX 5: the production engine must carry the real category catalog

    func testEngineCarriesTheFrozenCategoryCatalog() {
        // Before this fix, the production engine was built with NO `categories:`, so
        // `ParsingEngine.categorize` always saw an empty candidate list and `suggestCategory` could
        // never fire — the ai-categorize path was silently dead on every real forward.
        let engine = Parser.engine(aiEnabled: false, customTemplates: [])
        XCTAssertFalse(engine.categories.isEmpty, "the production engine must be given a real category catalog")
        XCTAssertEqual(engine.categories.count, SampleData.categories.count)
    }

    // MARK: - FIX 7(f): the production engine must wire a merchant-direction-override closure

    func testEngineWiresAMerchantDirectionOverrideClosure() {
        let engine = Parser.engine(aiEnabled: false, customTemplates: [])
        XCTAssertNotNil(engine.merchantDirectionOverride, "the engine must carry a direction-override closure, even if no override is bound for this call")
    }

    func testMerchantDirectionOverrideClosureAppliesTheTaskLocalResolverWhenBound() {
        let engine = Parser.engine(aiEnabled: false, customTemplates: [])
        guard let override = engine.merchantDirectionOverride else {
            return XCTFail("expected a wired merchantDirectionOverride closure")
        }
        let result = ParseResult(
            rawMessage: "x", importSource: .manual,
            amount: ParsedField(value: Money(amountMinor: 5_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(), confidence: .high),
            merchant: ParsedField(value: "ACME REFUNDS", confidence: .high)
        )

        // Outside a bound task-local (no forward in flight), the closure is a no-op passthrough.
        XCTAssertEqual(override(result).direction.value, .debit)

        // Bound to a resolver that pins "ACME REFUNDS" to credit — the SAME closure (captured once on
        // the cached engine) must now apply it, proving the override is read fresh per parse rather than
        // frozen at engine-construction time.
        let pinned = MerchantDirectionOverride(merchant: "ACME REFUNDS", direction: .credit)
        let resolver = MerchantDirectionResolver(overrides: [pinned])
        let overridden = Parser.$resolvedDirectionResolver.withValue(resolver) {
            override(result)
        }
        XCTAssertEqual(overridden.direction.value, .credit, "a bound override must flip the direction the parse extracted")
    }
}
