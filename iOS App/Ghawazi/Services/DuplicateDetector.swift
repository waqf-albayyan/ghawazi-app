// Heuristics that prevent importing the same message or transaction twice.
import Foundation

/// Decides whether an incoming message / parsed transaction has already been ingested.
///
/// Shortcuts forwarding and re-syncs will resend the same SMS, so intake must be idempotent.
/// The detector is **pure, deterministic, and offline** (no AI, no storage) — it computes two
/// stable keys and the caller (the v0.3.0 `IngestionService`, via `DuplicateLedger`) decides what
/// to do when a key has been seen before.
///
/// Two independent keys catch the two ways a "duplicate" shows up:
///   1. **Raw fingerprint** — the normalized message text. Catches a re-forwarded SMS whose body is
///      byte-for-byte the same modulo whitespace/case. Works even when the message did not parse
///      (unknown bank, OTP) — we still avoid re-processing identical text.
///   2. **Content signature** — bank + account + amount + direction + exact timestamp pulled from a
///      `ParseResult`. Catches the *same transaction* arriving as *different text* (e.g. forwarded
///      with a `Fwd:` prefix, or re-sent by a different source path).
///
/// The signature is intentionally **exact** (timestamp to the second, no fuzzy time window):
/// merging two genuinely distinct transactions would silently drop real money data, which is worse
/// than occasionally failing to dedupe. Fuzzier matching, if ever needed, should be tuned against
/// real data (Stage 11) rather than guessed at here.
public struct DuplicateDetector: Sendable {

    public init() {}

    /// Never store normalized bank messages in UserDefaults. Legacy plaintext
    /// keys are converted on decode and disappear on the next successful write.
    static func digest(_ raw: String) -> String {
        PendingParse.key(for: DuplicateDetector().rawFingerprint(raw))
    }

    static func digest<T: Encodable>(of value: T?) throws -> String? {
        guard let value else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return PendingParse.key(for: try encoder.encode(value).base64EncodedString())
    }

    // MARK: - Keys

