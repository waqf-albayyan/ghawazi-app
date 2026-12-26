// App Intent / Shortcuts entry point that hands a forwarded SMS body to IngestionService.
import AppIntents
import Foundation
import CryptoKit
import Security
#if canImport(WidgetKit)
import WidgetKit
#endif

// MARK: - Forwarded-message de-chrome (NF-019)

/// Deterministic pre-clean that strips *forwarding chrome* from a message before it reaches the
/// parser, so a forwarded SMS parses identically to one received directly.
///
/// Real forwards arrive wrapped in carrier/relay headers and reply chrome that the bank templates
/// never anchor on: `Fwd:`/`FW:` subject prefixes, "Sent from my iPhone" signatures, `From:`/`Sent:`
/// quoted-header blocks, leading `>` quote markers, and a duplicated "Name<newline>body" pairing when
/// the automation hands over the sender name glued to the body. Stripping these is **deterministic and
/// reversible-safe**: it only removes lines that are *entirely* chrome, never substrings of a real
/// transaction line, so it cannot double-strip genuine content (the existing trailing-noise strip in
/// the engine stays the last word on content). Offline, on-device, free — no AI.
enum ForwardChrome {

    /// One-time-built matchers. `static let` so a backlog forward doesn't recompile these per message.
    private static let leadingPrefixes = ["fwd:", "fw:", "forwarded message", "forward:"]
    private static let signatureLines = [
        "sent from my iphone", "sent from my ipad", "sent from my mobile",
        "get outlook for ios", "sent from yahoo mail", "sent from mail for windows"
    ]
    /// Header lines from a quoted forward block (`From:`, `Sent:`, `To:`, `Subject:`, plus Arabic).
    private static let headerPrefixes = [
        "from:", "sent:", "to:", "subject:", "date:", "cc:", "reply-to:",
        "من:", "إلى:", "الموضوع:", "التاريخ:"
    ]

    /// Strip forwarding chrome. Idempotent: running it on an already-clean (directly received) message
    /// returns it unchanged aside from whitespace trimming, so the forward path and the direct path
    /// converge on the same text.
    static func strip(_ raw: String) -> String {
        var text = raw

        // 1) "----- Forwarded message -----" / "Begin forwarded message:" delimiter blocks: keep only
        //    what follows the LAST such delimiter (the actual forwarded body), if anything does.
        for delimiter in ["begin forwarded message:", "forwarded message", "original message"] {
            if let range = text.range(of: delimiter, options: [.caseInsensitive, .backwards]) {
                let tail = String(text[range.upperBound...])
                if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = tail
                }
            }
        }

        // 2) Line-wise: drop lines that are ENTIRELY chrome (a header, a signature, a bare quote
        //    marker, a dashed separator). A line that merely *contains* a colon is kept — only a
        //    recognized header prefix is dropped — so a real "Amount: OMR 25.500" line survives.
        let kept = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { stripLeadingQuoteMarkers($0) }
            .filter { line in
                let l = line.trimmingCharacters(in: .whitespaces)
                let lower = l.lowercased()
                if l.isEmpty { return true }                                   // keep blanks (rejoined, trimmed later)
                if signatureLines.contains(where: { lower == $0 }) { return false }
                if headerPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
                if l.allSatisfy({ $0 == "-" || $0 == "_" || $0 == "=" }) { return false }  // separator rule
                if leadingPrefixes.contains(where: { lower == $0 }) { return false }       // a lone "Fwd:" line
                return true
            }
            .joined(separator: "\n")

        var cleaned = kept

        // 3) An inline leading "Fwd: " / "FW: " prefix glued to the first content line.
        let trimmedLead = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in leadingPrefixes {
            if trimmedLead.lowercased().hasPrefix(prefix) {
                cleaned = String(trimmedLead.dropFirst(prefix.count))
                break
            }
        }

        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Remove leading `>` / `>>` reply-quote markers (and one following space) from a line.
    private static func stripLeadingQuoteMarkers(_ line: String) -> String {
        var s = Substring(line)
        while let first = s.first, first == ">" {
            s = s.dropFirst()
            if s.first == " " { s = s.dropFirst() }
        }
        return String(s)
    }
}

// MARK: - Sender-allowlist guard (NF-030)

/// Deterministic pre-filter for the forward path: a mis-configured automation can forward an
/// **arbitrary** sender (or a non-bank message) into routing and flood the heuristic/generic tiers
/// with junk. When a *present* sender is **unknown** AND the body carries **no currency/amount
/// anchor**, there is nothing to parse, so we short-circuit to `.unrecognized` early — fewer junk
/// rows, no wasted engine build.
///
/// The escape hatch is deliberate (deterministic-first): an unknown-but-valid sender whose body DOES
/// carry a money anchor (e.g. a brand-new bank we have no template for yet) still flows through to the
/// engine, where the generic/heuristic tiers can attempt it. A KNOWN sender is never blocked here.
enum SenderAllowlistGuard {

    /// Currency tokens and amount keywords that mark a message as plausibly transactional. Kept broad
    /// and money-specific so an OTP / marketing SMS ("your code is 1234") has no anchor and is dropped,
    /// while a real alert ("OMR 25.500 debited" / "تم خصم 25.500 ر.ع") always anchors.
    private static let anchor = try! NSRegularExpression(
        pattern: #"(?i)(?:OMR|USD|AED|SAR|EUR|GBP|KWD|BHD|QAR|ر\.?ع|د\.?[إا]|\brials?\b|\bbaisa\b)|(?:debited|credited|withdrawn|deposited|purchase|payment|refund(?:ed)?|خصم|إيداع|سحب|شراء|دفع)\s*\D{0,8}?\d|\d+\.\d{2,3}"#
    )

