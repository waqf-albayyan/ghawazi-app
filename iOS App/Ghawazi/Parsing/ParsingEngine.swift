// Orchestrates the pipeline: regex extraction -> AI validation -> categorization -> confidence scoring.
import Foundation

/// How much AI augmentation the engine layers on top of the deterministic core — a (premium) user's
/// speed-vs-depth trade. The free tier always behaves as `.fast` regardless of the selected mode,
/// because its `aiClient` is unavailable, so no AI step can run.
public enum ParsingMode: String, Codable, CaseIterable, Sendable {
    /// Deterministic regex only — no AI calls. Fastest; also the universal free-tier behaviour.
    case fast
    /// Deterministic + AI categorization assist (a single, lighter AI pass). No extraction validation.
    case balanced
    /// Deterministic + AI extraction validation + categorization — every available AI step.
    case maximumAccuracy

    /// Whether the extraction-validation pass (v0.7.2) runs in this mode.
    public var runsAIValidation: Bool { self == .maximumAccuracy }
    /// Whether the categorization assist (v0.7.1) runs in this mode.
    public var runsAICategorization: Bool { self != .fast }
    /// Whether the AI **extraction fallback** runs when deterministic parsing fails. Off in `.fast`
    /// (the free-tier behaviour, which never has an available AI client anyway); on otherwise.
    public var runsAIExtractionFallback: Bool { self != .fast }
}

/// The parsing pipeline: a deterministic regex core (the free tier's only parser, forever) plus an
/// **optional, off-by-default, premium** AI step layered on top without touching the core.
///
/// `parse` runs:
///   1. **resolve** — `SenderResolver` routes the message to a `BankTemplate` by sender id.
///   2. **extract** — the chosen template pulls structured fields out of the raw text.
///   3. **score**   — confidence already rides along on the `ParseResult` (per-field
///      `Confidence` + the derived `overallConfidence`); no separate scoring pass is needed.
///   4. **AI validate (premium, optional)** — when `aiClient` is available **and `mode` enables it**,
///      check the extracted required fields (v0.7.2). The AI verdict is value-free: it only moves
///      *confidence*, never the extracted value, so a disagreement lowers confidence (→ review) and
///      AI can't silently override regex.
///   5. **AI categorize (premium, optional)** — when `aiClient` is available **and `mode` enables it**,
///      suggest a category for the parsed transaction (v0.7.1). Runs after validation; never changes
///      extracted fields.
///
/// `mode` (v0.7.3) selects which of steps 4–5 run: `.fast` none · `.balanced` categorize only ·
/// `.maximumAccuracy` both. Steps 4–5 are the *only* AI touchpoints and run **after** extraction.
/// `parseDeterministically` is the regex-only path and makes **no network or AI call** — it is what
/// the free tier and the accuracy harness run. With the default `aiClient` (`UnavailableAIClient`),
/// `parse` returns exactly that deterministic result: AI off ⇒ behaviour unchanged.
///
/// `parse` returns `nil` when nothing recognises the message (an OTP, a promo SMS, an unknown
/// bank). `nil` is not an error — the caller routes it to manual entry / review.
public struct ParsingEngine: MessageParser {

    /// Routes incoming messages to the template that should parse them.
    public let resolver: SenderResolver

    /// Premium AI augmentation. Defaults to `UnavailableAIClient` (AI off) so the free-tier path is
    /// untouched. A premium, capable client enables the optional categorization step.
    public let aiClient: AIClient

    /// Candidate categories the AI step may assign from — the frozen catalog. Empty (the default)
    /// means no AI categorization is possible even when a client is available, because AI is bounded
    /// to known categories and cannot invent one.
    public let categories: [Category]

    /// Which AI steps run (v0.7.3). Defaults to `.maximumAccuracy` so an engine *given* an AI client
    /// uses it fully unless told otherwise; callers pass the user's `FeatureFlags.parsingMode` to
    /// throttle. Irrelevant when `aiClient` is unavailable (free tier) — no AI step runs either way.
    public let mode: ParsingMode

    /// Deterministic, format-agnostic fallback (v0.7.8) tried **after** the bank templates and
    /// **before** AI. `nil` (the default) keeps the prior behaviour exactly — templates then AI; set it
    /// to extend the deterministic tier to messages no template recognises, with no AI call.
    public let heuristicParser: HeuristicParser?

    /// Structured **bank-agnostic** tier (v0.13.8) tried **after** the precise templates + OTP/promo
    /// classifier and **before** the positional `HeuristicParser`. Anchored and medium-capped, so it
    /// recovers a drifted/not-yet-templated message as a reviewable transaction. `nil` (the default)
    /// keeps the prior behaviour exactly; the production composition opts in.
    public let genericTemplate: GenericBankTemplate?

    /// User-taught templates (v0.7.9), tried **before** the built-in bank templates — a per-device
    /// override is the most specific signal we have. Empty by default.
    public let customTemplates: [CustomTemplate]

    /// **Deterministic** learned-category provider (v0.13.6): given a parse, return the category a
    /// learned merchant→category rule maps it to, or `nil`. Injected as a closure (mirrors
    /// `IngestionService.resolveAccountId`) so the engine stays decoupled from `LearnedRuleStore`. This
    /// is the self-feeding loop's "apply next time" step — it runs **with no AI and no network**, so it
    /// improves categorization on the **free tier**, and it runs *before* the optional AI categorizer so
    /// a learned rule always beats an AI guess. `nil` (the default) keeps the prior behaviour exactly.
    public let learnedCategory: (@Sendable (ParseResult) -> UUID?)?