    /// Normalized message text used as the raw-identity key: trimmed, lowercased, and with every
    /// run of whitespace collapsed to a single space. This absorbs trivial transport differences
    /// (trailing newlines, re-wrapping, case) without touching the meaningful content. Lowercasing
    /// is a no-op for Arabic (no case), so Arabic messages are handled identically.
    public func rawFingerprint(_ rawMessage: String) -> String {
        // PERF-011: fast path for the common case (already-normalized ASCII, e.g. a fingerprint
        // rederived from a `ParseResult.rawMessage` that was itself normalized on ingest, or plain
        // English SMS with single spaces). A single ASCII scan avoids the 4-allocation
        // components/filter/joined/lowercased chain when the string provably needs no change:
        // every scalar must be ASCII, non-uppercase, contain no whitespace other than a single
        // ' ' 0x20, and have no leading/trailing/doubled spaces. Any deviation falls through to the
        // Unicode-correct slow path below, so behavior is identical: `TemplateRegex.normalize` only
        // ever touches non-ASCII scalars, so it is always a no-op on text that passes this scan.
        if rawMessage.utf8.withContiguousStorageIfAvailable({ buffer -> Bool in
            var previousWasSpace = true // treat start-of-string as space so a leading ' ' is rejected
            for byte in buffer {
                if byte >= 0x80 { return false }            // non-ASCII: slow path (may lowercase)
                if byte == 0x20 {                            // ' '
                    if previousWasSpace { return false }     // leading or doubled space
                    previousWasSpace = true
                    continue
                }
                // Any whitespace/control other than ' ' means normalization would change the string.
                if byte <= 0x20 || byte == 0x7F { return false }
                if byte >= 0x41 && byte <= 0x5A { return false } // 'A'...'Z': would be lowercased
                previousWasSpace = false
            }
            return !previousWasSpace                          // trailing space (also true for empty)
        }) == true {
            return rawMessage
        }
        // P-14: fold Arabic-Indic/Persian/full-width digits, Arabic decimal/thousands marks, exotic
        // spaces, and bidi/zero-width control marks through the SAME normalizer the parser runs before
        // matching. Without this, two forwards of the same unparsed message (an OTP/promo) that differ
        // only in these cosmetic encodings (e.g. Arabic-Indic vs ASCII digits) fingerprint differently
        // and get re-processed as "new" every time instead of recognized as an exact repeat.
        return TemplateRegex.normalize(rawMessage)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    /// Content key for a parsed *transaction*. Returns `nil` when `result` is not a transaction
    /// (a balance-only notice or a failed parse lacks the required amount/direction/date), so such
    /// messages are deduped only by their raw text, never merged by content.
    public func signature(for result: ParseResult) -> Signature? {
        guard result.status.affectsBalance, !result.needsDeclineConfirmation,
              let amount = result.amount.value,
              let direction = result.direction.value,
              let date = result.date.value else {
            return nil
        }
        return Signature(
            bankId: result.bankId,
            accountRef: result.accountRef.value,
            amountMinor: amount.amountMinor,
            currencyCode: amount.currency.code,
            direction: direction,
            dateEpochSeconds: Int64(date.timeIntervalSince1970.rounded()),
            currencyScale: amount.currency.minorUnitScale,
            merchantDigest: result.merchant.value.map { Self.digest($0) },
            balanceDigest: result.balance.value.map { Self.digest($0.currency.code + "/" + String($0.amountMinor)) }
        )
    }

    // MARK: - Pairwise / collection checks (stateless)

    /// Two parsed results are duplicates when their raw fingerprints match, or when both yield the
    /// same content signature.
    public func isDuplicate(_ lhs: ParseResult, of rhs: ParseResult) -> Bool {
        if rawFingerprint(lhs.rawMessage) == rawFingerprint(rhs.rawMessage) { return true }
        if let a = signature(for: lhs), let b = signature(for: rhs) { return a == b }
        return false
    }

    /// True when `candidate` duplicates any element of `existing`.
    public func containsDuplicate(of candidate: ParseResult, in existing: [ParseResult]) -> Bool {
        existing.contains { isDuplicate(candidate, of: $0) }
    }

    /// A content key identifying one transaction. Equality across two of these means "same event".
    public struct Signature: Hashable, Sendable, Codable {
        public let bankId: String?
        public let accountRef: String?
        public let amountMinor: Int64
        public let currencyCode: String
        public let direction: TransactionDirection
        public let dateEpochSeconds: Int64
        // Two legitimate same-second charges may differ only by the merchant
        // or ending balance. Do not keep those values as plaintext in defaults.
        public let currencyScale: Int?
        public let merchantDigest: String?
        public let balanceDigest: String?
    }
}

/// A running record of what has already been ingested, so a stream of messages can be deduped in
/// one pass without re-scanning history. This is the surface the v0.3.0 `IngestionService` uses:
/// `registerIfNew` returns `false` for a duplicate (skip it) and `true` for genuinely new input
/// (proceed to store it).
///
/// **Cross-launch idempotency (ACC-09).** The seen-key sets are small and serializable, so the
/// ledger is `Codable` and persisted via `DuplicateLedgerStore`. Without persistence the ledger
/// lived only in memory: after an app/background relaunch a re-forwarded SMS (Shortcuts resending,
/// re-sync) was no longer recognized and got ingested again, double-counting spend in every report.
/// Background SDK launches are short-lived, so this fired routinely. The ledger now survives
/// relaunches, mirroring `BalanceLedgerStore` beside it.
///
/// **Bounded size.** Persisted state must not grow without limit, so the ledger keeps insertion
/// order and evicts the oldest entries past `maxEntries` (FIFO). The cap is generous enough that
/// real-world re-forward windows (days of SMS) stay covered while the on-disk blob stays small.
public struct DuplicateLedger: Sendable, Codable {

    /// Upper bound on retained raw fingerprints / signatures. Oldest entries are evicted first.
    /// Sized for many weeks of typical SMS volume while keeping the persisted blob tiny.
    public static let defaultMaxEntries = 5_000

