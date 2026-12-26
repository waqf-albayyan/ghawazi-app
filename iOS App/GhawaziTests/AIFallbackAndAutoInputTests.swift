// v0.7.7 — AI extraction fallback (premium) + Stage-9 auto-input gating.
//
// Two related premium behaviours:
//   1. When deterministic templates can't parse a forwarded message, premium AI may recover the
//      transaction; an AI extraction is never trusted as high confidence, and below a threshold it is
//      routed to the review queue rather than accepted.
//   2. Auto-input (Shortcuts forwarding) is itself premium: a free user forwarding a bank message gets
//      the upgrade prompt, not a parse.
import XCTest
import SwiftData
@testable import Ghawazi

final class AIExtractionFallbackTests: XCTestCase {

    /// Reports availability and returns a fixed extraction (ignoring inputs). Other AI steps use the
    /// no-op defaults, so only the fallback is in play.
    private struct ExtractingAIClient: AIClient {
        var availability: AIAvailability = .available
        let extraction: AIExtraction?
        func extractTransaction(rawMessage: String, senderId: String?) async -> AIExtraction? { extraction }
    }

    private func extraction(score: Double, full: Bool = true) -> AIExtraction {
        AIExtraction(
            amount: full ? Money(amountMinor: 12_345, currency: .omr) : nil,
            direction: .debit,
            date: Date(timeIntervalSince1970: 0),
            merchant: "AI MERCHANT",
            confidence: Confidence(level: score >= 0.8 ? .high : (score >= 0.5 ? .medium : .low), score: score)
        )
    }

    // MARK: - The new surface defaults to no-op (AI off / not-overriding clients)

    func testExtractTransactionDefaultIsNil() async {
        let a = await UnavailableAIClient().extractTransaction(rawMessage: "x", senderId: nil)
        // OnDeviceAIClient returns nil via its `guard isAvailable` path when the model can't run. We
        // assert the *unavailable* case here: when FoundationModels IS available at runtime (iOS 26
        // simulators/devices) an `.available` client legitimately runs the real on-device model and may
        // return a non-nil draft, so asserting nil on `.available` is environment-dependent and flaky.
        let b = await OnDeviceAIClient(availability: .unavailable(.deviceUnsupported))
            .extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertNil(a)
        XCTAssertNil(b)
    }

    func testModeExposesExtractionFallbackCapability() {
        XCTAssertFalse(ParsingMode.fast.runsAIExtractionFallback)
        XCTAssertTrue(ParsingMode.balanced.runsAIExtractionFallback)
        XCTAssertTrue(ParsingMode.maximumAccuracy.runsAIExtractionFallback)
    }

    // MARK: - Fallback fires only when regex fails, AI is available, and mode allows it