    /// Whether the body carries any currency/amount anchor (the content escape hatch).
    static func hasMoneyAnchor(_ body: String) -> Bool {
        let range = NSRange(body.startIndex..<body.endIndex, in: body)
        return anchor.firstMatch(in: body, range: range) != nil
    }

    /// True ⇒ short-circuit to `.unrecognized` without building the engine. Only fires for a *present*
    /// but *unknown* sender whose body has no money anchor; a known sender or an anchored body passes.
    static func shouldShortCircuit(sender: String?, body: String, resolver: SenderResolver) -> Bool {
        guard let sender, !sender.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false   // no sender at all → let the content-matching engine try (unchanged behaviour)
        }
        if resolver.isKnownSender(sender) { return false }   // a launch bank: always parse
        return !hasMoneyAnchor(body)                          // unknown sender + no anchor → drop early
    }
}

// MARK: - Unknown-sender telemetry (NF-029)

/// Counts-only, opt-in, PII-free tally of **unknown** SMS senders that forwarded a message we never
/// had a template for. Drift capture already covers KNOWN banks; this fills the gap so the team learns
/// *which real senders have no template* and can prioritize the next bank to build — data-driven, not
/// guessed.
///
/// PRIVACY (matches the Telemetry posture): the raw sender is **never stored or uploaded**. We keep a
/// salted SHA-256 truncation as the bucket key and only a per-key integer count; the map literally
/// cannot reconstruct the sender. Disabled by default — every call is a no-op until the user opts into
/// telemetry (`Telemetry.isEnabled`), the same consent gate as all other metrics. Local UserDefaults
/// only; the consented uploader (if any) ships counts, never keys-as-text.
enum UnknownSenderTelemetry {

    private static let storageKey = "ghawazi.telemetry.unknownSenders"
    /// SEC-146/SEC-260: the per-install salt is a 256-bit CSPRNG value stored in the **Keychain**
    /// (device-local, backup-excluded), not a predictable UUID string in UserDefaults. It secrets the
    /// hashed bucket keys so they can't be correlated across devices or reversed via a precomputed
    /// sender dictionary. `AfterFirstUnlockThisDeviceOnly` so the background forward path can read it.
    private static let saltService = "net.albayyan.ghawazi.telemetry"
    private static let saltAccount = "unknownSenderSalt"
    private static let lock = NSLock()

    /// Record one unknown-sender forward, bucketed by a salted hash of the normalized sender. No-op
    /// unless telemetry is opted in. `telemetry` is passed in so tests can inject a disabled instance.
    static func record(sender: String?, telemetry: Telemetry, defaults: UserDefaults = .standard) {
        guard telemetry.isEnabled else { return }
        let key = sender?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !key.isEmpty else { return }
        let bucket = hashedBucket(for: key)
        lock.lock(); defer { lock.unlock() }
        var tally = (defaults.dictionary(forKey: storageKey) as? [String: Int]) ?? [:]
        tally[bucket, default: 0] += 1
        defaults.set(tally, forKey: storageKey)
    }

    /// Read-only snapshot of the counts-only tally (hashed bucket → count) for a debug surface.
    static func snapshot(defaults: UserDefaults = .standard) -> [String: Int] {
        (defaults.dictionary(forKey: storageKey) as? [String: Int]) ?? [:]
    }

    /// Salted, truncated SHA-256 of the normalized sender — irreversible, install-scoped.
    private static func hashedBucket(for key: String) -> String {
        let digest = SHA256.hash(data: persistedSalt() + Data(key.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// SEC-146/SEC-260: return the per-install salt, reading it from the Keychain and generating +
    /// persisting a 256-bit CSPRNG value on first use. If the Keychain is unavailable (e.g. locked
    /// before first unlock) we hash with an **ephemeral** random salt for this call rather than
    /// falling back to a weak/predictable value — the tally stays non-reversible either way; at worst
    /// one bucket for that sender doesn't coalesce with later ones.
    /// Process-stable ephemeral fallback salt (generated once per launch, never persisted). Used only when
    /// the Keychain is unavailable, so same-sender records still coalesce within a session instead of each
    /// call getting a fresh salt (which would explode every record into its own bucket).
    private static let ephemeralSalt: Data = randomSalt()

    private static func persistedSalt() -> Data {
        if let existing = loadSaltFromKeychain() { return existing }
        let fresh = randomSalt()
        if storeSaltInKeychain(fresh) { return fresh }
        // Keychain unavailable (e.g. locked before first unlock): use the process-stable ephemeral salt so
        // buckets still coalesce this session. Still non-reversible and never written to disk.
        return loadSaltFromKeychain() ?? ephemeralSalt
    }

    /// 32 bytes from the system CSPRNG. Falls back to `SystemRandomNumberGenerator` (also a CSPRNG)
    /// only if `SecRandomCopyBytes` reports failure, so the salt is never predictable.
    private static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return Data(bytes)
        }
        var rng = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    private static var saltBaseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: saltService,
            kSecAttrAccount as String: saltAccount,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false
        ]
    }

    private static func loadSaltFromKeychain() -> Data? {
        var query = saltBaseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, !data.isEmpty else { return nil }
        return data
    }

    /// Persist the salt device-locally, backup-excluded, readable after first unlock (the background
    /// forward path). Returns whether it is now stored.
    @discardableResult
    private static func storeSaltInKeychain(_ salt: Data) -> Bool {
        var addQuery = saltBaseQuery
        addQuery[kSecValueData as String] = salt
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess || status == errSecDuplicateItem
    }
}