    private let detector: DuplicateDetector
    private let maxEntries: Int
    // Sets give O(1) membership; the parallel ordered arrays let us evict oldest-first (FIFO) once
    // `maxEntries` is exceeded, keeping the persisted ledger bounded.
    private var seenRawFingerprints: Set<String> = []
    private var seenSignatures: Set<DuplicateDetector.Signature> = []
    private var fingerprintOrder: [String] = []
    private var signatureOrder: [DuplicateDetector.Signature] = []

    public init(detector: DuplicateDetector = DuplicateDetector(),
                maxEntries: Int = DuplicateLedger.defaultMaxEntries) {
        self.detector = detector
        self.maxEntries = max(1, maxEntries)
    }

    // The detector is stateless/pure, so it is not serialized — only the seen keys and the cap are.
    // Decoding reconstructs the ordered arrays from the persisted order (older blobs that predate the
    // order arrays fall back to the set contents).
    private enum CodingKeys: String, CodingKey {
        case seenRawFingerprints, seenSignatures, fingerprintOrder, signatureOrder, maxEntries, digested
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.detector = DuplicateDetector()
        self.maxEntries = max(1, try c.decodeIfPresent(Int.self, forKey: .maxEntries)
            ?? DuplicateLedger.defaultMaxEntries)
        let decodedFingerprints = try c.decodeIfPresent(Set<String>.self, forKey: .seenRawFingerprints) ?? []
        let decodedSignatures = try c.decodeIfPresent(Set<DuplicateDetector.Signature>.self,
                                                      forKey: .seenSignatures) ?? []
        // ING-31: `fingerprintOrder`/`signatureOrder` carry the FIFO insertion order that eviction
        // depends on. A legacy blob (written before these arrays existed) has only the unordered sets.
        // Rebuilding order from a `Set` yields nondeterministic iteration order, so FIFO eviction would
        // drop *arbitrary* (not oldest) entries — a recently-forwarded SMS could be evicted while stale
        // ones survive, re-admitting duplicates. Rather than evict at random, start such legacy ledgers
        // empty: a one-time loss of membership (worst case a single re-forward re-ingested once) is far
        // safer than a permanently order-corrupted ledger.
        if let fingerprintOrder = try c.decodeIfPresent([String].self, forKey: .fingerprintOrder),
           let signatureOrder = try c.decodeIfPresent([DuplicateDetector.Signature].self,
                                                       forKey: .signatureOrder) {
            let digested = try c.decodeIfPresent(Bool.self, forKey: .digested) == true
            self.seenRawFingerprints = digested ? decodedFingerprints : Set(decodedFingerprints.map { DuplicateDetector.digest($0) })
            self.seenSignatures = decodedSignatures
            self.fingerprintOrder = digested ? fingerprintOrder : fingerprintOrder.map { DuplicateDetector.digest($0) }
            self.signatureOrder = signatureOrder
        } else {
            self.seenRawFingerprints = []
            self.seenSignatures = []
            self.fingerprintOrder = []
            self.signatureOrder = []
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(true, forKey: .digested)
        try c.encode(seenRawFingerprints, forKey: .seenRawFingerprints)
        try c.encode(seenSignatures, forKey: .seenSignatures)
        try c.encode(fingerprintOrder, forKey: .fingerprintOrder)
        try c.encode(signatureOrder, forKey: .signatureOrder)
        try c.encode(maxEntries, forKey: .maxEntries)
    }

    /// Whether this message/result has already been seen, without recording it.
    public func isDuplicate(rawMessage: String, result: ParseResult? = nil) -> Bool {
        isDuplicate(fingerprint: DuplicateDetector.digest(rawMessage), result: result)
    }

    // PE-041: membership check against an already-computed fingerprint. `registerIfNew` derives the
    // fingerprint once and threads it here, avoiding the second `rawFingerprint` pass (a 4-alloc
    // `components(separatedBy:).filter.joined.lowercased()` chain) it previously paid per message.
    private func isDuplicate(fingerprint: String, result: ParseResult?) -> Bool {
        if seenRawFingerprints.contains(fingerprint) { return true }
        if let result, let sig = detector.signature(for: result), seenSignatures.contains(sig) {
            return true
        }
        return false
    }