    /// FIX 7(f) — **deterministic** merchant-direction override (Advanced #111): given a parsed result,
    /// return a copy with `direction` forced when a user-pinned `MerchantDirectionOverride` matches its
    /// merchant, else the result unchanged. Injected as a closure (mirrors `learnedCategory` immediately
    /// above) so the engine stays decoupled from `MerchantDirectionOverrideStore`, and — critically — so a
    /// newly added/edited override takes effect on the very next parse without needing to invalidate a
    /// cached `ParsingEngine` instance (the production composition, `IngestionComposition.DynamicParser`,
    /// caches the engine object itself and only re-reads per-parse state through closures like this one).
    /// `nil` (the default) keeps every existing construction site's behaviour unchanged — Android's
    /// `ParsingEngine.kt` already applies its direction resolver at every deterministic tier
    /// (`tryCustomTemplates`/sender template/best-template/heuristic, never the AI tier); this mirrors
    /// that exact set of insertion points (see `parseBeforeAIFallback`).
    public let merchantDirectionOverride: (@Sendable (ParseResult) -> ParseResult)?

    private let now: @Sendable () -> Date

    public init(
        resolver: SenderResolver,
        aiClient: AIClient = UnavailableAIClient(),
        categories: [Category] = [],
        mode: ParsingMode = .maximumAccuracy,
        heuristicParser: HeuristicParser? = nil,
        genericTemplate: GenericBankTemplate? = nil,
        customTemplates: [CustomTemplate] = [],
        now: @escaping @Sendable () -> Date = { Date() },
        learnedCategory: (@Sendable (ParseResult) -> UUID?)? = nil,
        merchantDirectionOverride: (@Sendable (ParseResult) -> ParseResult)? = nil
    ) {
        self.now = now
        self.resolver = resolver
        self.aiClient = aiClient
        self.categories = categories
        self.mode = mode
        self.heuristicParser = heuristicParser
        self.genericTemplate = genericTemplate
        self.customTemplates = customTemplates
        self.learnedCategory = learnedCategory
        self.merchantDirectionOverride = merchantDirectionOverride
    }

    /// Convenience: build the engine directly from a template set.
    public init(
        templates: [BankTemplate],
        aiClient: AIClient = UnavailableAIClient(),
        categories: [Category] = [],
        mode: ParsingMode = .maximumAccuracy,
        heuristicParser: HeuristicParser? = nil,
        genericTemplate: GenericBankTemplate? = nil,
        customTemplates: [CustomTemplate] = [],
        now: @escaping @Sendable () -> Date = { Date() },
        learnedCategory: (@Sendable (ParseResult) -> UUID?)? = nil,
        merchantDirectionOverride: (@Sendable (ParseResult) -> ParseResult)? = nil
    ) {
        self.init(resolver: SenderResolver(templates: templates), aiClient: aiClient,
                  categories: categories, mode: mode, heuristicParser: heuristicParser,
                  genericTemplate: genericTemplate, customTemplates: customTemplates, now: now,
                  learnedCategory: learnedCategory, merchantDirectionOverride: merchantDirectionOverride)
    }

    /// Apply the merchant-direction override (if any) — the shared call site every deterministic tier's
    /// FINAL resolved result flows through (FIX 7(f)). A no-op when `merchantDirectionOverride` is `nil`.
    private func applyMerchantDirectionOverride(_ result: ParseResult) -> ParseResult {
        merchantDirectionOverride?(result) ?? result
    }

    // MARK: - MessageParser

    /// Deterministic extraction first, then the optional premium AI steps (validate, then categorize).
    /// The deterministic path itself neither awaits nor throws; the `async` lets the AI steps run.
    /// SEC-332 — hard cap on any untrusted message body before any regex runs, bounding worst-case
    /// matching cost (ReDoS defense-in-depth). Real bank SMS are ~hundreds of chars and bank emails a few
    /// KB after chrome-stripping; 50 KB is far above any legitimate alert while still O(1)-bounding the
    /// regex input. Oversized input is truncated, never rejected, so a legit-but-verbose email still parses.
    public static let maxParseInputLength = 50_000

    /// SEC-333 — a per-parse **wall-clock budget** (seconds). The deterministic tier is CPU-bound
    /// synchronous work whose worst case grows with the number of bank templates tried, so a single
    /// pathological message could, in principle, keep the UI or a background intent busy for far longer
    /// than any real parse. This budget bounds that: it is checked at the stage boundaries in `parse`
    /// and **between templates** in the deterministic loop, so once it is exceeded the pipeline stops
    /// trying further work and degrades to "unrecognized" (→ manual entry) rather than hanging.
    ///
    /// It is not a hard interrupt — a single already-running regex is not cut off mid-match (SEC-332's
    /// 50 KB input cap bounds any *one* match's cost); it caps how many *additional* stages/templates
    /// run after the budget is spent. 2 s is orders of magnitude above a real parse (sub-millisecond to
    /// a few ms), so a legitimate message can never hit it — only a pathological one does.
    public static let maxParseWallTime: TimeInterval = 2.0

    public func parse(
        rawMessage rawMessageInput: String,
        senderId: String?,
        source: ImportSource
    ) async throws -> ParseResult? {
        let rawMessage = Self.truncated(rawMessageInput)
        switch await parseBeforeAIFallback(rawMessage: rawMessage, senderId: senderId, source: source) {
        case .resolved(let result):
            return result
        case .notATransaction:
            return nil
        case .needsAIFallback(let bankId, let partial):
            // AI-1/FIX 6: when a heuristic partial DID recover something (but not enough to clear the
            // "usable" bar — see the heuristic tier below), hand its already-extracted fields to AI as
            // `known:`/`missing:` seed fields, so the model is asked only to fill the gap rather than
            // re-deriving everything from scratch. A total miss (`partial == nil`, the pre-FIX-6 case)
            // keeps the original "ask for everything" request unchanged.
            let known = partial?.aiKnownFields ?? .none
            let missing = partial?.aiMissingFields ?? ParsedFieldKind.aiExtractable
            let extraction = await aiClient.extractTransaction(
                rawMessage: rawMessage, senderId: senderId,
                known: known, missing: missing
            )
            return await finishAIFallback(extraction: extraction, rawMessage: rawMessage, senderId: senderId,
                                          source: source, bankId: bankId, partial: partial)
        }
    }