/// Live wiring for automated text intake (the Shortcuts forwarding path, and later CSV/email).
///
/// This is the app's composition root for ingestion. It is kept here, next to its only current
/// caller, rather than in `AppEnvironment` because the intent may run in a **background launch**
/// with no UI/`@StateObject` env alive; it builds its services straight from the shared store.
/// When the UI also begins auto-ingesting, this can move into `AppEnvironment` unchanged.
enum IngestionComposition {

    /// The six launch banks (Stage 2) plus Thawani — a non-launch real template (roadmap #13) for the
    /// frequently-seen موجب/Thawani payment-app card alerts. Mirrors the set the parsing accuracy
    /// harness measures.
    ///
    /// PERF-02: a `static let` (was a computed `var` that rebuilt all 7 structs on every read — the
    /// engine, the sender resolver, and the drift resolver each read it). Templates are stateless value
    /// types, so one shared array is identical in behaviour and built once.
    static let launchTemplates: [BankTemplate] =
        [BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(),
         BankNizwaTemplate(), DhofarTemplate(), SoharInternationalTemplate(),
         ThawaniTemplate(), OmanNetBillTemplate()]  // F1: utility/ROP/gov bill SMS → deterministic tier

    /// The "inbox" account that holds auto-ingested transactions whose sender isn't mapped yet.
    /// `AccountMapper` (v0.3.3) returns this for unknown senders and records them as pending so the
    /// mapping UI can prompt once; mapped senders resolve to their real account.
    static let unassignedAccountId = UUID(uuidString: "B0000000-0000-0000-0000-000000000001")!

    /// Mirrors the launch templates so the intent can tell **drift** (a known bank's message we failed
    /// to parse) from a genuine non-bank message, for the pilot's drift capture (v0.12.2). Declared
    /// BEFORE `sharedMapper` (JI-13): `sharedMapper`'s initializer now reads it (see below), and while
    /// Swift's lazy `static let` evaluation would resolve a forward reference correctly either way,
    /// keeping the textual order matching the dependency makes that explicit rather than incidental.
    static let senderResolver = SenderResolver(templates: launchTemplates)

    /// Sender→account mapping (v0.3.3). Backs the ingestion resolver and powers `AccountMappingView`.
    /// JI-13: injects `senderResolver` so a bank reachable through two different SMS sender ids (SVC-01)
    /// converges on one mapping instead of forking — previously never wired at this production seam.
    static let sharedMapper = AccountMapper(fallbackAccountId: unassignedAccountId, senderResolver: senderResolver)

    /// A verified account reference can route the current inbox event. Only an explicit sender
    /// assignment changes where future messages are sent.
    private static let reattributeByReferenceHook: @Sendable (Transaction, ParseResult) async -> Transaction = { transaction, parseResult in
        let accountStore = AccountStore(modelContainer: PersistenceController.shared.container)
        guard let accounts = try? await accountStore.fetchAll(includeArchived: false) else { return transaction }
        if let explicitlyMapped = sharedMapper.mappedAccountId(for: parseResult),
           accounts.contains(where: { $0.id == explicitlyMapped }) {
            return transaction.withAccountId(explicitlyMapped)
        }
        guard let matched = AccountReferenceAttributor.attribute(result: parseResult, accounts: accounts) else {
            return transaction
        }
        return transaction.withAccountId(matched.id)
    }

    /// Privacy-respecting metrics (v0.11.2). Same UserDefaults store as the UI's `AppEnvironment.telemetry`,
    /// so background forwards and foreground use contribute to one opt-in, counts-only tally.
    static let telemetry = Telemetry()

    /// JI-24 — the concrete "recently skipped as duplicate" recorder (declared in `IngestionService.swift`)
    /// so `ReviewQueueView`'s NF-012 strip has something to show and "Keep it" has something to re-ingest.
    /// `reingest` routes through the shared service's `reinstateAsNew`, which bypasses the ledger/content-
    /// fingerprint gate that dropped it the first time.
    static let skippedDuplicates = SkippedDuplicateStore(reingest: { rawMessage, senderId, source in
        try await IngestionComposition.shared.reinstateAsNew(rawMessage: rawMessage, senderId: senderId, source: source)
    })

    /// JI-09 — make the shared "inbox" a REAL, visible `Account` row instead of a phantom id nothing ever
    /// creates. Idempotent: only inserts when no account with this exact id exists yet, so calling it on
    /// every ingest that lands here is safe. `type: .cash` + the launch OMR currency is a neutral default
    /// for a bucket that isn't tied to any one bank; the user can rename/re-type it like any account.
    static func ensureUnassignedAccountExists(in repository: any AccountRepository) async {
        if (try? await repository.fetch(id: unassignedAccountId)) != nil { return }
        let account = Account(
            id: unassignedAccountId,
            name: String(localized: "account.inbox.name", defaultValue: "Inbox"),
            type: .cash,
            currency: .omr
        )
        try? await repository.insert(account)
    }

    /// JI-09/JI-10: the hook `IngestionService` (and, directly, `QuickAddTransactionIntent`) calls after a
    /// transaction lands in an account — a no-op for every real, mapped account; only does I/O the first
    /// time something lands in the shared inbox.
    private static let ensureAccountExistsHook: @Sendable (UUID) async -> Void = { accountId in
        guard accountId == unassignedAccountId else { return }
        let store = AccountStore(modelContainer: PersistenceController.shared.container)
        await ensureUnassignedAccountExists(in: store)
    }

