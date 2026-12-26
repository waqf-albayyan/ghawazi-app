// Single entry point for incoming data: Shortcuts-forwarded messages and manual entry.
import Foundation

/// The one choke point every automated intake path flows through:
/// **raw text → parse → dedupe → store → route low-confidence to review.**
///
/// Concentrating intake here means Shortcuts forwarding (v0.3.2), CSV import (v0.3.4), and any
/// future source inherit identical dedupe, storage, and review behaviour — no path can quietly
/// diverge. Manual entry (v0.3.1) builds a `Transaction` directly and does not need the parse step,
/// so it stores through the repository on its own; everything that arrives as *text* comes here.
///
/// **Offline + deterministic.** The injected parser is `ParsingEngine`, the regex-only pipeline;
/// ingestion makes no network or AI call and is fully usable on the free tier. Premium AI augments
/// the parser in Stage 7 behind its own flag — this service is unchanged by it.
///
/// **Accept-with-confidence policy** (PROJECT_DESCRIPTION): a parsed transaction is *always* stored
/// so it is immediately queryable. High/medium confidence is accepted quietly; low confidence is
/// stored *and* a `ReviewItem` is raised alongside it. Nothing is discarded for being uncertain —
/// review only refines what is already there.
///
/// An `actor` because it owns mutable dedupe state (`DuplicateLedger`) shared across concurrent
/// intake calls, and its repository collaborator is already async-isolated.
public actor IngestionService {

    /// Deterministic parser (regex templates). `MessageParser`-typed so it stays swappable and AI-free.
    private let parser: MessageParser
    /// Where stored transactions land. Protocol-typed so tests can use any backend.
    private let repository: TransactionRepository
    /// Compatibility cache and non-movement suppression. Only the journal plus a
    /// matching stored row can veto a new SwiftData capture.
    private var ledger: DuplicateLedger
    private let persistDuplicateLedger: @Sendable (DuplicateLedger) -> Void
    /// Running-balance memory for **reconciliation** (v0.13.7): when a message's stated balance equals
    /// `prior_balance ∓ amount`, the parse is corroborated and boosted to high confidence. Persisted via
    /// `persistBalanceLedger` so the chain survives relaunches.
    private var balanceLedger: BalanceLedger
    private let persistBalanceLedger: @Sendable (BalanceLedger) -> Void
    /// Maps a parsed message to the account it belongs to.
    ///
    /// At v0.3.0 there is no sender→account mapping yet — that is v0.3.3 (`AccountMapper`). Callers
    /// inject a trivial resolver (typically a constant "inbox" account); v0.3.3 swaps in real mapping
    /// without touching this pipeline. Kept as an injected seam so account logic never leaks into the
    /// ingestion choke point.
    private let resolveAccountId: @Sendable (ParseResult) -> UUID

    /// JI-09 — best-effort hook so the account a message resolves to actually exists as a visible
    /// `Account` row before/around the insert (the unmapped "inbox" account otherwise has no row and
    /// never appears in the Accounts tab). Defaults to a no-op so every existing caller/test keeps
    /// compiling unchanged; the production composition (`IngestionComposition`) injects the real,
    /// idempotent "create the Inbox account if missing" implementation.
    private let ensureAccountExists: @Sendable (UUID) async -> Void

    /// LP-5 (design decision A) — a parse that recovered an amount or a direction but not both cannot
    /// become a `Transaction` (both fields are non-optional invariants dozens of readers depend on); it is
    /// staged here instead. Defaults to a no-op, matching `persistDuplicateLedger`/`persistBalanceLedger`
    /// above, so every existing caller/test keeps compiling and behaving unchanged; the production
    /// composition injects `PendingParseStore.record`.
    private let stagePendingParse: @Sendable (PendingParse) -> Void
    /// The mirror of `stagePendingParse`: called when a message that WAS staged now produces a real
    /// transaction (the same message re-forwarded after a parser update now parses completely), so the
    /// stale staged entry doesn't linger next to the transaction it was superseded by. Keyed by
    /// `PendingParse.key(for:)`, not the `ParseResult` itself, so callers never need a live `PendingParse`
    /// to clear one. Defaults to a no-op.
    private let unstagePendingParse: @Sendable (_ key: String) -> Void

    /// Bank-balance-supersedes-ledger (founder requirement, 2026-07-31) — best-effort account lookup so
    /// the reconciler can check account TYPE (a credit card's balance is a liability, not cash; see
    /// `BankBalanceReconciler.isEligible`). Defaults to a no-op (`{ _ in nil }`) so every existing caller/
    /// test keeps compiling unchanged; the production composition should inject a real `AccountStore`
    /// lookup (see `hubNeeds` in this file's doc comment / the feature's report-back).
    private let lookupAccount: @Sendable (UUID) async -> Account?
    /// The account id that means "unmapped / ambiguous" — the shared inbox `AccountMapper.resolveForIngestion`
    /// falls back to when a message's sender/reference doesn't map to exactly one real account.
    /// `nil` (the default) disables the ambiguous-account guard for callers/tests that don't model an
    /// inbox account at all; the production composition should inject `AccountMapper.fallbackAccountId`.
    private let fallbackAccountId: UUID?
    /// Records a detected bank-vs-ledger disagreement as a dismissible, auditable warning. Defaults to a
    /// no-op so every existing caller/test keeps compiling unchanged; the production composition should
    /// inject `BalanceAdjustmentAlertStore.append`.
    private let recordBalanceAdjustment: @Sendable (BalanceAdjustmentAlert) -> Void
    /// Records the SAME adjustment as a point on the account's balance-history timeline (the "auditable
    /// record in the existing balance ledger/history" the founder asked for). A separate seam from
    /// `recordBalanceAdjustment` (not a hardcoded call to `BalanceHistoryStore.append`, which would
    /// couple this actor to the real on-device file and make it write to it even in tests) — defaults to
    /// a no-op; the production composition should inject `BalanceHistoryStore.append`.
    private let recordBalanceHistoryPoint: @Sendable (_ accountId: UUID, _ balance: Money, _ date: Date) -> Void

    /// Resolve a uniquely supported account for an inbox candidate before insertion.
    /// Balance reconciliation only trusts the explicit mapping used before this hook.
    private let reattributeByReference: @Sendable (Transaction, ParseResult) async -> Transaction

    /// NF-026 — cross-path content fingerprints already ingested this process, keyed to the `ImportSource`
    /// that first claimed them (P-01). Supplements the ledger's exact raw-text / exact-timestamp signature
    /// dedup: the **same purchase forwarded once as SMS and later as an email/screenshot** has different
    /// raw text and (often) a coarser timestamp, so neither existing key collapses them. A content-
    /// normalized fingerprint (amount+currency+direction+day-bucketed date+merchant+account-ref) does —
    /// but ONLY when the repeat arrives via a DIFFERENT source than the original claim (P-01): a genuine
    /// same-day repeat purchase via the SAME channel (two coffees at the same place) must be stored, not
    /// silently dropped just because it shares a fingerprint with itself.
    ///
    /// Memory fallback for non-SwiftData repositories. SwiftData stores the
    /// digest in the claim journal alongside the transaction ID.
    private var contentFingerprints: [ContentFingerprint: ImportSource] = [:]
    private var contentFingerprintOrder: [ContentFingerprint] = []
    private static let maxContentFingerprints = DuplicateLedger.defaultMaxEntries

    /// SEC-341 — anti-flooding cap on how many messages one batch call may process. A malicious or
    /// runaway shortcut can paste/forward an arbitrarily large thread (`ingest(messages:)`); without a
    /// bound each block becomes a stored transaction, so a single call could flood the store. The
    /// single-message `ingest` produces at most one transaction and is unaffected. 1000 is generous for
    /// the legitimate use — migrating an old phone's SMS history (NF-025) — while still bounding a flood;
    /// anything beyond the cap is dropped (excess messages simply are not processed this call).
    private static let maxBatchMessages = 1_000

    public init(
        parser: MessageParser,
        repository: TransactionRepository,
        resolveAccountId: @escaping @Sendable (ParseResult) -> UUID,
        ledger: DuplicateLedger = DuplicateLedger(),
        persistDuplicateLedger: @escaping @Sendable (DuplicateLedger) -> Void = { _ in },
        balanceLedger: BalanceLedger = BalanceLedger(),
        persistBalanceLedger: @escaping @Sendable (BalanceLedger) -> Void = { _ in },
        ensureAccountExists: @escaping @Sendable (UUID) async -> Void = { _ in },
        stagePendingParse: @escaping @Sendable (PendingParse) -> Void = { _ in },
        unstagePendingParse: @escaping @Sendable (_ key: String) -> Void = { _ in },
        lookupAccount: @escaping @Sendable (UUID) async -> Account? = { _ in nil },
        fallbackAccountId: UUID? = nil,
        recordBalanceAdjustment: @escaping @Sendable (BalanceAdjustmentAlert) -> Void = { _ in },
        recordBalanceHistoryPoint: @escaping @Sendable (_ accountId: UUID, _ balance: Money, _ date: Date) -> Void = { _, _, _ in },
        reattributeByReference: @escaping @Sendable (Transaction, ParseResult) async -> Transaction = { tx, _ in tx }
    ) {
        self.parser = parser
        self.repository = repository
        self.resolveAccountId = resolveAccountId
        self.ledger = ledger
        self.persistDuplicateLedger = persistDuplicateLedger
        self.balanceLedger = balanceLedger
        self.persistBalanceLedger = persistBalanceLedger
        self.ensureAccountExists = ensureAccountExists
        self.stagePendingParse = stagePendingParse
        self.unstagePendingParse = unstagePendingParse
        self.lookupAccount = lookupAccount
        self.fallbackAccountId = fallbackAccountId
        self.recordBalanceAdjustment = recordBalanceAdjustment
        self.recordBalanceHistoryPoint = recordBalanceHistoryPoint
        self.reattributeByReference = reattributeByReference
    }

    /// What one ingest attempt produced. For the `.stored*` cases the transaction is already
    /// persisted; the caller (and, from v0.4.3, the review queue) decides how to surface each case.
    /// `Equatable` for straightforward test assertions.
    public enum Outcome: Sendable, Equatable {
        /// Parsed and stored with high/medium confidence — accepted quietly / kept inspectable.
        case stored(Transaction)
        /// Parsed and stored, but low confidence: the `ReviewItem` flags it for confirmation.
        case storedForReview(Transaction, ReviewItem)
        /// Already ingested — same text, or the same transaction via different text. Nothing stored.
        case duplicate
        /// Nothing storable was extracted: an unknown sender / OTP (`parse` returned `nil`) or a
        /// recognized-but-non-transaction message such as a balance-only notice (no amount/direction/
        /// date). The caller routes the raw text to manual entry; it is still recorded in the ledger
        /// so an identical re-forward returns `.duplicate` instead of being re-processed.
        case unrecognized
    }

    @discardableResult
    public func ingest(
        rawMessage: String,
        senderId: String? = nil,
        source: ImportSource = .shortcutsSMS,
        review: (@Sendable (ParseResult?) throws -> Date)? = nil
    ) async throws -> Outcome {
        let generation = try await CaptureClaimJournal.generation(for: repository)
        let parsed = try await parser.parse(rawMessage: rawMessage, senderId: senderId, source: source)
        // A changed guided preview must be reviewed before taking any claim or staging a row.
        let reviewedAt = try review?(parsed)
        let input = Pending(index: 0, raw: rawMessage, parsed: parsed)
        return try await process([input], source: source, generation: generation, receivedAt: reviewedAt ?? Date())[0]
    }

    /// JI-24 — force-store a message the ledger already collapsed to `.duplicate`: the "Keep it" action
    /// on a recovered `SkippedDuplicate` (NF-012), for a repeat the user has confirmed is a genuinely
    /// separate transaction. Skips the ledger / content-fingerprint gate entirely (the original drop
    /// already claimed it — the whole point is to store it anyway) but otherwise runs the exact same
    /// parse → reconcile → store → review pipeline as `ingest`.
    @discardableResult
    public func reinstateAsNew(
        rawMessage: String,
        senderId: String? = nil,
        source: ImportSource = .shortcutsSMS
    ) async throws -> Outcome {
        guard DriftCaptureStore.isConsented() else { return .unrecognized }
        let generation = try await CaptureClaimJournal.generation(for: repository)
        let parsed = try await parser.parse(rawMessage: rawMessage, senderId: senderId, source: source)
        guard let parsed, DriftCaptureStore.isConsented() else { return .unrecognized }
        let item = Pending(index: 0, raw: rawMessage, parsed: parsed)
        return try await process([item], source: source, generation: generation, recoveryID: CaptureClaimJournal.recoveryID ?? UUID())[0]
    }

    /// A staged parse isn't a posting. Completion must pass the same durable
    /// duplicate and settlement checks as a fresh, fully parsed forward.
    @discardableResult
    public func completeStaged(
        _ pending: PendingParse, amount: Money? = nil, direction: TransactionDirection? = nil
    ) async throws -> Outcome? {
        guard amount != nil || direction != nil, DriftCaptureStore.isConsented(),
              amount.map({ $0.amountMinor > 0 }) ?? true else { return nil }
        guard SettlementEvidence.providerReceipt(pending.parseResult.rawMessage, source: pending.source) == nil else {
            return nil
        }
        var result = pending.parseResult
        var userSuppliedFields: Set<ParsedFieldKind> = []
        if let amount {
            result = result.replacingRequiredFields(amount: ParsedField(value: amount, confidence: .high))
            userSuppliedFields.insert(.amount)
        }
        if let direction {
            result = result.replacingRequiredFields(direction: ParsedField(value: direction, confidence: .high))
            userSuppliedFields.insert(.direction)
        }
        let item = Pending(index: 0, raw: result.rawMessage, parsed: result)
        let generation = try await CaptureClaimJournal.generation(for: repository)
        return try await process([item], source: pending.source, generation: generation, receivedAt: pending.receivedAt,
                                 userSuppliedFields: userSuppliedFields)[0]
    }

    private func withAttributedAccount(_ transaction: Transaction, result: ParseResult) async -> Transaction {
        guard let fallbackAccountId, transaction.accountId == fallbackAccountId else { return transaction }
        return await reattributeByReference(transaction, result)
    }

    // MARK: - Cross-path content fingerprint dedup (NF-026)

    /// A content-normalized identity for a parsed transaction, deliberately **coarser** than
    /// `DuplicateDetector.Signature`: the date is bucketed to the calendar day (not the exact second)
    /// and the normalized merchant is included, so the same purchase arriving via a different intake
    /// path (SMS vs email vs screenshot OCR) — which carries the same money facts but different raw
    /// text and a possibly different timestamp — collapses to one transaction.
    struct ContentFingerprint: Hashable, Sendable, Encodable {
        let amountMinor: Int64
        let currencyCode: String
        let direction: TransactionDirection
        let dayEpoch: Int64        // start-of-day epoch in the Asia/Muscat report calendar
        let merchant: String?      // normalized (trimmed, single-spaced, lowercased), or nil
        let accountRef: String?    // normalized, or nil
    }

    /// Build a cross-path fingerprint for a result, or `nil` when it is not a transaction *or* lacks a
    /// disambiguator. NF-014 caveat: requiring **either** an account-ref or a merchant prevents two
    /// genuinely-distinct same-day/same-amount transactions (e.g. two OMR 1.000 cash withdrawals with no
    /// merchant and no card ref) from being falsely merged — a bare amount+day is not a stable identity.
    private func contentFingerprint(for result: ParseResult) -> ContentFingerprint? {
        guard result.status.affectsBalance, !result.needsDeclineConfirmation,
              let amount = result.amount.value, let direction = result.direction.value,
              let date = result.date.value else { return nil }
        let merchant = Self.normalizeForFingerprint(result.merchant.value)
        let accountRef = Self.normalizeForFingerprint(result.accountRef.value)
        guard merchant != nil || accountRef != nil else { return nil }
        return ContentFingerprint(
            amountMinor: amount.amountMinor,
            currencyCode: amount.currency.code,
            direction: direction,
            // Bucket the day in the Asia/Muscat report calendar (bug-49): a UTC floor would split a
            // 20:00–24:00 local transaction forwarded via two paths across two UTC day buckets (UTC+4)
            // and double-count it. Start-of-day in the report calendar keeps both on the same local day.
            dayEpoch: Int64(ReportingService.reportCalendar.startOfDay(for: date).timeIntervalSince1970),
            merchant: merchant,
            accountRef: accountRef
        )
    }

    /// Trim, collapse internal whitespace, and lowercase; `nil`/empty stays nil. Lowercasing is a no-op
    /// for Arabic (no case), matching `DuplicateDetector.rawFingerprint`'s normalization.
    static func normalizeForFingerprint(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    /// The outcome of `claimContentFingerprint` — distinguishes a fresh claim (so a later rollback knows
    /// it actually owns the dict entry, JI-07) from a same-source pass-through (P-01) from a genuine
    /// cross-source collapse.
    enum FingerprintClaim: Equatable {
        /// No fingerprint applies (non-transaction or no disambiguator) — never a content-duplicate.
        case notApplicable
        /// New fingerprint, recorded under `source`.
        case freshClaim
        /// P-01: the SAME `ImportSource` already reported this exact fingerprint — a genuine repeat
        /// (e.g. two same-day purchases at the same merchant), not a cross-path duplicate. Must be stored.
        case sameSourceRepeat
        /// A DIFFERENT `ImportSource` already reported this fingerprint — NF-026's actual intent (the
        /// same purchase forwarded once as SMS, again as an email/screenshot). Collapses to `.duplicate`.
        case crossSourceDuplicate
    }

    /// Test-and-claim a content fingerprint in one step (NF-026 / P-01). A `nil` fingerprint (non-
    /// transaction or no disambiguator) is never a content-duplicate — those rely on the ledger's exact
    /// raw/exact-timestamp dedup as before. Only `.crossSourceDuplicate` should make the caller return
    /// `.duplicate`; every other case must proceed to store.
    private func claimContentFingerprint(_ result: ParseResult?, source: ImportSource) -> FingerprintClaim {
        guard let result, let fp = contentFingerprint(for: result) else { return .notApplicable }
        if let existingSource = contentFingerprints[fp] {
            return existingSource == source ? .sameSourceRepeat : .crossSourceDuplicate
        }
        contentFingerprints[fp] = source
        contentFingerprintOrder.append(fp)
        while contentFingerprintOrder.count > Self.maxContentFingerprints {
            let oldest = contentFingerprintOrder.removeFirst()
            contentFingerprints.removeValue(forKey: oldest)
        }
        return .freshClaim
    }

    /// JI-07: undo a `.freshClaim` made by `claimContentFingerprint` when the caller failed to actually
    /// store what it claimed. Only ever called when the prior claim was fresh (see call sites), so the
    /// dict entry unconditionally belongs to this call — never a pre-existing same-source repeat.
    private func unclaimContentFingerprint(_ result: ParseResult?) {
        guard let result, let fp = contentFingerprint(for: result) else { return }
        if let index = contentFingerprintOrder.firstIndex(of: fp) {
            contentFingerprintOrder.remove(at: index)
        }
        contentFingerprints.removeValue(forKey: fp)
    }

    // MARK: - Batch ingestion (NF-025 / PE-034 / PE-035)

    /// One parsed message awaiting store, carrying its original input index so outcomes return in input
    /// order regardless of the reconcile processing order.
    private struct Pending { let index: Int; let raw: String; let parsed: ParseResult? }

    /// ING-16 — reorder equal-timestamp, same-account runs of `items` into their unique balance-consistent
    /// chain so reconciliation corroborates money deterministically instead of by arrival order. Only the
    /// order of otherwise-tied messages changes; everything with a distinct timestamp (the common single
    /// live forward) is returned untouched, and any group without one unambiguous chain keeps arrival order.
    private func reconcileTieBroken(_ items: [Pending]) -> [Pending] {
        guard items.count > 1 else { return items }
        var result = items
        var i = 0
        while i < result.count {
            // Extent of the maximal run sharing one non-nil parsed date; only such a run is a timestamp tie.
            guard let date = result[i].parsed?.date.value else { i += 1; continue }
            var j = i + 1
            while j < result.count, result[j].parsed?.date.value == date { j += 1 }
            if j - i > 1 { reorderTimestampTieRun(&result, range: i..<j) }
            i = j
        }
        return result
    }

    /// Within one equal-timestamp run, reorder each account's messages into a balance-consistent chain while
    /// leaving the slots of other accounts (interleaved by input order in the run) exactly where they are.
    private func reorderTimestampTieRun(_ items: inout [Pending], range: Range<Int>) {
        var positionsByAccount: [UUID: [Int]] = [:]
        var accountOrder: [UUID] = []
        for pos in range {
            guard let parsed = items[pos].parsed else { continue }   // non-transactions cannot chain
            let account = resolveAccountId(parsed)
            if positionsByAccount[account] == nil { accountOrder.append(account) }
            positionsByAccount[account, default: []].append(pos)
        }
        for account in accountOrder {
            guard let positions = positionsByAccount[account], positions.count > 1 else { continue }
            let group = positions.map { items[$0] }
            let chained = balanceConsistentChain(group)
            for (k, pos) in positions.enumerated() { items[pos] = chained[k] }
        }
    }

    /// Return `group` (equal timestamp, same account) reordered so consecutive messages satisfy
    /// `prev.balance + next.delta == next.balance`, when exactly one such total order exists; otherwise the
    /// input order unchanged. Conservative by design: every member must carry a same-currency amount,
    /// direction, and stated balance, the produced balances and the required priors must each be distinct,
    /// and the links must form a single full chain (one head, no fork, no cycle) — anything ambiguous falls
    /// back to arrival order so a genuinely unorderable burst is never mis-corroborated.
    private func balanceConsistentChain(_ group: [Pending]) -> [Pending] {
        struct Node { let idx: Int; let produced: Int64; let requiredPrior: Int64 }
        var nodes: [Node] = []
        nodes.reserveCapacity(group.count)
        for (k, item) in group.enumerated() {
            guard let parsed = item.parsed,
                  let amount = parsed.amount.value,
                  let direction = parsed.direction.value,
                  let balance = parsed.balance.value,
                  balance.currency.code == amount.currency.code else { return group }
            let delta = direction.signedMinor(amount.amountMinor)
            nodes.append(Node(idx: k, produced: balance.amountMinor,
                              requiredPrior: balance.amountMinor - delta))
        }
        let producedValues = Set(nodes.map(\.produced))
        let priorValues = Set(nodes.map(\.requiredPrior))
        guard producedValues.count == nodes.count, priorValues.count == nodes.count else { return group }

        // Successor of a node is the one whose required prior equals this node's produced balance.
        let successorByPrior = Dictionary(uniqueKeysWithValues: nodes.map { ($0.requiredPrior, $0) })
        // The chain head is the sole node whose required prior is produced by no member (it follows the
        // account's external prior balance, not another message in this burst).
        let heads = nodes.filter { !producedValues.contains($0.requiredPrior) }
        guard heads.count == 1, let head = heads.first else { return group }

        var chain: [Node] = []
        chain.reserveCapacity(nodes.count)
        var current: Node? = head
        while let node = current, chain.count <= nodes.count {
            chain.append(node)
            current = successorByPrior[node.produced]
        }
        guard chain.count == nodes.count else { return group }   // must be a single full chain
        return chain.map { group[$0.idx] }
    }

    /// Ingest a **pasted multi-SMS thread** in one pass — for migrating an old phone's history
    /// (NF-025) and for "forward last N SMS" automations (PE-035). The thread is split on blank-line
    /// boundaries (falling back to single lines), so a paste of several bank alerts separated by empty
    /// lines becomes one message each.
    ///
    /// Returns a per-message `Outcome` list in the **same order as the input messages** so the caller
    /// can map each pasted block to its result. Empty/whitespace-only blocks are skipped (no outcome).
    ///
    /// Performance (PE-034/PE-035): rather than N full ledger re-encodes (one per message) plus N
    /// single-row store writes, this parses all blocks, **sorts by parsed date** so the balance-ledger
    /// reconcile sees in-order arrival (NF-018 caveat), dedupes in-memory, performs **one** batched
    /// insert when the repository supports it, and persists each ledger **exactly once** at the end.
    /// The single flush still happens *before* return, preserving ACC-09 cross-launch idempotency.
    @discardableResult
    public func ingest(
        messages rawThread: String,
        senderId: String? = nil,
        source: ImportSource = .shortcutsSMS
    ) async throws -> [Outcome] {
        try await ingest(messages: Self.splitThread(rawThread), senderId: senderId, source: source)
    }

    /// Batch-ingest an already-split list of raw messages (NF-025 / PE-035). Same coalesced-persist /
    /// batched-insert behaviour as the thread overload; use this when the caller already has discrete
    /// messages (e.g. a Shortcuts list) rather than one pasted blob.
    @discardableResult
    public func ingest(
        messages rawMessages: [String],
        senderId: String? = nil,
        source: ImportSource = .shortcutsSMS
    ) async throws -> [Outcome] {
        let generation = try await CaptureClaimJournal.generation(for: repository)
        // ING-32: drop blank/whitespace-only inputs up front so an empty slot never masquerades as an
        // `.unrecognized` parse failure in the returned list — that outcome must mean "we parsed real
        // content and it wasn't a transaction", not "this element was empty". Mirrors the thread
        // overload, which pre-filters blanks in `splitThread`.
        let nonBlankMessages = rawMessages.filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        // SEC-341: anti-flooding cap. A single batch call may create at most `maxBatchMessages`
        // transactions; excess messages are dropped before any parse/store work so a malicious or
        // looping shortcut cannot flood the store in one pass. Bound the working set up front so the
        // returned outcomes align with exactly the messages that were processed.
        let rawMessages = nonBlankMessages.count > Self.maxBatchMessages
            ? Array(nonBlankMessages.prefix(Self.maxBatchMessages))
            : nonBlankMessages

        // Parse every message first; the content signature and the in-order balance reconcile both
        // need the ParseResult. Preserve the original index so outcomes return in input order.
        var pending: [Pending] = []
        pending.reserveCapacity(rawMessages.count)

        // AI-4: when the injected parser IS the production `ParsingEngine` (a direct value, not wrapped),
        // run the collect-then-batch AI-fallback pass — every message runs the deterministic + heuristic
        // tiers first (no AI call), then every message that still needs AI extraction fallback is sent as
        // ONE batched request (`AIClient.extractTransactions`, itself chunked) instead of N sequential
        // `ai-extract` calls. A `MessageParser` that ISN'T a bare `ParsingEngine` — a test stub, OR
        // `IngestionComposition.DynamicParser` (`ForwardMessageIntent.swift`, which rebuilds/caches its
        // own `ParsingEngine` internally per call and is what `IngestionComposition.shared` actually
        // injects) — has no such seam to batch here, so it falls back to the original per-message
        // `parser.parse` loop below: correct, just without the batching win. `ForwardMessageIntent` only
        // calls the single-message `ingest(rawMessage:)` today (never this `ingest(messages:)` overload),
        // so this gap has no effect on current shipped behaviour; a future caller wiring a batch entry
        // point through `DynamicParser` would need a matching adapter for the win to reach it too.
        if let engine = parser as? ParsingEngine {
            var preOutcomes: [ParsingEngine.PreAIFallbackOutcome] = []
            preOutcomes.reserveCapacity(rawMessages.count)
            var aiIndices: [Int] = []
            for raw in rawMessages {
                let outcome = await engine.parseBeforeAIFallback(rawMessage: raw, senderId: senderId, source: source)
                if case .needsAIFallback = outcome { aiIndices.append(preOutcomes.count) }
                preOutcomes.append(outcome)
            }

            let extractions: [AIExtraction?] = aiIndices.isEmpty ? [] : await engine.aiClient.extractTransactions(
                aiIndices.map { (rawMessage: rawMessages[$0], senderId: senderId) }
            )

            var aiCursor = 0
            for (index, raw) in rawMessages.enumerated() {
                switch preOutcomes[index] {
                case .resolved(let result):
                    pending.append(Pending(index: index, raw: raw, parsed: result))
                case .notATransaction:
                    pending.append(Pending(index: index, raw: raw, parsed: nil))
                case .needsAIFallback(let bankId, let partial):
                    let extraction = aiCursor < extractions.count ? extractions[aiCursor] : nil
                    aiCursor += 1
                    // FIX 6: thread the heuristic's own below-the-bar partial through so the batched path
                    // gets the same fill-only merge as the single-message path — `extractTransactions`
                    // (the batch AI endpoint) has no `known:`/`missing:` seam of its own, so the server
                    // isn't told what's already known here, but the LOCAL merge still never lets AI
                    // overwrite a field `partial` already recovered.
                    let finished = await engine.finishAIFallback(
                        extraction: extraction, rawMessage: raw, senderId: senderId, source: source, bankId: bankId,
                        partial: partial
                    )
                    pending.append(Pending(index: index, raw: raw, parsed: finished))
                }
            }
        } else {
            for (index, raw) in rawMessages.enumerated() {
                let parsed = try await parser.parse(rawMessage: raw, senderId: senderId, source: source)
                pending.append(Pending(index: index, raw: raw, parsed: parsed))
            }
        }

        // NF-018: balance-ledger reconcile assumes in-order arrival. A pasted history thread can be
        // newest-first, so process in parsed-date order; messages with no date keep their input order
        // (stable sort) and trail those that have one.
        //
        // PERF-031: a live single forward (or an already-chronological paste) is by far the common case
        // and is already in the required order, so skip the O(n log n) sort when the input satisfies the
        // ordering predicate as-is — dated ascending, undated trailing. Same total order the sort would
        // produce, so behaviour is unchanged.
        func inRequiredOrder(_ lhs: Pending, before rhs: Pending) -> Bool {
            switch (lhs.parsed?.date.value, rhs.parsed?.date.value) {
            case let (l?, r?) where l != r: return l < r
            case (nil, .some): return false
            case (.some, nil): return true
            default: return true   // equal/both-nil dates are already in input order
            }
        }
        let alreadyOrdered = zip(pending, pending.dropFirst()).allSatisfy { inRequiredOrder($0, before: $1) }
        let ordered: [Pending] = alreadyOrdered
            ? pending
            : pending.enumerated().sorted { lhs, rhs in
                let l = lhs.element.parsed?.date.value
                let r = rhs.element.parsed?.date.value
                switch (l, r) {
                case let (l?, r?) where l != r: return l < r
                case (nil, .some): return false
                case (.some, nil): return true
                default: return lhs.offset < rhs.offset   // stable for equal/both-nil dates
                }
            }.map(\.element)

        // ING-16 — equal-timestamp monotonicity tie-break. A burst posted in the same second carries no
        // chronological order to separate its messages, so the date sort above leaves an equal-timestamp
        // group in arrival order — luck. Reconciliation walks the balance chain message-by-message (each
        // message advances the ledger to its stated balance; the next reconciles `prior ± amount` against
        // it), so a wrong intra-burst order mis-corroborates the amounts. When an equal-timestamp,
        // same-account group has a unique balance-consistent chain (`prev.balance + next.delta ==
        // next.balance`), reorder into it; otherwise keep arrival order (stable — no regression).
        let reconcileOrdered = reconcileTieBroken(ordered)

        return try await process(reconcileOrdered, source: source, generation: generation)
    }

    // Actor methods re-enter during account lookup and insertion. Serialize the
    // reconcile/commit tail only, leaving independent parsing concurrent.
    private var processing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func process(_ messages: [Pending], source: ImportSource, generation: UUID?, receivedAt: Date = Date(),
                         userSuppliedFields: Set<ParsedFieldKind> = [], recoveryID: UUID? = nil) async throws -> [Outcome] {
        if processing {
            await withCheckedContinuation { waiters.append($0) }
        }
        processing = true
        defer {
            if waiters.isEmpty { processing = false }
            else { waiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        try CaptureClaimJournal.validate(generation)
        struct Candidate {
            let item: Pending
            let parsed: ParseResult
            let input: CaptureClaimJournal.Input
            let fingerprintClaim: FingerprintClaim
        }

        let store = repository as? TransactionStore
        let previousBalance = balanceLedger
        var candidates: [Candidate] = []
        var currencies: [UUID: Currency] = [:]
        var outcomes = [Outcome](repeating: .unrecognized, count: messages.count)
        var stored: Set<UUID> = []
        var prior: [UUID: Transaction] = [:]
        do {
            for item in messages {
                guard let parsed = item.parsed, parsed.status.affectsBalance,
                      (item.raw == parsed.rawMessage || SettlementEvidence.nonMovementStatus(in: item.raw) == nil),
                      SettlementEvidence.nonMovementStatus(in: parsed.rawMessage) == nil,
                      !SettlementEvidence.isAdvisoryAlert(parsed.rawMessage, source: parsed.importSource),
                      parsed.direction.value == nil ||
                        SettlementEvidence.providerReceipt(parsed.rawMessage, source: parsed.importSource) == nil else {
                    // Suppression must never reserve the signature of a later successful debit.
                    if !ledger.registerIfNew(rawMessage: item.raw) { outcomes[item.index] = .duplicate }
                    continue
                }
                guard parsed.amount.value != nil, parsed.direction.value != nil else {
                    if recoveryID == nil, DriftCaptureStore.isConsented() {
                        stagePendingParse(PendingParse(parseResult: parsed, receivedAt: receivedAt,
                                                       senderId: parsed.senderId, source: parsed.importSource))
                    }
                    continue
                }
                guard let amount = parsed.amount.value, amount.amountMinor > 0 else { continue }
                let legacyHit = ledger.isDuplicate(rawMessage: item.raw, result: parsed)
                var fingerprintClaim = FingerprintClaim.notApplicable
                if store == nil, recoveryID == nil {
                    guard ledger.registerIfNew(rawMessage: item.raw, result: parsed) else {
                        outcomes[item.index] = .duplicate
                        continue
                    }
                    fingerprintClaim = claimContentFingerprint(parsed, source: source)
                    if fingerprintClaim == .crossSourceDuplicate {
                        ledger.unregister(rawMessage: item.raw, result: parsed)
                        outcomes[item.index] = .duplicate
                        continue
                    }
                }
                let result = await reconciledNoPersist(parsed, publish: false)
                guard let tx = makeTransaction(from: result, receivedAt: receivedAt,
                                               userSuppliedFields: userSuppliedFields, id: recoveryID ?? UUID()) else {
                    continue
                }
                var final = await withAttributedAccount(tx, result: result)
                if let store, store.modelContainer.schema.entitiesByName["AccountDTO"] != nil {
                    if currencies[final.accountId] == nil {
                        let account = try await AccountStore(modelContainer: store.modelContainer).fetch(id: final.accountId)
                        currencies[final.accountId] = account?.currency ?? .omr
                    }
                    if final.amount.currency != currencies[final.accountId] { final.confidence = .low }
                }
                let input = CaptureClaimJournal.Input(
                    transaction: final, key: DuplicateDetector.digest(item.raw),
                    signature: try DuplicateDetector.digest(of: DuplicateDetector().signature(for: parsed)),
                    content: try DuplicateDetector.digest(of: contentFingerprint(for: parsed)),
                    source: source, legacyHit: legacyHit, explicit: recoveryID != nil
                )
                candidates.append(Candidate(item: item, parsed: parsed, input: input, fingerprintClaim: fingerprintClaim))
            }
            try Task.checkCancellation()
            if let store {
                let commit = try CaptureClaimJournal.commit(candidates.map(\.input), in: store.modelContainer, generation: generation)
                stored = commit.inserted
                prior = commit.previous
            } else if !candidates.isEmpty, let batch = repository as? any BatchInsertingTransactionRepository {
                let rows = candidates.map { $0.input.transaction }
                try await batch.insert(rows)
                stored = Set(rows.map(\.id))
            } else {
                for candidate in candidates {
                    let tx = candidate.input.transaction
                    try await repository.insert(tx)
                    stored.insert(tx.id)
                }
            }
        } catch {
            balanceLedger = previousBalance
            for candidate in candidates where store == nil && !stored.contains(candidate.input.transaction.id) {
                if recoveryID == nil { ledger.unregister(rawMessage: candidate.item.raw, result: candidate.parsed) }
                if candidate.fingerprintClaim == .freshClaim { unclaimContentFingerprint(candidate.parsed) }
            }
            throw error
        }
        // Rebuild only from durable movements. Duplicates and failed writes must
        // never change a balance anchor or publish an adjustment.
        balanceLedger = previousBalance
        for candidate in candidates {
            let tx = candidate.input.transaction
            let index = candidate.item.index
            guard stored.contains(tx.id) else {
                if let existing = prior[tx.id] {
                    unstagePendingParse(PendingParse.key(for: candidate.parsed.rawMessage))
                    if recoveryID != nil || !userSuppliedFields.isEmpty {
                        outcomes[index] = existing.confidence.level == Confidence.reviewQueueLevel
                            ? .storedForReview(existing, ReviewItem(transactionId: existing.id, parseResult: candidate.parsed))
                            : .stored(existing)
                        continue
                    }
                }
                outcomes[index] = .duplicate
                continue
            }
            let result: ParseResult
            if let currency = currencies[tx.accountId], currency != tx.amount.currency {
                result = candidate.parsed
            } else {
                result = await reconciledNoPersist(candidate.parsed, publish: true)
            }
            try CaptureClaimJournal.validate(generation)
            if store != nil {
                ledger.registerIfNew(rawMessage: candidate.item.raw,
                                     result: DriftCaptureStore.isConsented() ? candidate.parsed : nil)
            }
            unstagePendingParse(PendingParse.key(for: result.rawMessage))
            await ensureAccountExists(tx.accountId)
            if store == nil, tx.status.affectsBalance { TransactionLandedEventStore.emit(transaction: tx, at: receivedAt) }
            if tx.confidence.level == Confidence.reviewQueueLevel || result.needsDeclineConfirmation {
                outcomes[index] = .storedForReview(tx, ReviewItem(transactionId: tx.id, parseResult: result))
            } else {
                outcomes[index] = .stored(tx)
            }
        }
        try CaptureClaimJournal.validate(generation)
        persistDuplicateLedger(ledger)
        if !stored.isEmpty { persistBalanceLedger(balanceLedger) }
        return outcomes
    }

    /// Split a pasted SMS thread into individual messages. Blocks are delimited by **blank lines**
    /// (one or more empty lines); when the paste has no blank-line structure, each non-empty line is
    /// treated as its own message. Whitespace-only blocks are dropped.
    static func splitThread(_ rawThread: String) -> [String] {
        // Normalize Windows/classic-Mac line endings to `\n` first. `.whitespaces` (used below for the
        // blank-line boundary test) does NOT include `\r`, so a CRLF source would leave a lone `\r` on
        // "empty" lines and the blank-line boundary would never be detected — collapsing the whole thread
        // into one block that fails to parse.
        let normalizedThread = rawThread
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmedWhole = normalizedThread.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWhole.isEmpty else { return [] }

        // Blank-line delimited blocks (handles \n\n and \r\n\r\n).
        let blocks = trimmedWhole
            .components(separatedBy: "\n")
            .reduce(into: [[String]]()) { acc, line in
                let l = line.trimmingCharacters(in: .whitespaces)
                if l.isEmpty {
                    if acc.last?.isEmpty == false { acc.append([]) }
                } else {
                    if acc.isEmpty { acc.append([]) }
                    acc[acc.count - 1].append(line)
                }
            }
            .map { $0.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if blocks.count > 1 { return blocks }

        // No blank-line structure: fall back to one message per non-empty line.
        let lines = trimmedWhole
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.count > 1 ? lines : [trimmedWhole]
    }

    // MARK: - Balance reconciliation (v0.13.7)

    /// Reconcile a parse against the per-account running balance. When the message's stated balance equals
    /// `prior_balance ∓ amount`, the amount and direction are mathematically corroborated (a wrong amount
    /// would not reconcile), so the parse is boosted to high confidence and auto-accepted. A mismatch or an
    /// absent/foreign-currency balance leaves it untouched — reconciliation only ever *raises* confidence,
    /// never lowers it, because an unseen transaction from another channel also breaks the chain. The
    /// ledger advances to the newest known balance and is persisted either way.
    private func reconciledNoPersist(_ result: ParseResult, publish: Bool) async -> ParseResult {
        guard !result.needsDeclineConfirmation, let amount = result.amount.value,
              let direction = result.direction.value,
              let date = result.date.value else { return result }

        let accountId = resolveAccountId(result)

        // Bank-balance-supersedes-ledger (founder requirement, 2026-07-31) — gate the balance FIELD on
        // its own confidence before it is trusted for EITHER corroboration or the anchor rewrite below: a
        // low-confidence/salvage-tier balance read must never silently move the user's balance (route it
        // to review instead, via the transaction's own overall confidence banding, unchanged).
        let trustedBalance: Money? = {
            guard let balance = result.balance.value, result.balance.confidence.level != .low else { return nil }
            return balance
        }()

        // Only ever warn/adjust for an unambiguously-resolved account (never the shared unmapped inbox)
        // and an eligible (non-liability) account type.
        if publish, let trustedBalance,
           fallbackAccountId == nil || accountId != fallbackAccountId,
           let account = await lookupAccount(accountId),
           BankBalanceReconciler.isEligible(account) {
            let priorAnchor: (balance: Money, date: Date)? = {
                guard let bal = balanceLedger.knownBalance(accountId: accountId),
                      let anchorDate = balanceLedger.knownBalanceDate(accountId: accountId) else { return nil }
                return (bal, anchorDate)
            }()
            if let alert = BankBalanceReconciler.evaluate(
                account: account, priorAnchor: priorAnchor, amount: amount, direction: direction,
                bankBalance: trustedBalance, messageDate: date
            ) {
                recordBalanceAdjustment(alert)
                // Record the correction in the existing balance-history timeline too (an explicit,
                // auditable point on the account's curve, not a silent overwrite).
                recordBalanceHistoryPoint(accountId, trustedBalance, date)
            }
        }

        // JI-16: thread the account reference through so the reconciliation chain is scoped to
        // (accountId, accountRef) — several distinct real cards/senders sharing one `accountId` (the
        // unmapped "inbox") no longer corroborate each other's balance math.
        let verdict = balanceLedger.reconcile(
            accountId: accountId, amount: amount, direction: direction,
            parsedBalance: trustedBalance, date: date, accountRef: result.accountRef.value
        )
        return verdict == true ? result.boostedToHigh() : result
    }

    // MARK: - Mapping

    /// Build a tentative `Transaction` from a parse, or `nil` when the result lacks the three fields
    /// a transaction cannot exist without (amount, direction, date) — e.g. a balance-only notice or a
    /// failed extraction. Deterministic merchant normalization stays a Stage-4 step (v0.4.4); the
    /// parsed merchant is carried verbatim, and the transaction's confidence is the result's derived
    /// `overallConfidence`.
    ///
    /// `categoryId` carries the parse's category suggestion: `nil` on the deterministic/free path (it
    /// stays uncategorized, exactly as before), and the premium AI category (v0.7.1) when the engine's
    /// optional AI step filled it in. The suggestion is already bounded to the frozen catalog.
    ///
    /// The original source text is retained on the transaction (`rawMessage`) so the user can audit
    /// and later purge it (v0.4.6); manual entries have no raw source and leave it nil.
    ///
    /// **Dateless alerts (v0.13.8).** Many real bank credit alerts (e.g. the Bank Nizwa Arabic deposit
    /// family) carry an amount and direction but **no** date/time. Rather than drop a real deposit, we
    /// fall back to `receivedAt` (the forward/receipt time) for the date. `result.overallConfidence` is
    /// already `.low` whenever the date was absent (its required field scored 0), so such a transaction
    /// is stored *and* routed to review — the user can correct the inferred date. Amount + direction
    /// remain genuinely required: without either, the message is still not a transaction.
    ///
    /// **P-02.** The stored confidence is re-banded through the user's `ConfidenceThresholds` (Settings,
    /// #115) rather than the fixed 0.8/0.5 cut-offs baked into `result.overallConfidence.level`: the score
    /// itself is the parser's and is untouched, but which coarse level (`.high`/`.medium`/`.low`) it maps
    /// to — and therefore whether it routes to review — now honors the user's preference everywhere this
    /// transaction is read (the review queue's `.low` query, badges), not just in this call's return value.
    private func makeTransaction(
        from result: ParseResult, receivedAt: Date, userSuppliedFields: Set<ParsedFieldKind> = [], id: UUID
    ) -> Transaction? {
        guard let amount = result.amount.value,
              let direction = result.direction.value else {
            return nil
        }
        let thresholds = ConfidenceThresholdStore.load()
        var confidence = thresholds.reband(result.overallConfidence)
        // FIX 7(b) follow-up — reachability: `ReviewQueueViewModel`/`RootTabView`'s pending-count query
        // (`TransactionQuery(maxConfidenceLevel:)`) and the detail screen's reason banner (gated on
        // `confidence.level != .high`) both read the STORED transaction's own `confidence`, not the
        // in-memory `ReviewItem` `process` builds alongside it (no caller persists that row —
        // `ForwardMessageIntent` discards it with `_`). Leaving `confidence` at its parser-derived level
        // left a decline-flagged-but-otherwise-confident parse invisible to both surfaces: the guard in
        // `process` still classified the `Outcome` as `.storedForReview`, but nothing about the
        // PERSISTED row said "low" — nothing querying the store would ever surface it again after this
        // call returns. Floor (never raise) the stored confidence to the review-queue level so the row
        // itself is reachable by every consumer, not just this one call's return value.
        if result.needsDeclineConfirmation, confidence.level != Confidence.reviewQueueLevel {
            confidence = Confidence(level: Confidence.reviewQueueLevel, score: min(confidence.score, Confidence.reviewCeiling))
        }
        return Transaction(
            id: id, accountId: resolveAccountId(result),
            amount: amount,
            direction: direction,
            date: result.date.value ?? receivedAt,
            merchantName: result.merchant.value,
            categoryId: result.category.value,
            confidence: confidence,
            status: result.needsDeclineConfirmation ? .declined : result.status,
            // FB2-51: parsed in-message location, or an opt-in region fill matched to the currency country.
            location: LocationResolver.resolve(
                rawMessage: result.rawMessage,
                currency: amount.currency,
                regionFillEnabled: FeatureFlags.persistedFillLocationFromRegion(),
                deviceRegion: Locale.current.region?.identifier
            ),
            rawMessage: DriftCaptureStore.isConsented() ? result.rawMessage : nil,
            // LP-5 (design decision B): a compact per-field provenance snapshot captured HERE, at write
            // time, from the `ParseResult` already in hand — never re-derived later by re-parsing
            // `rawMessage` (which the user can purge independently of the structured row; see
            // `Transaction.fieldProvenance`'s doc comment for why that would silently break).
            fieldProvenance: Self.fieldProvenanceMap(from: result, userSuppliedFields: userSuppliedFields)
        )
    }

    // MARK: - LP-5: per-field provenance snapshot (design decision B)

    /// One field's provenance source label, derived from the RESULT-LEVEL `ParseProvenance` stamp
    /// (`ParsingEngine` always sets this — see `withProvenance`) plus the FIELD's own confidence score.
    /// `ParsedField` carries no per-field layer tag of its own, but under the layered heuristic path each
    /// layer stamps an EXACT, distinct score (`ParseLayer.score`: 0.80 anchored, 0.60 keyword, 0.50
    /// positional, 0.35 salvage) — L4/salvage is distinguishable this way without threading a new field
    /// through `ParseResult` (out of this task's scope).
    ///
    /// FIX 7(d): a `"positional"` case here is DEAD CODE, not merely dormant — `fieldScore` can never equal
    /// `ParseLayer.positional.score` (0.50). `HeuristicParser.layeredParsedField` deliberately re-scores
    /// every `.positional`-tagged field to `Self.confidence` (0.6, medium), and that re-score is
    /// **load-bearing**, not a stale placeholder (verified against `layeredParsedField`'s own doc comment
    /// before removing this case): `HeuristicParser` has no L1/L2 counterpart for DATE, so on the
    /// overwhelming majority of real messages the layered path's REQUIRED date field is `.positional`;
    /// scoring it at the spec's bare 0.50 would pull `overallConfidence` for nearly every real fixture
    /// below 0.6 — the floor the (now-removed) parity harness asserted the layered path must never drop
    /// below. Changing that score to make this case reachable would be a real review-routing behaviour
    /// change (not just a display label), which is out of THIS fix's scope — so the dead case is removed
    /// instead, per the audit's own guidance. A field L3 alone resolved shows as the coarser `"heuristic"`
    /// bucket via `default`, same as it always has. Every other heuristic score also folds into
    /// `"heuristic"`, which is exactly the vocabulary the design calls for: template | heuristic | salvage
    /// | ai | user (no reachable `"positional"` bucket today).
    private static func fieldProvenanceSource(fieldScore: Double, resultProvenance: ParseProvenance) -> String {
        switch resultProvenance {
        case .aiFallback:
            return "ai"
        case .heuristic:
            switch fieldScore {
            case ParseLayer.salvage.score: return "salvage"
            default: return "heuristic"
            }
        case .genericTemplate, .customTemplate, .templateNoSender, .exactSender:
            return "template"
        case .unknown:
            return "heuristic"
        }
    }

    /// Build the provenance map for every field the parse actually extracted (a nil-valued `ParsedField`
    /// contributes no entry — there is nothing to attribute). `nil` when nothing was extracted at all,
    /// mirroring `TransactionDTO.encodeFieldProvenance`'s "empty stores as nil" convention.
    ///
    /// `userSuppliedFields` (LP-5 design decision B) — any kind in this set is stamped `.userSource` at a
    /// perfect score regardless of what `fieldProvenanceSource` would otherwise derive: a value the user
    /// just typed into the staged-partial completion sheet (`IngestionService.completeStaged`) is exactly
    /// as trustworthy as one they typed into `TransactionDetailView`'s editor, which stamps the same way.
    private static func fieldProvenanceMap(
        from result: ParseResult, userSuppliedFields: Set<ParsedFieldKind> = []
    ) -> [String: FieldProvenanceEntry]? {
        var map: [String: FieldProvenanceEntry] = [:]
        func add(_ kind: ParsedFieldKind, extracted: Bool, score: Double) {
            guard extracted else { return }
            if userSuppliedFields.contains(kind) {
                map[kind.rawValue] = FieldProvenanceEntry(source: FieldProvenanceEntry.userSource, score: 1.0)
                return
            }
            map[kind.rawValue] = FieldProvenanceEntry(
                source: fieldProvenanceSource(fieldScore: score, resultProvenance: result.provenance), score: score
            )
        }
        add(.amount, extracted: result.amount.isExtracted, score: result.amount.confidence.score)
        add(.direction, extracted: result.direction.isExtracted, score: result.direction.confidence.score)
        add(.date, extracted: result.date.isExtracted, score: result.date.confidence.score)
        add(.merchant, extracted: result.merchant.isExtracted, score: result.merchant.confidence.score)
        add(.accountRef, extracted: result.accountRef.isExtracted, score: result.accountRef.confidence.score)
        add(.balance, extracted: result.balance.isExtracted, score: result.balance.confidence.score)
        if result.needsDeclineConfirmation {
            map["status"] = FieldProvenanceEntry(source: "possibleDecline", score: 0)
        }
        return map.isEmpty ? nil : map
    }
}

// MARK: - JI-24: concrete "recently skipped as duplicate" recorder

/// JI-24 — concrete implementation of `SkippedDuplicateProviding` (declared in `ReviewQueueView.swift`
/// as a UI-facing protocol so the view depends only on that surface). This is the "wired in the
/// ingestion layer" implementation the protocol's doc promised but never had: a small ring of
/// transactions the pipeline dropped as duplicates, so the NF-012 "recently skipped" strip has
/// something to show, and "Keep it" has something to re-ingest (via the injected `reingest`, which the
/// production composition points at `IngestionService.reinstateAsNew`).
///
/// `@MainActor` to satisfy the protocol (it drives UI state); the ingestion call sites that `record` a
/// drop run off the main actor and `await` into it, which is an ordinary actor hop.
///
/// Not `public`: `SkippedDuplicateProviding`/`SkippedDuplicate` (declared in `ReviewQueueView.swift`) are
/// both internal, and every caller (`IngestionComposition`, `ReviewQueueView`, `ForwardMessageIntent`) is
/// in this same module — a `public` API surface referencing internal types wouldn't compile.
@MainActor
final class SkippedDuplicateStore: SkippedDuplicateProviding {

    private struct Dropped {
        let skipped: SkippedDuplicate
        let rawMessage: String
        let senderId: String?
        let source: ImportSource
    }

    /// Ring capacity — a working set for one review session, not a permanent log.
    static let capacity = 20

    private var dropped: [Dropped] = []
    private var saving: Set<UUID> = []
    private let retentionAllowed: @Sendable () -> Bool
    private let reingest: @Sendable (_ rawMessage: String, _ senderId: String?, _ source: ImportSource) async throws -> IngestionService.Outcome

    /// `nonisolated`: this only assigns a `let` stored property, so construction doesn't itself need
    /// main-actor isolation — which is what lets `IngestionComposition.skippedDuplicates` (a plain,
    /// non-actor-isolated `static let`) construct this synchronously without an `await`.
    nonisolated init(
        retentionAllowed: @escaping @Sendable () -> Bool = { DriftCaptureStore.isConsented() },
        reingest: @escaping @Sendable (_ rawMessage: String, _ senderId: String?, _ source: ImportSource) async throws -> IngestionService.Outcome
    ) {
        self.retentionAllowed = retentionAllowed
        self.reingest = reingest
    }

    var recentlySkipped: [SkippedDuplicate] {
        guard retentionAllowed() else { clear(); return [] }
        return dropped.map(\.skipped)
    }

    func clear() { dropped.removeAll() }

    /// Record one message the ingestion pipeline just collapsed to `.duplicate`. Newest first, ring-
    /// capped at `capacity` (oldest drops silently age out — they were, after all, judged duplicates).
    func record(rawMessage: String, senderId: String?, source: ImportSource, summary: String) {
        guard retentionAllowed() else { clear(); return }
        guard SettlementEvidence.nonMovementStatus(in: rawMessage) == nil,
              !SettlementEvidence.isAdvisoryAlert(rawMessage, source: source),
              SettlementEvidence.providerReceipt(rawMessage, source: source) == nil else { return }
        dropped.insert(
            Dropped(skipped: SkippedDuplicate(summary: summary), rawMessage: rawMessage,
                   senderId: senderId, source: source),
            at: 0
        )
        if dropped.count > Self.capacity,
           let index = dropped.lastIndex(where: { !saving.contains($0.skipped.id) }) {
            dropped.remove(at: index)
        }
    }

    func reinstate(_ skipped: SkippedDuplicate) async -> ReinstatementResult {
        guard retentionAllowed() else { clear(); return .missing }
        guard let entry = dropped.first(where: { $0.skipped.id == skipped.id }) else { return .missing }
        guard saving.insert(skipped.id).inserted else { return .busy }
        defer { saving.remove(skipped.id) }
        do {
            try Task.checkCancellation()
            let outcome = try await CaptureClaimJournal.$recoveryID.withValue(skipped.id) {
                try await reingest(entry.rawMessage, entry.senderId, entry.source)
            }
            switch outcome {
            case .stored(let transaction), .storedForReview(let transaction, _):
                dropped.removeAll { $0.skipped.id == skipped.id }
                return .saved(transaction.id)
            case .duplicate, .unrecognized:
                return .unresolved
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
    }

    func dismiss(_ skipped: SkippedDuplicate) {
        guard !saving.contains(skipped.id) else { return }
        dropped.removeAll { $0.skipped.id == skipped.id }
    }
}

// MARK: - LP-5: concrete staged-partial-parse provider (design decision A)

/// Concrete implementation of `PendingParseProviding` (declared in `ReviewQueueView.swift` as a UI-facing
/// protocol, mirroring `SkippedDuplicateProviding`/`SkippedDuplicateStore` immediately above) — wires the
/// file-backed `PendingParseStore` to the review queue's staged-partial section.
///
/// Deliberately thin: `PendingParseStore`'s `nonisolated` static helpers already do the file IO safely
/// from any thread, so this holds no state of its own beyond the two collaborators — a live `staged`
/// read re-reads the file (cheap: TTL/count-bounded to ~150 entries), so a partial staged by a background
/// ingest while the queue was open is picked up the next time the view reloads, with no separate
/// "reload()" bookkeeping to keep in sync.
@MainActor
final class PendingParseReviewProvider: PendingParseProviding {

    private let ingestion: IngestionService
    private let fileURL: URL

    /// `nonisolated`: only assigns `let`s, matching `SkippedDuplicateStore.init` immediately above — lets
    /// `IngestionComposition.pendingParses` (a plain, non-actor-isolated `static let`) construct this
    /// synchronously without an `await`.
    nonisolated init(ingestion: IngestionService, fileURL: URL = PendingParseStore.defaultFileURL) {
        self.ingestion = ingestion
        self.fileURL = fileURL
    }

    var staged: [PendingParse] { DriftCaptureStore.isConsented() ? PendingParseStore.load(fileURL: fileURL) : [] }

    /// Promote through `IngestionService.completeStaged` — the NORMAL ingestion tail, so dedup, account
    /// mapping, and balance reconciliation all fire correctly. `completeStaged` itself clears the staged
    /// entry once a real `Transaction` lands; nothing further to do here on success.
    func complete(_ pending: PendingParse, amount: Money?, direction: TransactionDirection?) async -> Bool {
        guard let outcome = try? await ingestion.completeStaged(pending, amount: amount, direction: direction) else {
            return false
        }
        switch outcome {
        case .stored, .storedForReview: return true
        case .duplicate, .unrecognized: return false
        }
    }

    func dismiss(_ pending: PendingParse) {
        PendingParseStore.removeByKey(pending.id, fileURL: fileURL)
    }
}