    /// SEC-332: bound the input length before the first regex touches it. Shared by `parse` and
    /// `parseBeforeAIFallback` so both truncate identically.
    private static func truncated(_ rawMessage: String) -> String {
        rawMessage.count > maxParseInputLength ? String(rawMessage.prefix(maxParseInputLength)) : rawMessage
    }

    // MARK: - AI-4: the collect-then-batch seam

    /// Outcome of running every deterministic + heuristic tier WITHOUT calling AI — the seam
    /// `IngestionService.ingest(messages:)` uses to collect every message in a batch that needs an AI
    /// extraction call BEFORE making any, so the whole batch sends ONE request to `ai-extract` instead
    /// of N sequential ones. `parse` is built on top of this plus `finishAIFallback`, so single-message
    /// behaviour is byte-identical to before AI-4.
    public enum PreAIFallbackOutcome: Sendable {
        /// Fully resolved through the same learned-category/AI-categorize tail `parse` applies — no AI
        /// extraction call is needed for this message.
        case resolved(ParseResult)
        /// Definitively not a transaction: an unknown-sender/OTP miss, a classified non-transaction, or
        /// a deterministic miss with AI extraction fallback disabled by `mode` or unavailable. No AI
        /// needed, no result.
        case notATransaction
        /// Every deterministic/heuristic tier found nothing usable enough to resolve on its own, and AI
        /// extraction fallback IS enabled (`mode.runsAIExtractionFallback`) and available
        /// (`aiClient.isAvailable`) — the caller may now batch this message's AI call. Carries the
        /// resolved `bankId` (PERF-104) `finishAIFallback` needs to build the recovered `ParseResult`.
        ///
        /// FIX 6: `partial` is the heuristic tier's own result when it recovered SOMETHING but not enough
        /// to clear the "usable" bar (missing amount, missing direction, or overall confidence below
        /// `aiFallbackReviewThreshold`) — `nil` when every tier found nothing at all (the original,
        /// pre-FIX-6 shape). `finishAIFallback` merges AI's extraction into `partial` **fill-only**: a
        /// field `partial` already extracted is never overwritten by AI, mirroring the L1→L4 layer
        /// contract.
        case needsAIFallback(bankId: String?, partial: ParseResult?)
    }

    /// Runs everything `parse` does EXCEPT the AI extraction fallback call itself (SEC-332/SEC-333
    /// bounds included) — see `PreAIFallbackOutcome`.
    public func parseBeforeAIFallback(
        rawMessage rawMessageInput: String,
        senderId: String?,
        source: ImportSource
    ) async -> PreAIFallbackOutcome {
        let rawMessage = Self.truncated(rawMessageInput)
        let outcome = await extractCandidate(rawMessage: rawMessage, senderId: senderId, source: source)
        let date: Date?
        switch outcome {
        case .notATransaction:
            return outcome
        case .resolved(let result):
            guard result.status.affectsBalance else { return outcome }
            date = result.date.value
        case .needsAIFallback(_, let partial):
            date = partial?.date.value
        }
        // Reject the entire candidate before batch or single-message ingestion. Returning a
        // dateless result would book it at receipt time. Even a low-confidence row is persisted.
        guard acceptsAlertDate(date, in: rawMessage, source: source) else { return .notATransaction }
        return outcome
    }