    /// Process-lifetime service so repeated forwards within one app session dedupe against the
    /// in-memory ledger. Cross-launch idempotency needs a persisted ledger / a store-backed check —
    /// noted as future work in `DuplicateDetector`; not in this microstage's scope.
    ///
    /// The **parser** is a `DynamicParser` so it re-reads cloud access, the on-device-AI toggle, and the user's
    /// custom templates **per ingest** — a newly-taught template or a Settings change takes effect
    /// immediately, not only after the process is relaunched. The service itself (and its dedup ledger
    /// + repository) stays persistent.
    static let shared: IngestionService = {
        let store = TransactionStore(modelContainer: PersistenceController.shared.container)
        return IngestionService(
            parser: DynamicParser(),
            repository: store,
            resolveAccountId: sharedMapper.asResolver,
            // JI-06: load + persist the dedup ledger across relaunches. Previously omitted here, so the
            // ledger lived ONLY in memory: an app/background-launch kill forgot everything it had seen,
            // and a re-forwarded SMS after that was ingested a second time (double-counted spend) instead
            // of recognized as a duplicate — even though `DuplicateLedgerStore` existed and was tested, it
            // had zero real call sites before this line.
            ledger: DuplicateLedgerStore.load(),
            persistDuplicateLedger: { DuplicateLedgerStore.save($0) },
            // Balance reconciliation (v0.13.7): load the persisted running balance and save it back after
            // each ingest, so the corroboration chain survives relaunches.
            balanceLedger: BalanceLedgerStore.load(),
            persistBalanceLedger: { BalanceLedgerStore.save($0) },
            ensureAccountExists: ensureAccountExistsHook,
            // LP-5 (design decision A): a parse that recovered an amount or a direction but not both is
            // staged in the file-backed `PendingParseStore` instead of forced into a `Transaction`.
            stagePendingParse: { PendingParseStore.record($0) },
            unstagePendingParse: { PendingParseStore.removeByKey($0) },
            // Bank-balance-supersedes-ledger (founder requirement, 2026-07-31): wire the four seams
            // `IngestionService` already exposes (previously left at their no-op defaults). A fresh
            // `AccountStore` per lookup mirrors `ensureAccountExistsHook` immediately above — it's a thin
            // `@ModelActor` wrapper over the shared container, not a new persistent connection.
            lookupAccount: { id in
                try? await AccountStore(modelContainer: PersistenceController.shared.container).fetch(id: id)
            },
            // The shared "inbox" account is the ambiguous/unmapped fallback — never eligible for the
            // bank-balance-vs-ledger comparison (see `reconciledNoPersist`'s `fallbackAccountId` guard).
            fallbackAccountId: unassignedAccountId,
            recordBalanceAdjustment: { BalanceAdjustmentAlertStore.append($0) },
            recordBalanceHistoryPoint: { accountId, balance, date in
                BalanceHistoryStore.append(accountId: accountId, balance: balance, date: date)
            },
            reattributeByReference: reattributeByReferenceHook
        )
    }()

    /// LP-5 — the concrete `PendingParseProviding` conformer backing the review queue's staged-partial
    /// section, mirroring `skippedDuplicates` immediately above. Routes completion through `shared`
    /// (`IngestionService.completeStaged`) so dedup/account-mapping/reconciliation fire normally.
    static let pendingParses = PendingParseReviewProvider(ingestion: shared)

    /// Builds a fresh `ParsingEngine` from the **current** persisted state on every parse, so background
    /// ingestion never runs against a frozen access / AI-toggle / custom-template snapshot.
    struct DynamicParser: MessageParser {

        /// PERF-077: the learner snapshot for the in-flight parse. The cached engine's `learnedCategory`
        /// closure reads this task-local instead of capturing a learner at construction, so a correction
        /// still takes effect on the next forward even when the engine object itself is reused. `nil`
        /// outside a forward (tests / future foreground), in which case the closure returns no rule —
        /// the engine then falls back to its deterministic/AI categorization exactly as before.
        @TaskLocal static var resolvedLearner: RuleLearner?

        /// FIX 7(f): the merchant-direction-override snapshot for the in-flight parse — mirrors
        /// `resolvedLearner` immediately above. The cached engine's `merchantDirectionOverride` closure
        /// reads this task-local instead of capturing a resolver at construction, so a newly pinned/edited
        /// override still takes effect on the very next forward even though the engine object itself is
        /// reused. `nil` outside a forward (tests / future foreground), in which case the closure applies
        /// no override — unchanged behaviour for any caller that never binds this.
        @TaskLocal static var resolvedDirectionResolver: MerchantDirectionResolver?

        /// PERF-01: the immutable engine inputs — the sender-routed templates and the two deterministic
        /// fallback tiers — are stateless value types that never change at runtime, so they are built
        /// **once** for the process instead of re-constructed on every parse. The per-parse parts (the
        /// consent-aware AI client, the user's custom templates, the learner) stay re-read so a Settings
        /// change / newly-taught template / correction still takes effect immediately.
        private static let heuristicParser = HeuristicParser()      // deterministic format-agnostic fallback (v0.7.8)
        private static let genericTemplate = GenericBankTemplate()  // anchored bank-agnostic tier (v0.13.8)

        // Cache the local parser by capability, user preferences and custom templates.
        // Learned rules and direction overrides are resolved again for every message.
        private struct EngineKey: Equatable {
            let capability: OnDeviceModelCapability
            let aiEnabled: Bool
            let customTemplateSignature: Int
            /// P-03: the speed-vs-accuracy preference — was never read here, so every background
            /// parse silently ran `.maximumAccuracy` (`ParsingEngine`'s default) regardless of what the
            /// user picked in Settings.
            let parsingMode: ParsingMode
        }
        private static let engineCacheLock = NSLock()
        private static var cachedEngineKey: EngineKey?
        private static var cachedEngine: ParsingEngine?