    func testFallbackRecoversWhatDeterministicCouldNot() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: extraction(score: 0.9)))
        let parsed = try await engine.parse(rawMessage: "totally unparseable", senderId: nil, source: .shortcutsSMS)
        let r = try XCTUnwrap(parsed, "AI fallback should recover a transaction the templates couldn't")
        XCTAssertEqual(r.amount.value?.amountMinor, 12_345)
        XCTAssertEqual(r.direction.value, .debit)
        XCTAssertEqual(r.merchant.value, "AI MERCHANT")
    }

    func testHighAIConfidenceIsCappedBelowHigh() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: extraction(score: 0.95)))
        let parsed = try await engine.parse(rawMessage: "x", senderId: nil, source: .shortcutsSMS)
        let r = try XCTUnwrap(parsed)
        XCTAssertEqual(r.overallConfidence.level, .medium, "an AI extraction is never accepted as high confidence")
    }

    func testBelowThresholdRoutesLowForReview() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: extraction(score: 0.4)))
        let parsed = try await engine.parse(rawMessage: "x", senderId: nil, source: .shortcutsSMS)
        let r = try XCTUnwrap(parsed)
        XCTAssertEqual(r.overallConfidence.level, .low, "below the threshold → low → routed to review")
    }

    func testNoFallbackWhenAIUnavailable() async throws {
        let engine = ParsingEngine(templates: [], aiClient: UnavailableAIClient())  // free tier
        let r = try await engine.parse(rawMessage: "x", senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(r, "AI off → a regex miss stays a miss")
    }

    func testNoFallbackInFastMode() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: extraction(score: 0.9)), mode: .fast)
        let r = try await engine.parse(rawMessage: "x", senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(r, "fast mode runs no AI step, including the fallback")
    }

    func testPartialExtractionStaysUnrecognized() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: extraction(score: 0.9, full: false)))
        let r = try await engine.parse(rawMessage: "x", senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(r, "an extraction missing a required field is not a transaction")
    }

    func testNilExtractionStaysUnrecognized() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: nil))
        let r = try await engine.parse(rawMessage: "x", senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(r)
    }

    // MARK: - AI-1: ParsingEngine's fallback call site sends "nothing known, everything missing"

    /// Records the `known`/`missing` it was called with, so the test can assert exactly what
    /// `ParsingEngine.parse`'s AI-fallback branch hands the client. Only overrides the AI-1 four-argument
    /// method — proving the additive overload dispatches correctly from within the engine.
    private final class RecordingAIClient: AIClient {
        let availability: AIAvailability = .available
        let extraction: AIExtraction?
        private(set) var lastKnown: AIContract.AIKnownFields?
        private(set) var lastMissing: Set<ParsedFieldKind>?
        init(extraction: AIExtraction?) { self.extraction = extraction }
        func extractTransaction(
            rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
        ) async -> AIExtraction? {
            lastKnown = known
            lastMissing = missing
            return extraction
        }
    }

    func testEngineFallbackSendsNothingKnownAndEverythingMissing() async throws {
        // ParsingEngine's AI-fallback branch fires only on a TOTAL deterministic miss (no templates, no
        // heuristic) — there is no partial parse to derive `known` from, so it must be empty and every
        // AI-extractable field must be in `missing`.
        let recorder = RecordingAIClient(extraction: extraction(score: 0.9))
        let engine = ParsingEngine(templates: [], aiClient: recorder)
        _ = try await engine.parse(rawMessage: "totally unparseable", senderId: nil, source: .shortcutsSMS)

        XCTAssertEqual(recorder.lastKnown, AIContract.AIKnownFields.none)
        XCTAssertEqual(recorder.lastMissing, ParsedFieldKind.aiExtractable)
    }

    func testEngineFallbackUsesTheKnownAwareResultWhenTheClientOnlyOverridesIt() async throws {
        // A client that overrides ONLY the four-argument method (not the two-argument one) must still be
        // usable by the engine — the protocol's two-argument default delegates nowhere near this path;
        // the engine calls the four-argument overload directly.
        let recorder = RecordingAIClient(extraction: extraction(score: 0.9))
        let engine = ParsingEngine(templates: [], aiClient: recorder)
        let parsed = try await engine.parse(rawMessage: "x", senderId: nil, source: .shortcutsSMS)
        XCTAssertNotNil(parsed, "the recorder's extraction must reach the finished ParseResult")
    }

    // MARK: - End-to-end through ingestion: below threshold → review, above → stored

    private func makeStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return TransactionStore(modelContainer: try ModelContainer(for: schema, configurations: config))
    }

    func testBelowThresholdFallbackIsStoredForReview() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: extraction(score: 0.4)))
        let service = IngestionService(parser: engine, repository: try makeStore(), resolveAccountId: { _ in UUID() })
        let outcome = try await service.ingest(rawMessage: "unparseable bank msg", senderId: nil, source: .shortcutsSMS)
        guard case .storedForReview = outcome else { return XCTFail("expected .storedForReview, got \(outcome)") }
    }

    func testAboveThresholdFallbackIsStored() async throws {
        let engine = ParsingEngine(templates: [], aiClient: ExtractingAIClient(extraction: extraction(score: 0.9)))
        let service = IngestionService(parser: engine, repository: try makeStore(), resolveAccountId: { _ in UUID() })
        let outcome = try await service.ingest(rawMessage: "unparseable bank msg", senderId: nil, source: .shortcutsSMS)
        guard case .stored = outcome else { return XCTFail("expected .stored, got \(outcome)") }
    }

    // MARK: - FIX 6: the heuristic tier must not permanently starve the AI backstop

    /// A message the layered heuristic parses to a WEAK partial: `PositionalLayer` recovers the
    /// currency-adjacent amount, but no debit/credit cue anywhere leaves `direction` unresolved — exactly
    /// the "amount OR direction, not both" shape the audit found short-circuited straight to `.resolved`
    /// before this fix, permanently starving the AI fallback tier. No OTP/promo marker, so it clears
    /// `MessageClassifier` and reaches the heuristic tier.
    private let weakHeuristicPartialMessage = "Reference OMR 5.000 posted on 01/01/2026"

    /// Records `known`/`missing` and returns a fixed extraction that deliberately DISAGREES with the
    /// amount the heuristic already recovered — proving the merge is fill-only (AI can never overwrite an
    /// already-extracted field), not a wholesale replacement.
    private final class DirectionFillingAIClient: AIClient {
        let availability: AIAvailability = .available
        private(set) var lastKnown: AIContract.AIKnownFields?
        private(set) var lastMissing: Set<ParsedFieldKind>?
        var callCount = 0
        func extractTransaction(
            rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
        ) async -> AIExtraction? {
            callCount += 1
            lastKnown = known
            lastMissing = missing
            return AIExtraction(
                amount: Money(amountMinor: 999_000, currency: .omr),   // deliberately WRONG vs. the heuristic's 5.000
                direction: .credit,
                date: Date(timeIntervalSince1970: 0),
                merchant: "AI MERCHANT",
                confidence: Confidence(level: .high, score: 0.9)
            )
        }
    }

    func testHeuristicWeakPartialEscalatesToAIRatherThanResolvingEarly() async throws {
        let client = DirectionFillingAIClient()
        let engine = ParsingEngine(templates: [], aiClient: client, heuristicParser: HeuristicParser())
        let parsed = try await engine.parse(rawMessage: weakHeuristicPartialMessage, senderId: nil, source: .shortcutsSMS)
        let r = try XCTUnwrap(parsed, "the merged (heuristic amount + AI direction) result must still resolve")

        XCTAssertEqual(client.callCount, 1, "the weak partial must reach the AI extraction tier exactly once")
        // Fill-only: the heuristic's OWN amount (5.000) survives untouched — AI's conflicting 999.000 is
        // discarded because the slot was already filled.
        XCTAssertEqual(r.amount.value?.amountMinor, 5_000, "AI must never overwrite a field the heuristic already extracted")
        // AI legitimately filled the gap the heuristic left (direction was nil).
        XCTAssertEqual(r.direction.value, .credit, "AI should fill the field the heuristic left empty")
    }

    func testHeuristicWeakPartialSeedsKnownAndMissingFromWhatWasAlreadyExtracted() async throws {
        let client = DirectionFillingAIClient()
        let engine = ParsingEngine(templates: [], aiClient: client, heuristicParser: HeuristicParser())
        _ = try await engine.parse(rawMessage: weakHeuristicPartialMessage, senderId: nil, source: .shortcutsSMS)

        let known = try XCTUnwrap(client.lastKnown)
        XCTAssertNotNil(known.amount, "the heuristic's own amount must be sent as `known`, not re-asked for")
        XCTAssertNil(known.direction, "direction was the field the heuristic left unresolved")
        let missing = try XCTUnwrap(client.lastMissing)
        XCTAssertTrue(missing.contains(.direction), "direction must be requested since the heuristic never recovered it")
        XCTAssertFalse(missing.contains(.amount), "amount is already known — it must not also be asked for")
    }

    func testHeuristicWeakPartialWithAIUnavailableResolvesTheDeterministicPartialAsBefore() async throws {
        // Free tier / AI-off: the pre-FIX-6 behaviour (resolve with whatever the heuristic recovered,
        // amount present and direction missing) must be preserved exactly — nothing regresses when there
        // is no AI to hand the partial to.
        let engine = ParsingEngine(templates: [], aiClient: UnavailableAIClient(), heuristicParser: HeuristicParser())
        let parsed = try await engine.parse(rawMessage: weakHeuristicPartialMessage, senderId: nil, source: .shortcutsSMS)
        let r = try XCTUnwrap(parsed, "AI-off must still surface the heuristic's own partial, not drop it")
        XCTAssertEqual(r.amount.value?.amountMinor, 5_000)
        XCTAssertNil(r.direction.value, "with no AI available there is nothing to fill the gap with")
    }

    func testHeuristicUsablePartialNeverCallsAI() async throws {
        // A CLEAN heuristic parse (both required fields, decent confidence) must be resolved directly,
        // exactly as before FIX 6 — AI is a backstop for HARD messages, not a second-guess of every parse.
        let client = DirectionFillingAIClient()
        let engine = ParsingEngine(templates: [], aiClient: client, heuristicParser: HeuristicParser())
        let parsed = try await engine.parse(
            rawMessage: "OMR 5.000 debited from a/c 1234 on 01/01/2026 at MEGA MART",
            senderId: nil, source: .shortcutsSMS
        )
        XCTAssertNotNil(parsed)
        XCTAssertEqual(client.callCount, 0, "a usable heuristic parse must never reach the AI fallback tier")
    }
}

final class AutoInputEntitlementTests: XCTestCase {

    func testShortcutInputIsLocalForAllPurchaseHistories() {
        for tier in Tier.allCases {
            let access = EntitlementService(tier: tier)
            XCTAssertTrue(access.isEntitled(to: .autoInput))
            XCTAssertTrue(access.evaluate(.autoInput).isAllowed)
            XCTAssertNil(access.evaluate(.autoInput).prompt)
        }
    }
}