    private func extractCandidate(rawMessage: String, senderId: String?, source: ImportSource) async -> PreAIFallbackOutcome {
        if let status = SettlementEvidence.nonMovementStatus(in: rawMessage) {
            return .resolved(ParseResult(
                rawMessage: rawMessage, senderId: senderId,
                bankId: resolver.resolve(senderId: senderId)?.bankId, importSource: source,
                amount: ParsedField(value: Money?.none, confidence: .low),
                direction: ParsedField(value: TransactionDirection?.none, confidence: .low),
                date: ParsedField(value: Date?.none, confidence: .low), status: status
            ))
        }
        if SettlementEvidence.isAdvisoryAlert(rawMessage, source: source) {
            return .notATransaction
        }
        if let receipt = SettlementEvidence.providerReceipt(rawMessage, source: source) {
            return .resolved(ParseResult(
                rawMessage: rawMessage, senderId: senderId, importSource: source,
                amount: ParsedField(value: receipt.amount, confidence: .high),
                direction: ParsedField(value: TransactionDirection?.none, confidence: .low),
                date: ParsedField(value: Date?.none, confidence: .low),
                merchant: ParsedField(value: receipt.name, confidence: .high),
                missingFields: [.direction, .institution]
            ))
        }
        // SEC-333: absolute deadline for this parse, on the monotonic uptime clock (immune to wall-clock
        // changes; the same primitive `RootTabView` uses). Threaded through the synchronous tiers so a
        // pathological message stops the pipeline and degrades to manual entry instead of hanging.
        let deadline = ProcessInfo.processInfo.systemUptime + Self.maxParseWallTime
        // P-08: resolve the sender once, both for the exact-sender parse below and to tell an
        // exact-sender precise match apart from a sender-less content-routed one when stamping
        // provenance — `parseDeterministically` takes the exact-sender branch (and only that branch)
        // whenever `resolver.resolve(senderId:)` is non-nil, so this cheap re-check is authoritative.
        let knownSenderTemplate = resolver.resolve(senderId: senderId)
        // Precise tier, most-specific first: a user-taught custom template (v0.7.9), then a built-in bank
        // template. These match only their own exact layout, so they are the most trustworthy signal and
        // are never second-guessed by the non-transaction classifier below.
        let precise: (result: ParseResult, provenance: ParseProvenance)?
        if let customMatch = customTemplates.lazy
                .compactMap({ $0.extract(rawMessage: rawMessage, senderId: senderId, source: source) }).first {
            precise = (customMatch, .customTemplate)
        } else if let templateMatch = parseDeterministically(rawMessage: rawMessage, senderId: senderId,
                                                             source: source, deadline: deadline) {
            precise = (templateMatch, knownSenderTemplate != nil ? .exactSender : .templateNoSender)
        } else {
            precise = nil
        }
        if let (extracted, provenance) = precise {
            let validated = await validate(extracted.withProvenance(provenance))
            // FIX 7(f): mirrors Android's `ParsingEngine.kt`, which applies its direction override to
            // every deterministic tier's result, custom-template and sender-template alike.
            return .resolved(applyMerchantDirectionOverride(await finish(validated)))
        }

        // PERF-13/PERF-110: normalize + fold the message **once** for the whole fuzzy section. The
        // classifier and the positional heuristic both need `foldArabicForMatch(normalize(rawMessage))`;
        // computing it here lets both reuse it instead of each re-running those two full-string passes.
        let normalized = TemplateRegex.normalize(rawMessage)
        let folded = TemplateRegex.foldArabicForMatch(normalized)

        // No precise match. Before the *fuzzy* paths (the format-agnostic heuristic, then AI) can fabricate
        // a transaction, reject messages that are clearly OTP / promo / marketing (v0.13.7) — a false-
        // positive guard. A genuine bank transaction alert never carries these markers, and a precise
        // template already returned above, so this only suppresses the fuzzy paths' worst failure mode.
        if MessageClassifier.isLikelyNonTransaction(folded: folded) { return .notATransaction }

        // SEC-333: budget spent by the precise/classifier stages — stop before the looser fuzzy tiers add
        // more synchronous work. Degrading to "unrecognized" here is the same safe fallback a genuine
        // no-match takes, never a crash or a fabricated transaction.
        if ProcessInfo.processInfo.systemUptime >= deadline { return .notATransaction }

        // PERF-104: resolve the bank for this sender **once** and reuse it for both the generic tier's
        // drift attribution and the AI fallback's `bankId`, instead of each path re-running the resolver.
        let bankId = resolver.bankId(forSenderId: senderId)

        // Structured bank-agnostic tier (v0.13.8): anchored, medium-capped, and — for a known sender whose
        // precise template just missed (drift) — correctly attributed. Tried before the looser positional
        // heuristic so a label-structured drift is recovered precisely. (It strips a trailing footer
        // before folding, so it keeps its own normalized context rather than sharing the plain one.)
        if let generic = genericTemplate?.parse(rawMessage: rawMessage, senderId: senderId, source: source,
                                                bankId: bankId) {
            // FIX 7(f): same override point as the precise tier above.
            return .resolved(applyMerchantDirectionOverride(await finish(generic.withProvenance(.genericTemplate))))
        }

        // SEC-333: budget check before the positional heuristic (the last synchronous tier). Beyond it
        // only the AI fallback remains, which is `await`-based and so already cooperatively cancellable.
        if ProcessInfo.processInfo.systemUptime >= deadline { return .notATransaction }

        // Format-agnostic heuristic (v0.7.8). Flows through `finish` so a learned category applies to a
        // recovered transaction too. PERF-110: hand the heuristic the context-accepting overload so it
        // reuses the shared normalized+folded form computed above instead of re-running those two passes.
        if let heuristic = heuristicParser?.parse(rawMessage: rawMessage, senderId: senderId, source: source,
                                                  normalizedText: normalized, foldedText: folded) {
            let stamped = heuristic.withProvenance(.heuristic)
            // FIX 6: a heuristic partial that ALREADY clears the "usable" bar — both required fields
            // (amount + direction) present AND overall confidence at/above the AI tier's own review
            // threshold — is resolved exactly as before; AI never gets a turn when the deterministic tier
            // already did well enough. Below the bar (either field missing, or low confidence overall —
            // which also catches the common "no date at all" shape, since `overallConfidence` is the min
            // across amount/direction/date) is exactly the "hard message" AI exists to help with: the
            // audit found this branch used to return `.resolved` unconditionally for ANY partial that
            // recovered just amount OR direction, which starved the AI backstop of every message it was
            // meant to rescue.
            let usable = stamped.amount.value != nil && stamped.direction.value != nil
                && stamped.overallConfidence.score >= Self.aiFallbackReviewThreshold
            if usable {
                // FIX 7(f): same override point as the precise/generic tiers above — Android applies its
                // direction resolver to its Tier 2 (Heuristic) result exactly like this.
                return .resolved(applyMerchantDirectionOverride(await finish(stamped)))
            }
            // Below the bar. Hand the whole staged partial to the AI extraction tier as seed `known:`
            // fields (see the `.needsAIFallback` case above) instead of returning early — but only when AI
            // is actually enabled and available; otherwise this degrades to exactly the pre-FIX-6
            // behaviour (resolve with the partial as-is), so the free tier / AI-off builds are unchanged.
            if mode.runsAIExtractionFallback, aiClient.isAvailable {
                return .needsAIFallback(bankId: bankId, partial: stamped)
            }
            return .resolved(applyMerchantDirectionOverride(await finish(stamped)))
        }

        // Every deterministic/heuristic tier found nothing at all — AI extraction fallback (v0.7.7) is
        // the only remaining option, gated exactly as `parse` always gated it: mode must enable it AND AI
        // must be available. Checking that HERE (not in the caller) means `IngestionService`'s batch path
        // never has to duplicate this gating logic — a `.needsAIFallback` case is always safe to batch.
        guard mode.runsAIExtractionFallback, aiClient.isAvailable else { return .notATransaction }
        return .needsAIFallback(bankId: bankId, partial: nil)
    }