        /// A cheap, stable signature of the custom-template set: count + each id hashed in order. Two
        /// reads with the same taught templates produce the same value; teaching/removing one changes it.
        private static func signature(of templates: [CustomTemplate]) -> Int {
            var hasher = Hasher()
            hasher.combine(templates.count)
            for t in templates { hasher.combine(t.id) }
            return hasher.finalize()
        }

        /// P-03: `FeatureFlags` persists the user's parsing-mode preference via
        /// `@AppStorage("ghawazi.parsingMode")` but — unlike `persistedAIEnabled`/`persistedTier` — has no
        /// `nonisolated` static reader a background caller (this one) can use without a live, MainActor
        /// instance. Mirrors the same UserDefaults key/default `FeatureFlags.parsingMode` uses, so it
        /// reads exactly what Settings wrote. `FeatureFlags.swift` belongs to a different ownership scope
        /// than ingestion, so the read is duplicated here rather than adding a new API there.
        private static func persistedParsingMode(defaults: UserDefaults = .standard) -> ParsingMode {
            ParsingMode(rawValue: defaults.string(forKey: "ghawazi.parsingMode") ?? "") ?? .balanced
        }

        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? {
            let aiEnabled = FeatureFlags.persistedAIEnabled()
            let parsingMode = Self.persistedParsingMode()
            // OPT-004: user-taught templates (v0.7.9) PLUS Advanced #113 field-mapping presets, which
            // compile to CustomTemplates and were previously built but never fed to the engine. Combined
            // into one array so the engine-cache signature (below) tracks preset changes too, not just
            // custom-template changes.
            let customTemplates = CustomTemplateStore.load() + FieldMappingPresetStore.templates()

            // PERF-03/PERF-077: decode the learner **once** here and bind it as a task-local for the
            // duration of this parse. The cached engine's `learnedCategory` closure reads the task-local,
            // so the snapshot is per-ingest (a correction still takes effect on the next forward) WITHOUT
            // re-decoding per result and WITHOUT forcing an engine rebuild.
            let learner = LearnedRuleStore.loadLearner()
            // FIX 7(f): load the user's pinned merchant→direction overrides fresh per parse, mirroring
            // `learner` immediately above — bound as a task-local so the cached engine's closure applies
            // whatever is current right now, not whatever was current when the engine was last built.
            let directionResolver = MerchantDirectionResolver(overrides: MerchantDirectionOverrideStore.load())
            let engine = Self.engine(aiEnabled: aiEnabled, customTemplates: customTemplates,
                                     parsingMode: parsingMode)
            return try await Self.$resolvedLearner.withValue(learner) {
                try await Self.$resolvedDirectionResolver.withValue(directionResolver) {
                    try await engine.parse(rawMessage: rawMessage, senderId: senderId, source: source)
                }
            }
        }

        /// PERF-077: return the cached engine for `(model capability, aiEnabled, customTemplateSignature, parsingMode)`,
        /// building (and memoizing) a fresh one only when one of those changed. A batch automation
        /// forwarding N messages then assembles the engine object graph (+ AI client) **once** instead of N
        /// times in a memory-tight background launch. Thread-safe: the lock guards the read-check-write so
        /// two concurrent background forwards can't race the cache.
        static func engine(aiEnabled: Bool, customTemplates: [CustomTemplate],
                           parsingMode: ParsingMode = .maximumAccuracy) -> ParsingEngine {
            let capability = OnDeviceModelCapabilityProbe.current()
            let key = EngineKey(capability: capability, aiEnabled: aiEnabled,
                                customTemplateSignature: signature(of: customTemplates), parsingMode: parsingMode)
            engineCacheLock.lock(); defer { engineCacheLock.unlock() }
            if cachedEngineKey == key, let engine = cachedEngine { return engine }

            let engine = ParsingEngine(
                resolver: IngestionComposition.senderResolver,    // PERF-01: shared, built once
                aiClient: EntitlementService.makeAIClient(
                    userEnabled: aiEnabled, deviceCapable: capability
                ),
                // FIX 5: the frozen category catalog (`SampleData.categories` — "used by previews/dev
                // builds and injected into the category picker until a real category store exists", per
                // its own doc comment; it IS the production category source today). Without this, the
                // engine's `suggestCategory` step always saw an empty candidate list and could never fire
                // — the ai-categorize path was silently dead on every real forward.
                categories: SampleData.categories,
                mode: parsingMode,   // P-03: honor the user's speed-vs-accuracy preference
                heuristicParser: Self.heuristicParser,
                genericTemplate: Self.genericTemplate,
                customTemplates: customTemplates,
                // Self-feeding loop (v0.13.6): apply learned (and cold-start-seeded) merchant→category
                // mappings deterministically. PERF-077: the snapshot is read from the per-parse
                // task-local so caching the engine doesn't freeze the learner — `nil` outside a forward
                // simply yields no learned rule (the engine then categorizes deterministically/with AI).
                learnedCategory: { result in
                    DynamicParser.resolvedLearner?.category(forMerchant: result.merchant.value ?? "")
                },
                // FIX 7(f): apply the user's pinned merchant→direction overrides (Advanced #111) — wired
                // into the iOS engine at the same tiers Android's `ParsingEngine.kt` applies its own
                // `MerchantDirectionResolver` (every deterministic tier, never the AI fallback). PERF-227
                // parity with Android: the snapshot is read from the per-parse task-local, so caching the
                // engine doesn't freeze a stale override set.
                merchantDirectionOverride: { result in
                    DynamicParser.resolvedDirectionResolver?.apply(to: result) ?? result
                }
            )
            cachedEngineKey = key
            cachedEngine = engine
            return engine
        }
    }
}