    /// Records the message/result if new and returns `true`; returns `false` (recording nothing
    /// extra) when it duplicates something already seen.
    @discardableResult
    public mutating func registerIfNew(rawMessage: String, result: ParseResult? = nil) -> Bool {
        // PE-041: compute the raw fingerprint exactly once and reuse it for both the duplicate
        // check and the insert. Previously `registerIfNew` paid the string-splitting chain twice
        // per message (once inside `isDuplicate`, once to insert) — 2× the allocations on a batch.
        let fingerprint = DuplicateDetector.digest(rawMessage)
        if isDuplicate(fingerprint: fingerprint, result: result) { return false }
        seenRawFingerprints.insert(fingerprint)
        fingerprintOrder.append(fingerprint)
        if let result, let sig = detector.signature(for: result) {
            seenSignatures.insert(sig)
            signatureOrder.append(sig)
        }
        evictIfNeeded()
        return true
    }

    /// Convenience for callers that already hold a `ParseResult` (its own `rawMessage` is used).
    @discardableResult
    public mutating func registerIfNew(_ result: ParseResult) -> Bool {
        registerIfNew(rawMessage: result.rawMessage, result: result)
    }

    /// JI-07: undo a claim `registerIfNew` made, for a caller that claimed a message but then failed to
    /// actually persist what it claimed (e.g. a store-insert threw after the ledger already marked the
    /// message seen). Without this, a genuine transient failure permanently claims the message: a retry
    /// of the exact same forward is told "already recorded" forever, even though nothing was ever stored.
    /// Safe to call when the fingerprint/signature isn't present (a no-op) — e.g. a caller that never
    /// actually claimed this message, or a duplicate that was correctly reported as such.
    public mutating func unregister(rawMessage: String, result: ParseResult? = nil) {
        let fingerprint = DuplicateDetector.digest(rawMessage)
        if let index = fingerprintOrder.firstIndex(of: fingerprint) {
            fingerprintOrder.remove(at: index)
            seenRawFingerprints.remove(fingerprint)
        }
        if let result, let sig = detector.signature(for: result),
           let index = signatureOrder.firstIndex(of: sig) {
            signatureOrder.remove(at: index)
            seenSignatures.remove(sig)
        }
    }

    /// Number of distinct messages recorded so far (raw-identity count).
    public var count: Int { seenRawFingerprints.count }

    /// FIFO eviction: drop the oldest fingerprints/signatures once either set exceeds `maxEntries`,
    /// keeping the persisted ledger bounded. Skipping entries already evicted keeps order arrays and
    /// sets consistent even if the same key was somehow re-queued.
    private mutating func evictIfNeeded() {
        while fingerprintOrder.count > maxEntries {
            let oldest = fingerprintOrder.removeFirst()
            seenRawFingerprints.remove(oldest)
        }
        while signatureOrder.count > maxEntries {
            let oldest = signatureOrder.removeFirst()
            seenSignatures.remove(oldest)
        }
    }
}

/// On-device persistence for the dedup ledger, so cross-launch idempotency holds (ACC-09).
/// Mirrors `BalanceLedgerStore`: a `nonisolated` load/save against `UserDefaults`, used by the
/// background ingestion composition root so a re-forwarded SMS after a relaunch is still recognized
/// as a duplicate instead of being ingested again.
public enum DuplicateLedgerStore {
    nonisolated static let storageKey = "ghawazi.duplicateLedger"

    public static func load(defaults: UserDefaults = .standard) -> DuplicateLedger {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(DuplicateLedger.self, from: data) else {
            return DuplicateLedger()
        }
        return decoded
    }

    public static func save(_ ledger: DuplicateLedger, defaults: UserDefaults = .standard) {
        DefaultsJSON.persist(ledger, forKey: storageKey, in: defaults)
    }
}