    /// Fan-out half of the batched AI-fallback pass (AI-4): turn a (possibly `nil`) AI extraction into
    /// the SAME finished `ParseResult` the single-message path (`parse`) would produce for a
    /// `.needsAIFallback` outcome — capped confidence, `.aiFallback` provenance, then the learned-
    /// category + AI-categorize tail.
    ///
    /// FIX 6: `partial` (the heuristic tier's own below-the-bar result, or `nil` for a total miss) is
    /// merged **fill-only** — a field `partial` already extracted is NEVER overwritten by AI's value,
    /// mirroring the L1→L4 layer contract ("a later, lower-precision source may only fill an empty slot").
    /// When `partial` is `nil`, this is byte-identical to the pre-FIX-6 behaviour: `nil` when the
    /// extraction is `nil` or lacks the fields a transaction needs (a miss stays a miss). When `partial`
    /// is non-`nil` and AI can't complete the picture either, the partial itself is returned rather than
    /// discarded — nothing the deterministic tier already recovered is ever lost to a failed AI call.
    public func finishAIFallback(
        extraction: AIExtraction?,
        rawMessage: String,
        senderId: String?,
        source: ImportSource,
        bankId: String?,
        partial: ParseResult? = nil
    ) async -> ParseResult? {
        if let extraction, let merged = Self.makeAIFallbackResult(
            extraction: extraction, rawMessage: rawMessage, senderId: senderId, source: source, bankId: bankId,
            partial: partial
        ) {
            guard acceptsAlertDate(merged.date.value, in: rawMessage, source: source) else { return nil }
            return await finish(merged.withProvenance(.aiFallback))
        }
        // AI found nothing new (or found something but the fill-only merge still didn't clear
        // amount+direction) — the partial the heuristic tier already recovered is not lost; it goes
        // through the normal finishing tail exactly as it would have before AI ever got a chance to help.
        if let partial {
            guard acceptsAlertDate(partial.date.value, in: rawMessage, source: source) else { return nil }
            return await finish(partial)
        }
        return nil
    }

    /// Shared finishing step for any extracted result: apply the **deterministic** learned category
    /// first (free-tier, offline), then the optional **AI** categorizer. Ordering matters — a learned
    /// rule sets the category at high confidence, which makes the AI step (gated on a still-low category)
    /// skip, so a learned rule always beats an AI guess.
    private func finish(_ result: ParseResult) async -> ParseResult {
        await categorize(applyLearnedCategory(result))
    }

    // MARK: - Deterministic learned-category step (v0.13.6 — the self-feeding loop's "apply" half)

    /// Attach a learned merchant→category mapping when one exists and the result isn't already
    /// confidently categorized. Pure, synchronous, offline, free-tier — this is how the app categorizes
    /// a recurring merchant on its own without spending an AI call. Emitted at high confidence because a
    /// learned rule came from the user's own repeated corrections (or a vetted cold-start seed).
    private func applyLearnedCategory(_ result: ParseResult) -> ParseResult {
        guard result.category.confidence.level == .low,
              let provider = learnedCategory,
              let categoryId = provider(result) else { return result }
        return result.withCategory(ParsedField(value: categoryId, confidence: .high))
    }

    // MARK: - Optional premium AI step (v0.7.7 — extraction fallback)

    /// At/above this self-assessed AI confidence an extraction is accepted (capped at `.medium` — an AI
    /// extraction is never trusted as much as a regex match); below it, the result is routed to the
    /// review queue. Tunable in one place.
    public static let aiFallbackReviewThreshold = 0.6