/// The canonical iPhone automation path: an iOS Shortcut (typically a "Message received"
/// automation) forwards a bank SMS body into the app, which parses and stores it with no taps.
///
/// `openAppWhenRun = false` keeps it fully background — the founder-tested headline workflow is
/// "SMS arrives → transaction appears", with no manual steps. The intent returns a short spoken/
/// shown summary so the automation can confirm what happened.
struct ForwardMessageIntent: AppIntent {

    static var title: LocalizedStringResource = "Add Transaction from Bank Message"
    static var description = IntentDescription("Parses a forwarded bank SMS and saves the transaction.")
    /// Run silently in the background; no UI, no taps.
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Message", description: "The bank SMS body to record.")
    var message: String

    /// Optional SMS sender (e.g. "BankMuscat"). When the automation can provide it, it routes the
    /// message straight to that bank's template; when absent, the engine matches by content.
    @Parameter(title: "Sender")
    var sender: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Save transaction from \(\.$message)")
    }

    /// SEC-259: upper bound on the raw forwarded text. A real bank SMS (or an email forward wrapping
    /// one) is at most a few hundred characters; anything vastly larger is a mis-configured automation
    /// or a giant-payload abuse attempt. We reject it whole rather than truncate — truncating could
    /// corrupt a parse — before any de-chrome / engine work runs in a memory-tight background launch.
    static let maxMessageLength = 16_384

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        // SEC-259: reject an over-long payload up front, before de-chrome / parsing allocate against it.
        guard message.count <= Self.maxMessageLength else {
            return Self.reply("That message is too long to add.")
        }

        // Real forwards arrive with stray whitespace, and an automation can fire with an empty body.
        // NF-019: strip forwarding chrome (Fwd:/signature/quoted-header/relay noise) FIRST so a
        // forwarded SMS parses identically to a directly received one.
        let body = ForwardChrome.strip(message)
        let cleanSender = sender?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !body.isEmpty else {
            return Self.reply("No message to add.")   // not an error — nothing to do
        }

        if OnboardingState.receiveShortcutTest(body) {
            return Self.reply(String(localized: "setupAutomation.test.received"))
        }

        // D-05: a locked-device cold start can leave `PersistenceController` running on a throwaway
        // in-memory container (the real on-disk store was never touched). Ingesting into it would
        // silently "succeed" and reply as if saved, then evaporate the moment this process exits — the
        // opposite of the offline-first guarantee this intent exists to provide. Bail out with the SAME
        // retryable reply the catch-block below uses, so the Shortcuts automation (or the user
        // re-forwarding) tries again once the device unlocks and the real store opens.
        guard !PersistenceController.isEphemeralFallback else {
            return Self.reply("Couldn't save right now — please try forwarding it again.")
        }

        let (outcome, bank): (IngestionService.Outcome, BankTemplate?)
        do {
            (outcome, bank) = try await Self.process(body: body, sender: cleanSender)
        } catch {
            // Never hard-fail the automation: a transient store error must come back as a clear,
            // retryable message rather than an opaque Shortcuts failure with no guidance.
            return Self.reply("Couldn't save right now — please try forwarding it again.")
        }

        return Self.reply(Self.summary(for: outcome, bankName: bank?.displayName))
    }

    /// Process ONE already-de-chromed message: apply the sender-allowlist guard
    /// (NF-030), ingest, then record telemetry + drift. Returns the outcome and the resolved bank (for
    /// the summary).
    static func process(body: String, sender: String?)
        async throws -> (IngestionService.Outcome, BankTemplate?) {

        let resolver = IngestionComposition.senderResolver
        let bank = resolver.resolve(senderId: sender)

        // NF-030: a present-but-unknown sender whose body has no currency/amount anchor is junk from a
        // mis-configured automation. Short-circuit to `.unrecognized` BEFORE building the engine — and
        // count the unknown sender (NF-029) so the bank backlog is data-driven. The content-anchor
        // escape hatch keeps a brand-new-but-valid bank (anchored money text) flowing to the engine.
        if SenderAllowlistGuard.shouldShortCircuit(sender: sender, body: body, resolver: resolver) {
            UnknownSenderTelemetry.record(sender: sender, telemetry: IngestionComposition.telemetry)
            let unrecognized = IngestionService.Outcome.unrecognized
            IngestionComposition.telemetry.record(ingestion: unrecognized)
            return (unrecognized, nil)
        }

        let outcome = try await IngestionComposition.shared.ingest(
            rawMessage: body, senderId: sender, source: .shortcutsSMS
        )

        IngestionComposition.telemetry.record(ingestion: outcome)   // v0.11.2 (no-op unless opted in)
        Self.recordDriftAndUnknown(outcome: outcome, body: body, sender: sender, bank: bank)

        // JI-24: a message the pipeline just collapsed to `.duplicate` is recorded so NF-012's
        // "recently skipped" strip has something to show, and "Keep it" has something to recover.
        if case .duplicate = outcome {
            await IngestionComposition.skippedDuplicates.record(
                rawMessage: body, senderId: sender, source: .shortcutsSMS,
                summary: Self.skippedSummary(body: body, sender: sender)
            )
        }

        // J5-05: refresh the widget snapshot after a genuine store, mirroring
        // `QuickAddTransactionIntent`'s post-insert publish block — without this, a forward through
        // THIS intent (the app's headline "no taps" path) never updates the widget until the next
        // foreground refresh.
        switch outcome {
        case .stored(let tx), .storedForReview(let tx, _):
            OnboardingState.recordShortcutCapture()
            guard tx.status.affectsBalance,
                  let account = try? await AccountStore(modelContainer: PersistenceController.shared.container).fetch(id: tx.accountId),
                  account.currency == tx.amount.currency else { break }
            await Self.refreshWidgetSnapshotIfUnlocked()
            // Alerts — the ingestion half. This is the moment the product's "automation" promise pays
            // off: a transaction landed with no taps, and the large-transaction / unusual-spend / salary
            // alerts exist precisely to tell the user about it. The engine was fully built with a hook
            // documented as "wire this from ingestion" and nothing ever called it, so seven live Settings
            // toggles requested OS permission and could never fire.
            await Self.evaluateAlerts(for: tx)
        // NOT wired: the duplicate-skipped alert. `NotificationService.notifyDuplicateSkipped` needs the
        // `Transaction` that was skipped, but a duplicate is by definition never stored — `Outcome
        // .duplicate` carries nothing, and the NF-012 "recently skipped" record keeps only a display
        // summary string, not a row. Surfacing it would mean widening `Outcome` to carry the parsed-
        // but-discarded transaction. Left alone rather than faked.
        case .duplicate, .unrecognized:
            break
        }

        return (outcome, bank)
    }

    /// JI-24: a best-effort, display-only summary for the "recently skipped" strip. Re-derives it by
    /// running the SAME sender-routed template extraction the live pipeline used (no store write, no
    /// AI) rather than threading a `ParseResult` through `IngestionService.Outcome.duplicate` (which
    /// carries none) — this is purely cosmetic, so a missed/blank summary never affects dedupe or storage.
    private static func skippedSummary(body: String, sender: String?) -> String {
        guard let template = IngestionComposition.senderResolver.resolve(senderId: sender),
              let result = template.extract(rawMessage: body, senderId: sender, source: .shortcutsSMS),
              let amount = result.amount.value, let direction = result.direction.value else {
            return String(localized: "ingestion.skippedDuplicate.summary.fallback", defaultValue: "Duplicate message")
        }
        let sign = direction == .credit ? "+" : "-"
        var parts = [sign + amount.displayString(showCode: true)]
        if let merchant = result.merchant.value, !merchant.isEmpty { parts.append(merchant) }
        return parts.joined(separator: " · ")
    }

    /// J5-05 — publish the widget snapshot after a successful ingest, mirroring
    /// `QuickAddTransactionIntent`'s PE-084 block.
    ///
    /// JI-17: gates on the AUTHORITATIVE Keychain-backed lock flag (`KeychainAppLockEnabledStore`), not
    /// the plaintext `UserDefaults` mirror (`AppLockService.enabledDefaultsKey`) — SEC-258's whole point
    /// is that a background intent must not read the full ledger and publish real balances to the App
    /// Group while the lock is engaged, and only the Keychain-backed flag is the source of truth for
    /// that (the UserDefaults mirror can lag or be cleared independently).
    private static func refreshWidgetSnapshotIfUnlocked() async {
        #if canImport(WidgetKit)
        let container = PersistenceController.shared.container
        await WidgetSnapshotWriter.refreshAfterIntent(
            accounts: AccountStore(modelContainer: container),
            transactions: TransactionStore(modelContainer: container))
        #endif
    }

    /// Evaluate the per-transaction alerts (large / unusual-spend / salary) for a just-ingested row.
    ///
    /// Runs in a background App-Intent launch with no `AppEnvironment`, so it builds the service the same
    /// way `refreshWidgetSnapshotIfUnlocked` builds its stores. Every decision is independently gated
    /// inside `NotificationService` by the user's per-alert toggle AND OS permission — this call is a
    /// silent no-op for anyone who hasn't opted in, so it is safe on the shared automatic path.
    ///
    /// Unlike the widget snapshot, this is NOT gated on the app-lock: a notification is transient and iOS
    /// applies the user's own "Show Previews" policy to it, whereas the widget snapshot is a persistent
    /// surface readable without any authentication. Gating alerts on the lock would also defeat the
    /// feature outright — bank messages arrive precisely while the phone is locked.
    @MainActor
    private static func evaluateAlerts(for tx: Transaction) async {
        let service = NotificationService(preferences: NotificationPreferences())
        let store = TransactionStore(modelContainer: PersistenceController.shared.container)
        // `unusualSpend` compares against the user's recent same-currency debits; the engine does the
        // statistics, this just supplies the population and excludes the subject row.
        let history = ((try? await store.fetchAll()) ?? [])
            .filter { $0.id != tx.id && $0.direction == .debit && $0.amount.currency == tx.amount.currency }
        // Feature B enrichment: resolve display names so the "transaction landed" / "needs review"
        // notification reads "OMR 25.500 at Carrefour · Bank Muscat · Groceries" instead of a generic
        // "your account" with no category. Both are best-effort, caller-resolved strings — `nil` on any
        // miss degrades to the SAME generic copy `NotificationDecisionEngine` already used before this,
        // never a crash/blocking failure. PRIVACY: `NotificationService.evaluateIngested` independently
        // computes `isSensitiveAccount` from `HiddenAccountStore`/`CategoryPrivacyLockStore` and, when
        // true, `makeContent` discards `accountName`/`categoryName` (and every other decision argument)
        // in favor of neutral masked copy — passing real names here never defeats that gate; it only
        // supplies richer text for the NON-sensitive case the gate already allows through.
        //
        // Last-4 privacy (feature request, 2026-07-31): plain `.name`, NEVER `.displayNameWithReference`
        // — a system notification can render on the lock screen where anyone can read it, so the last-4
        // digits the user set for parser-matching (`Account.maskedReference`) must never leave the device
        // through this surface, sensitive account or not. `UntrackedBalanceAlertBanner`, which shows
        // `displayNameWithReference`, is a different, in-app-only surface behind the user's own
        // authentication and is unaffected by this.
        let accountStore = AccountStore(modelContainer: PersistenceController.shared.container)
        let accountName = (try? await accountStore.fetch(id: tx.accountId))?.name
        // FIX 5 (this file): `SampleData.categories` is the frozen catalog that IS the production category
        // source today — same lookup the parsing engine itself uses for `suggestCategory`.
        let categoryName = tx.categoryId.flatMap { categoryId in
            SampleData.categories.first { $0.id == categoryId }?.localizedName()
        }
        await service.evaluateIngested(
            tx,
            history: history,
            // nil → NotificationService resolves the user's configured threshold for this currency.
            largeThreshold: nil,
            expectedSalary: Self.expectedSalary(),
            accountName: accountName,
            categoryName: categoryName
        )
    }

    /// The user's stated monthly pay as `Money`, or nil when no salary profile is set (then the salary
    /// alert simply never fires). `SalaryStore` is an `ObservableObject`, so it is read on the main actor.
    @MainActor
    private static func expectedSalary() -> Money? {
        guard let profile = SalaryStore().profile else { return nil }
        return Money(amountMinor: profile.amountMinor, currency: profile.currency)
    }


    /// Post-ingest bookkeeping for an unreadable message: drift capture for a KNOWN bank (v0.12.2 /
    /// v0.13.7), or the counts-only unknown-sender tally (NF-029) when the sender isn't one of ours.
    private static func recordDriftAndUnknown(
        outcome: IngestionService.Outcome, body: String, sender: String?, bank: BankTemplate?
    ) {
        guard case .unrecognized = outcome else { return }
        if let bank {
            // Drift capture (v0.12.2): an unreadable message from a KNOWN bank is format drift, not a
            // non-bank message. Name the bank so the tester reports a redacted sample, and count it.
            IngestionComposition.telemetry.recordKnownSenderUnparsed()
            // Drift self-heal (v0.13.7): capture this KNOWN bank's unreadable message so the user can
            // teach a template for its (drifted) format, which then parses it on its own next time.
            DriftCaptureStore.record(rawMessage: body, senderId: sender, bankId: bank.bankId)
        } else {
            // NF-029: an UNKNOWN sender we never had a template for — record a PII-free hashed tally so
            // the next bank to build is data-driven (no-op unless telemetry is opted in).
            UnknownSenderTelemetry.record(sender: sender, telemetry: IngestionComposition.telemetry)
        }
    }

    /// Build the intent's value+dialog result from a single message (the two must agree).
    private static func reply(_ message: String) -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        .result(value: message, dialog: "\(message)")
    }

    /// Maps an ingestion outcome to a short, human confirmation string. Pure, so it is unit-tested
    /// directly; the wording is what the Shortcut speaks/shows back to the user. `bankName` is set only
    /// for drift (a known bank's unreadable message), to nudge a redacted report.
    static func summary(for outcome: IngestionService.Outcome, bankName: String? = nil) -> String {
        switch outcome {
        case .stored(let tx):
            return "Saved \(amountPhrase(tx))."
        case .storedForReview(let tx, _):
            return "Saved \(amountPhrase(tx)) — flagged for review."
        case .duplicate:
            return "Already recorded — skipped."
        case .unrecognized:
            if let bankName {
                return "Couldn't read that \(bankName) message — please report it so we can fix the format."
            }
            return "Couldn't read that message. You can add it manually."
        }
    }

    /// Signed, currency-formatted amount, e.g. "-OMR 25.500" / "+OMR 1500.000".
    private static func amountPhrase(_ tx: Transaction) -> String {
        let sign = tx.direction == .credit ? "+" : "-"
        return "\(sign)\(tx.amount.formatted())"
    }
}

/// Makes the intent discoverable from Shortcuts / Siri / Spotlight without manual setup.
///
/// AC-070: phrases are **bilingual (en + ar)** — an Arabic-first app must be discoverable in Arabic.
/// Every phrase contains `\(.applicationName)` (Apple requires the app name in a trigger phrase) and
/// the set stays well within Apple's per-intent phrase cap. The user-facing `shortTitle` is resolved
/// through `String(localized:)` so it follows the app language; a missing key renders the key rather
/// than breaking the build. Full per-locale phrase translation is normally supplied via an
/// `AppShortcuts.strings` string catalog keyed by these phrases — added here as inline bilingual
/// literals so Arabic discoverability ships now without a separate catalog wiring step.
struct GhawaziAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ForwardMessageIntent(),
            phrases: [
                "Add a transaction to \(.applicationName)",
                "Log a bank message in \(.applicationName)",
                "أضف معاملة إلى \(.applicationName)",
                "سجّل رسالة بنكية في \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource("Add Transaction"),
            systemImageName: "tray.and.arrow.down"
        )
        AppShortcut(
            intent: QuickAddTransactionIntent(),
            phrases: [
                "Quick add a transaction to \(.applicationName)",
                "Log a quick expense in \(.applicationName)",
                "إضافة سريعة لمعاملة في \(.applicationName)",
                "سجّل مصروفاً سريعاً في \(.applicationName)"
            ],
            shortTitle: LocalizedStringResource("Quick Add"),
            systemImageName: "plus.circle"
        )
    }
}