    /// Map a recovered AI extraction to a **capped, review-gated** `ParseResult`, or `nil` when the
    /// (merged) result still lacks the fields a transaction needs. Shared by the single-message path
    /// (`parse`, via `finishAIFallback`) and the batched fan-out (`IngestionService.ingest(messages:)`,
    /// also via `finishAIFallback`) so both cap confidence identically — pure and static since it makes
    /// no AI call itself (the AI call already happened; this is only the mapping).
    ///
    /// FIX 6: with a non-`nil` `partial`, this is a **fill-only merge** — every field `partial` already
    /// extracted (amount/direction/date/merchant) is kept EXACTLY as the heuristic tier scored it; AI only
    /// fills a field `partial` left empty. `accountRef`/`balance`/`status`/`needsDeclineConfirmation` are
    /// never AI-extractable at all (`ParsedFieldKind.aiExtractable` — AI has no opinion on them), so they
    /// always carry straight over from `partial` unchanged. `partial == nil` (a total miss) reproduces the
    /// pre-FIX-6 behaviour exactly: every field comes from `extraction`, capped as before.
    private static func makeAIFallbackResult(
        extraction: AIExtraction,
        rawMessage: String,
        senderId: String?,
        source: ImportSource,
        bankId: String?,   // PERF-104: resolved once by `parseBeforeAIFallback`, threaded in instead of re-resolving
        partial: ParseResult? = nil
    ) -> ParseResult? {
        // An AI extraction is advisory. `overallConfidence` derives its level from the *score* (the
        // weakest required field), and the ingestion pipeline routes a `.low` overall to review — so we
        // shape the score, not just the level:
        //   • never reach `.high` (≥0.8): an AI extraction is never trusted as much as a regex match;
        //   • below `aiFallbackReviewThreshold`, force it under the `.medium` line (<0.5) so it routes
        //     to the review queue instead of being accepted silently.
        let aiScore = extraction.confidence.score
        let cappedScore = aiScore >= Self.aiFallbackReviewThreshold ? min(aiScore, 0.79) : min(aiScore, 0.49)
        let level: ConfidenceLevel = cappedScore >= 0.5 ? .medium : .low
        let fieldConfidence = Confidence(level: level, score: cappedScore)

        // Direction is the highest-risk field: a wrong sign double-counts spend. One aggregate AI score
        // must not auto-accept it as fully trusted (ACC-32), so direction is capped at **most `.medium`**
        // (never `.high`) — the transaction is stored but stays inspectable rather than silently trusted.
        // Capping to `.low` instead would force *every* AI-recovered transaction to review, which breaks
        // the ingestion contract that above-threshold AI extractions are stored (just inspectable).
        let directionScore = min(cappedScore, 0.79)
        let directionConfidence = Confidence(level: directionScore >= 0.5 ? .medium : .low, score: directionScore)

        func field<T: Codable & Hashable & Sendable>(_ value: T?) -> ParsedField<T> {
            ParsedField(value: value, confidence: fieldConfidence)
        }

        guard let partial else {
            // Pre-FIX-6 shape: a total miss, nothing to fill around. Unchanged behaviour.
            guard extraction.hasRequiredFields else { return nil }
            return ParseResult(
                rawMessage: rawMessage,
                senderId: senderId,
                bankId: bankId,   // PERF-104: resolved once by `parseBeforeAIFallback`
                importSource: source,
                amount: field(extraction.amount),
                direction: ParsedField(value: extraction.direction, confidence: directionConfidence),
                date: field(extraction.date),
                merchant: ParsedField(value: extraction.merchant,
                                      confidence: extraction.merchant == nil ? Confidence(level: .low, score: 0) : fieldConfidence)
            )
        }

        // Fill-only merge: never let AI overwrite a field the heuristic tier already extracted.
        func fillOnly<T: Codable & Hashable & Sendable>(
            _ existing: ParsedField<T>, aiValue: T?, aiConfidence: Confidence
        ) -> ParsedField<T> {
            if existing.value != nil { return existing }
            return ParsedField(value: aiValue, confidence: aiValue == nil ? Confidence(level: .low, score: 0) : aiConfidence)
        }
        let amount = fillOnly(partial.amount, aiValue: extraction.amount, aiConfidence: fieldConfidence)
        let direction = fillOnly(partial.direction, aiValue: extraction.direction, aiConfidence: directionConfidence)
        let date = fillOnly(partial.date, aiValue: extraction.date, aiConfidence: fieldConfidence)
        let merchant = fillOnly(partial.merchant, aiValue: extraction.merchant, aiConfidence: fieldConfidence)

        // Still not a viable transaction even with AI's help (e.g. AI also came up empty on the field
        // `partial` lacked) — the caller (`finishAIFallback`) falls back to returning `partial` as-is
        // rather than losing it, so returning `nil` here is safe: it never silently drops data.
        guard amount.value != nil, direction.value != nil else { return nil }

        var missingFields = partial.missingFields
        if amount.value != nil    { missingFields.remove(.amount) }
        if direction.value != nil { missingFields.remove(.direction) }
        if date.value != nil      { missingFields.remove(.date) }
        if merchant.value != nil  { missingFields.remove(.merchant) }

        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: partial.bankId ?? bankId,
            importSource: source,
            amount: amount,
            direction: direction,
            date: date,
            merchant: merchant,
            accountRef: partial.accountRef,     // never AI-extractable — carried over untouched
            balance: partial.balance,           // never AI-extractable — carried over untouched
            category: partial.category,
            status: partial.status,             // FIX 7(a): preserves a heuristic-detected reversal
            missingFields: missingFields,
            needsDeclineConfirmation: partial.needsDeclineConfirmation   // FIX 7(b): never lost on merge
        )
    }

    // MARK: - Optional premium AI step (v0.7.2 — extraction validation)

    /// Apply an AI validation verdict to the required fields' confidence. AI is available-gated and
    /// value-free: a *disagreement* lowers that field's confidence to low (so `overallConfidence`
    /// drops and the transaction routes to review); a *confirmation* may raise an already-extracted,
    /// not-yet-high field. The extracted value is never touched — AI never silently overrides regex.
    /// With AI off (or an empty/`nil` verdict) this returns `result` untouched.
    ///
    /// **Coverage note (ACC-24):** `validateExtraction` is honoured only by AI clients that implement
    /// it (e.g. an on-device model). `CloudAIClient` ships no `ai-validate` endpoint and returns `nil`
    /// here, so for the cloud cohort this pass is intentionally inert — the regex result is returned
    /// unchanged rather than cross-checked. This is a safe no-op (it can only *lower* confidence, never
    /// fabricate one), but it means the regex-validation safety net does not fire for cloud-AI users.
    private func validate(_ result: ParseResult) async -> ParseResult {
        guard mode.runsAIValidation, aiClient.isAvailable else { return result }
        guard let verdict = await aiClient.validateExtraction(result), !verdict.isEmpty else { return result }
        return result.replacingRequiredFields(
            amount:    revisedConfidence(of: result.amount,    named: .amount,    per: verdict),
            direction: revisedConfidence(of: result.direction, named: .direction, per: verdict),
            date:      revisedConfidence(of: result.date,      named: .date,      per: verdict)
        )
    }

    /// The field with its confidence revised per the verdict, or `nil` to leave it unchanged. A field
    /// in `disagreements` drops to `.low` (value kept); one in `confirmations` that is present and not
    /// already high rises to `.high`. Disagreement wins over confirmation. Value is never modified.
    private func revisedConfidence<T: Codable & Hashable & Sendable>(
        of field: ParsedField<T>,
        named name: ValidatedField,
        per verdict: ExtractionValidation
    ) -> ParsedField<T>? {
        if verdict.disagreements.contains(name) {
            return field.confidence.level == .low ? nil : ParsedField(value: field.value, confidence: .low)
        }
        if verdict.confirmations.contains(name), field.value != nil, field.confidence.level != .high {
            return ParsedField(value: field.value, confidence: .high)
        }
        return nil
    }

    // MARK: - Optional premium AI step (v0.7.1 — categorization)

    /// Attach an AI category suggestion when — and only when — it can help: AI must be available, and
    /// the deterministic result must not already carry a confident category. AI is advisory, so it
    /// improves an absent/low-confidence category but never overrides one the deterministic path (or
    /// a learned rule, v0.7.5) was already sure about. With AI off this returns `result` untouched.
    private func categorize(_ result: ParseResult) async -> ParseResult {
        guard mode.runsAICategorization, aiClient.isAvailable else { return result }
        guard result.category.confidence.level == .low else { return result }
        guard let suggestion = await aiClient.suggestCategory(for: result, from: categories) else {
            return result
        }
        return result.withCategory(
            ParsedField(value: suggestion.categoryId, confidence: suggestion.confidence)
        )
    }

    // MARK: - Deterministic core

    /// Pure, synchronous, offline parse. No network, no AI, no throwing.
    ///
    /// Routing policy (deliberately conservative, to never mis-attribute a message):
    ///   - **Known sender** → authoritative: only its template may parse the message. If that
    ///     template declines (e.g. an OTP from a real bank), the result is `nil` — we do *not*
    ///     fall through to other banks, because we already know who sent it.
    ///   - **Unknown / absent sender** (e.g. Shortcuts forwarding that puts the sender in the
    ///     body) → try every template; a template returns non-`nil` only when the message matches
    ///     *its own* format, so the first match is a structural match, not a blind guess.
    public func parseDeterministically(
        rawMessage: String,
        senderId: String?,
        source: ImportSource
    ) -> ParseResult? {
        guard let result = parseDeterministically(rawMessage: rawMessage, senderId: senderId,
                                                  source: source, deadline: nil),
              !result.status.affectsBalance || acceptsAlertDate(result.date.value, in: rawMessage, source: source)
        else { return nil }
        return result
    }

    /// Explicit years are authoritative. Leave genuine yearless dates to their existing nearest-year
    /// inference, and keep receipt-time review available only when the alert gives no explicit date.
    func acceptsAlertDate(_ date: Date?, in raw: String, source: ImportSource) -> Bool {
        guard TemplateRegex.contains(raw, pattern: Self.explicitDatePattern) else { return true }
        guard let date else { return false }
        let reference = now()
        let years = source == .statement || source == .csv ? 25 : 5
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .gmt
        guard let earliest = calendar.date(byAdding: .year, value: -years, to: reference) else { return false }
        return date >= earliest && date.timeIntervalSince(reference) <= 48 * 60 * 60
    }

    // Match the numeric, named-month and labelled compact shapes used by the bank templates.
    // A naked eight-digit reference is not a date, nor is the hour in "19-JUN 10:00" a year.
    private static let explicitDatePattern = [
        #"(?<!\d)\d{1,2}[./-]\d{1,2}[./-]\d{2,4}(?!\d)"#,
        #"(?<!\d)\d{4}[/\-]\d{1,2}[/\-]\d{1,2}(?!\d)"#,
        #"\b\d{1,2}[/\s-]+\#(HeuristicParser.monthStem)[a-z]*\.?[/\s,-]+\d{2,4}(?![\d:])"#,
        #"\b\#(HeuristicParser.monthStem)[a-z]*\.?\s+\d{1,2}[\s,]+\d{2,4}(?![\d:])"#,
        #"(?:بتاريخ|\bdate[: ]|\bon)\s*\d{6,8}(?!\d)"#
    ].joined(separator: "|")

    /// SEC-333 — deadline-aware deterministic parse. `deadline` is an absolute `systemUptime` instant;
    /// `nil` means unbounded (the public overload above). The sender-less template scan checks the
    /// deadline **between templates**, so a pathological message can't run the whole template set past
    /// the budget — it stops and returns the best match found so far (or `nil`), which the caller
    /// degrades to review/manual. A known-sender parse runs a single template and needs no check.
    func parseDeterministically(
        rawMessage: String,
        senderId: String?,
        source: ImportSource,
        deadline: TimeInterval?
    ) -> ParseResult? {
        if let template = resolver.resolve(senderId: senderId) {
            return template.extract(rawMessage: rawMessage, senderId: senderId, source: source)
        }

        // Sender-less path (e.g. a Shortcuts forward that put the sender in the body): instead of taking
        // the first template that matches, take the **best**-matching one (v0.13.6). A message can match
        // more than one template's shape (e.g. the shared card-processor alert), and "first in the array"
        // is an accident of ordering — picking the result with the highest required-field confidence,
        // then the most optional fields, is a strict accuracy win. Ties keep the earliest template, so
        // behaviour is unchanged whenever scores are equal.
        var best: (score: Double, optionals: Int, result: ParseResult)?
        // PE-043: a per-template cheap discriminator. Many templates' full `extract` run 7–14
        // fold/regex calls before producing `nil` for a message that was never theirs. Folding the
        // message once here and checking it against each template's distinctive anchor set lets us
        // skip a template's whole `extract` when the message provably can't match it.
        //
        // Safety contract (deterministic-first — "the gate must not change which template wins"):
        // the discriminator may *only* skip a template whose `extract` would have returned `nil`.
        // A template is gated **only** when a `Self.templateAnchors` entry exists for its `bankId`,
        // and that entry is the *union of distinctive tokens across every shape its `extract`
        // accepts*. If the folded message contains none of those tokens, every accepted shape's own
        // anchor guard would fail, so `extract` is guaranteed to decline — skipping is a pure
        // performance win with identical output. A `bankId` with no entry is never gated: it runs
        // `extract` exactly as before, so an un-mapped/new template can never be wrongly skipped.
        let discriminatorFolded = Self.discriminatorFold(rawMessage)
        for template in resolver.templates {
            // SEC-333: budget check between templates. Only the budgeted `parse` path passes a deadline;
            // the public overload passes `nil` (unbounded → byte-identical prior behaviour). On exceed,
            // stop scanning and return the best match found so far — a safe partial result, never a hang.
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { break }
            if Self.discriminatorRejects(bankId: template.bankId, foldedMessage: discriminatorFolded) {
                continue
            }
            guard let result = template.extract(rawMessage: rawMessage, senderId: senderId, source: source) else { continue }
            let score = result.overallConfidence.score
            // PERF-107: compute the optional-field tiebreaker lazily — only when this candidate is in
            // contention (strictly beats, or ties, the current best). A clear loser never pays for it.
            if let current = best {
                if score > current.score {
                    best = (score, Self.optionalFieldsFilled(result), result)
                } else if score == current.score {
                    let optionals = Self.optionalFieldsFilled(result)
                    if optionals > current.optionals { best = (score, optionals, result) }
                }
            } else {
                best = (score, Self.optionalFieldsFilled(result), result)
            }
            // Early-exit on a saturated match (PERF-05): a result with all required fields at the high
            // required-field preset (0.95) cannot be beaten on score by a later template, so stop
            // running the remaining templates' 7–13 regex/normalize calls each. Keeps best-match
            // semantics — any later template could only tie, and ties keep the earlier (already-best)
            // result anyway. A demoted-to-review result (e.g. a foreign-currency card alert, ACC-11)
            // scores below 0.95 and correctly does *not* short-circuit, so the best is still chosen.
            if result.hasRequiredFields,
               score >= BankTemplateConfidence.requiredFieldScore {
                break
            }
        }
        return best?.result
    }

    /// How many of the optional fields (merchant, account ref, balance) a result extracted — the
    /// tiebreaker for template scoring, so a template that recovered the merchant/balance beats one that
    /// only got the required trio at the same confidence.
    private static func optionalFieldsFilled(_ result: ParseResult) -> Int {
        var count = 0
        if result.merchant.value != nil { count += 1 }
        if result.accountRef.value != nil { count += 1 }
        if result.balance.value != nil { count += 1 }
        return count
    }

    // MARK: - PE-043 — sender-less discriminator (cheap pre-`extract` skip)

    /// True when the message provably can't match the template owning `bankId`, so its `extract` can be
    /// skipped. Conservative by construction: only `bankId`s present in `templateAnchors` are ever
    /// gated, and only when the folded message contains **none** of that bank's anchor tokens. Because
    /// each anchor set is the *union* of the distinctive tokens across every shape the template accepts,
    /// "none present" means every shape's own guard would fail — so the skip can never drop a message
    /// the template would actually have parsed. Any `bankId` without an entry returns `false` (never
    /// skipped → identical prior behaviour), which keeps new/un-mapped templates safe by default.
    private static func discriminatorRejects(bankId: String, foldedMessage: String) -> Bool {
        guard let anchors = foldedTemplateAnchors[bankId] else { return false }
        // The message is already folded by the caller; the anchors were folded once at type init
        // (PERF-008 — anchor text is static) with the *same* `discriminatorFold`, keeping
        // Arabic/diacritic/casing matching consistent with how the templates' own guards see the text. A
        // plain substring test is correct here (anchors are literals, not patterns) and far cheaper than
        // compiling a regex per template. Whitespace was collapsed on both sides in `discriminatorFold`
        // so a single-space anchor still matches a message that carried a `\s+` run between tokens.
        return !anchors.contains { foldedMessage.contains($0) }
    }

    /// Fold a string into the space the discriminator compares in: `normalize` + Arabic/case fold, then
    /// collapse every whitespace run to a single space and trim. Applied identically to the message and
    /// each anchor so a literal single-space anchor (`"Avl Bal"`) matches a message that had a multi-space
    /// or NBSP run there — matching the templates' own `\s+`/`alreadyNormalized` matching semantics.
    private static func discriminatorFold(_ text: String) -> String {
        let folded = TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(text))
        return folded.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Per-`bankId` distinctive anchor tokens — the **union across every shape** that template's
    /// `extract` can return a non-`nil` result for. A message must contain at least one of a bank's
    /// anchors for that bank's `extract` to have any chance; if it contains none, every accepted shape's
    /// own guard would fail and `extract` is guaranteed to decline, so skipping it is a pure performance
    /// win with byte-identical output.
    ///
    /// **Conservative on purpose.** This map lists *only* templates where a small set of distinctive
    /// markers provably covers **all** accepted shapes — purchase, decline, AR and EN — so the
    /// superset property is airtight. The Oman SMS-style banks (muscat / nizwa / alizz / dhofar /
    /// meethaq / sohar) are deliberately **omitted**: each also accepts a *balance-only notice* shape
    /// gated on a generic `balance OMR` / `current balance` lead-in (not the transaction verb), so no
    /// short distinctive token is a true superset across their shapes, and their SMS verbs
    /// (`debited`/`credited`) are shared across banks anyway — gating them risks dropping a real parse
    /// for little selectivity. Those banks stay un-gated → exact prior behaviour. (Extending coverage
    /// safely would need each template to expose its own anchors; see notes.)
    private static let templateAnchors: [String: [String]] = [
        // thawani: every accepted shape carries the Mojab/موجب/Thawani brand marker. The Arabic purchase
        // and decline shapes require "موجب"; the English purchase shape is gated on "used successfully
        // for" and the English decline on "Mojab Card"/"Thawani". Their union covers every non-nil path,
        // and none of these tokens appears in another bank's message, so the gate is both safe and
        // selective here.
        "thawani": ["موجب", "Mojab Card", "Thawani", "used successfully for"]
    ]

    /// `templateAnchors` with every anchor pre-folded through `discriminatorFold` **once** at type
    /// init (PERF-008). The anchor text is static, so folding it per `discriminatorRejects` call — once
    /// per template per parse — repeated identical work; caching the folded form makes the gate a plain
    /// substring test. The folded form is byte-identical to what the old per-call `discriminatorFold($0)`
    /// produced, so the skip decisions (and thus which template wins) are unchanged.
    private static let foldedTemplateAnchors: [String: [String]] =
        templateAnchors.mapValues { $0.map(discriminatorFold) }
}
