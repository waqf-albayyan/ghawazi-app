// Premium multi-device sync using server pull/push and per-device cursors.
//
// v0.8.4-alpha. Sync is a **premium** feature layered on top of the offline-first core: nothing here
// runs unless the user is signed in (a bearer token is available) and sync is invoked. The app is
// fully usable with this turned off (entitlement gating lands in Stage 9).
//
// MODEL
// The device keeps a `baseline` = the last set of rows it agreed with the server on. `push()` sends
// only rows that differ from the baseline (a delta — so the server isn't thrashed with unchanged
// rows), and `pull()` applies server changes since a cursor. Edit conflicts use server-versioned
// **last-write-wins** (B3): on pull, a row with an *unpushed local edit* is kept (and re-pushed)
// unless the server's version token has demonstrably advanced past our baseline. Delete-vs-edit is
// resolved **tombstone-wins** (S-08): a pulled tombstone always removes the local row — even one with
// a pending edit — matching the server's tombstone-preserving semantics (`_shared/sync.ts` never
// revives a tombstoned row from a live push), with the SEC-100 recovery window as the safety net.
//
// Raw message text is never synced (it stays device-local for retention control), so change detection
// compares rows by their wire form, which excludes `rawMessage`.
//
// LP-5 (design decisions A + B): `Transaction.fieldProvenance` is likewise NOT part of `TransactionWire`
// — it is supplementary, device-local audit data (which parser layer produced each field), not something
// another device needs to see or that changes what the transaction IS. Leaving it out keeps this task's
// server footprint at zero (no wire-schema/migration change) and matches how `rawMessage` is already
// handled here. Staged partial parses (`PendingParse`/`PendingParseStore`) never reach this file at all —
// they are promoted through the normal ingestion path into a real `Transaction` before sync ever sees them.
import Foundation
import CryptoKit

// MARK: - Root-key derivation / domain separation (SEC-057)

/// SEC-057: domain-separated sub-key derivation from a single high-entropy root Keychain secret.
///
/// A device holds ONE random 256-bit root key in the Keychain (`KeychainBackupKeyStore`). Using that
/// root DIRECTLY for two different jobs — at-rest backup/export encryption AND sync request/HMAC signing
/// — means one leaked key can BOTH decrypt backups and forge signed requests. Instead each job derives
/// its own sub-key via HKDF-SHA256 under a distinct `info` label, so the sub-keys are cryptographically
/// independent: leaking the signing sub-key reveals nothing about the backup sub-key (or the root), and
/// vice versa, and HKDF is one-way so a sub-key can't be walked back to the root.
///
/// Purely a key-shaping layer — it changes no wire/at-rest format on its own; each consumer opts in and
/// keeps a compatibility path for material produced before the split.
public enum GhawaziRootKeyDerivation {
    /// The independent purposes a sub-key can serve. The raw value is bound into HKDF `info` (the domain
    /// separator), so it is a STABLE contract: never rename an existing case or change its raw string —
    /// that would derive a different key and orphan every artifact produced under the old label.
    public enum Purpose: String, Sendable {
        /// At-rest backup/export encryption (the AES-GCM envelope password in `EncryptedExportCoder`).
        case backupEncryption = "ghawazi.backup.encryption.v1"
        /// Sync request/HMAC signing (the SH-059 replay/tamper binding in `SyncRequestSigner`).
        case syncSigning = "ghawazi.sync.signing.v1"
    }

    /// Derive the 256-bit sub-key for `purpose` from `root` via HKDF-SHA256. The purpose's raw label is
    /// the HKDF `info`; no salt is used because the root key is already a uniformly-random 256-bit value
    /// (HKDF's "strong input keying material" case, where a salt adds nothing).
    public static func subKey(root: Data, purpose: Purpose) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: root),
            info: Data(purpose.rawValue.utf8),
            outputByteCount: 32
        )
    }

    /// The derived sub-key for `purpose` as raw `Data`, for a consumer that needs bytes (e.g. a
    /// passphrase-based coder) rather than a `SymmetricKey`.
    public static func subKeyData(root: Data, purpose: Purpose) -> Data {
        subKey(root: root, purpose: purpose).withUnsafeBytes { Data($0) }
    }
}

// MARK: - Request binding / replay protection (SH-059)

/// SH-059: client-side request signer that binds a mutating sync request to a short time window and to
/// its exact body, closing the replay window that a bearer-only JWT leaves open (a captured request is
/// replayable for the token's ~1h lifetime; on a destructive endpoint that replay is irreversible).
///
/// The device computes an HMAC-SHA256 over a canonical string of `timestamp · method · path ·
/// SHA256(body)` using a per-install signing key the edge also holds, and emits two headers
/// (`X-Ghawazi-Timestamp`, `X-Ghawazi-Signature`). The edge re-derives the same MAC and rejects the
/// request if the timestamp is outside a tight skew window or the MAC doesn't match — so a captured
/// body can't be replayed (timestamp ages out) and can't be tampered (body hash is in the MAC).
///
/// Deterministic-first / offline-first: this is **purely additive**. When no signer is configured the
/// request is sent exactly as before (bearer-only), so the offline-capable core and the existing edge
/// contract are untouched until the server is wired to verify (reported as a cross-file need). The
/// signing key is supplied by the caller (e.g. from a per-install Keychain secret) — never hardcoded.
public struct SyncRequestSigner: Sendable {
    /// Header carrying the unix-epoch (seconds) timestamp the edge checks against its skew window.
    public static let timestampHeader = "X-Ghawazi-Timestamp"
    /// Header carrying the lowercase-hex HMAC-SHA256 signature.
    public static let signatureHeader = "X-Ghawazi-Signature"

    private let key: SymmetricKey
    /// Clock injection so a test can pin "now"; production uses the real wall clock.
    private let now: @Sendable () -> Date

    /// `keyData` is the raw shared secret (≥16 bytes recommended). Held as a `SymmetricKey` so the
    /// bytes are zeroed by CryptoKit on release rather than lingering in a `Data` buffer.
    public init(keyData: Data, now: @escaping @Sendable () -> Date = { Date() }) {
        self.key = SymmetricKey(data: keyData)
        self.now = now
    }

    /// SEC-057: build a signer whose HMAC key is the DERIVED sync-signing sub-key of `rootKey`, not the
    /// root secret itself. Prefer this over `init(keyData:)` whenever the material comes from the shared
    /// root Keychain key: the signing sub-key is HKDF-independent of the backup-encryption sub-key, so a
    /// leaked backup key (or backup passphrase) can never be turned around to forge a signed sync request,
    /// and neither sub-key exposes the root. Behavior is otherwise identical — same canonical string,
    /// same headers — the only difference is which key bytes feed the HMAC.
    public init(rootKey: Data, now: @escaping @Sendable () -> Date = { Date() }) {
        self.key = GhawaziRootKeyDerivation.subKey(root: rootKey, purpose: .syncSigning)
        self.now = now
    }

    /// Internal: rebuild with the same key but a different clock (see `offset(by:)`).
    private init(key: SymmetricKey, now: @escaping @Sendable () -> Date) {
        self.key = key
        self.now = now
    }

    /// S-15: a copy of this signer whose clock is shifted by `interval` seconds. Used for the single
    /// skew-recovery retry: when a signed request 401s and the response carries a `Date` header, the
    /// client re-signs with `serverDate − deviceNow` applied, so a device whose wall clock is outside
    /// the edge's 300s window isn't locked out of sync forever with an opaque 401.
    public func offset(by interval: TimeInterval) -> SyncRequestSigner {
        let base = now
        return SyncRequestSigner(key: key, now: { base().addingTimeInterval(interval) })
    }

    /// The canonical signing string the edge must reconstruct byte-for-byte. Path is the function's
    /// URL path (e.g. `/functions/v1/sync-push`) so a captured body can't be replayed against a
    /// *different* endpoint, and the body hash binds the exact payload.
    static func canonicalString(timestamp: Int, method: String, path: String, body: Data) -> String {
        let bodyHash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        return "\(timestamp).\(method.uppercased()).\(path).\(bodyHash)"
    }

    /// Headers to attach to the request: a current timestamp and the HMAC over the canonical string.
    /// Returned as a dictionary (rather than mutating the request) so the value is unit-testable.
    public func headers(method: String, path: String, body: Data) -> [String: String] {
        let timestamp = Int(now().timeIntervalSince1970)
        let canonical = Self.canonicalString(timestamp: timestamp, method: method, path: path, body: body)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)
        let signature = mac.map { String(format: "%02x", $0) }.joined()
        return [Self.timestampHeader: String(timestamp), Self.signatureHeader: signature]
    }

    /// Stamp a request in place with the timestamp + signature headers (SH-059 convenience).
    public func sign(_ request: inout URLRequest) {
        let method = request.httpMethod ?? "POST"
        let path = request.url?.path ?? ""
        let body = request.httpBody ?? Data()
        for (field, value) in headers(method: method, path: path, body: body) {
            request.setValue(value, forHTTPHeaderField: field)
        }
    }
}

// MARK: - Wire shapes (mirror the server's camelCase JSON exactly; dates are ISO8601 strings)

/// SEC-82 — sanity bounds for numeric fields arriving from an untrusted source (imported backup file or
/// a compromised sync server). Impossible scales and out-of-range money are rejected before any store
/// write; a stray confidence score is clamped.
enum WireNumericBounds {
    /// Known real minor-unit scales span 0 (JPY/KWD-less) … 3 (OMR/BHD/KWD baisa/fils). Allow a little
    /// headroom (4) for a future currency, but reject anything beyond — a 1000000x scale is corruption.
    static func isValidScale(_ scale: Int) -> Bool { (0...4).contains(scale) }

    /// Cap the magnitude of an imported amount well below Int64 overflow while staying far above any real
    /// balance (10^15 minor units = 10^12 OMR). Rejects a hostile value engineered to overflow later math.
    static let maxAmountMinor: Int64 = 1_000_000_000_000_000
    static func isValidAmount(_ minor: Int64) -> Bool { minor.magnitude <= UInt64(maxAmountMinor) }

    /// Clamp a confidence score into its defined 0…1 range.
    static func clampedScore(_ score: Double) -> Double {
        guard score.isFinite else { return 0 }
        return min(max(score, 0), 1)
    }
}

public struct AccountWire: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let bankName: String?
    public let type: String
    public let currencyCode: String
    public let currencyScale: Int
    public let isArchived: Bool
    /// SEC-04 — additive account fields that were previously dropped on the wire, so an opening-balance /
    /// credit-limit / masked-reference / IBAN-tail / ownership-share edit survives a portable export→import
    /// round-trip (and is ready to survive sync once the server mirrors these columns). All optional for
    /// back-compat: a payload written before these existed (or a server that doesn't yet return them)
    /// decodes each as nil, reconstructing the account exactly as the prior mapper did.
    /// Opening balance / credit limit are minor units + their own scale (never assume 2 decimals — OMR = 3).
    public let openingBalanceMinor: Int64?
    public let openingBalanceScale: Int?
    public let openingBalanceAsOf: String?
    public let creditLimitMinor: Int64?
    public let creditLimitScale: Int?
    public let maskedReference: String?
    public let ibanTail: String?
    public let ownershipShareBasisPoints: Int?
    /// ISO8601 tombstone timestamp from the server. Optional so push payloads need no changes.
    /// A non-nil value means the server has soft-deleted this account; pull() removes it locally.
    public let deletedAt: String?
    /// B3: the row's SERVER-assigned `updated_at` version token (present only on pulled wires; nil on a
    /// device-built/push wire — the server owns it). `pull()` compares it to the baseline's recorded
    /// version to resolve a concurrent-edit conflict deterministically. Optional/back-compat: a payload
    /// without it decodes as nil (→ treated as "no server version", which keeps a local edit).
    public let updatedAt: String?

    /// Build the wire for a live row (no tombstone). Kept as the primary initializer used for diffing.
    public init(_ account: Account) { self.init(account, deletedAt: nil) }

    /// SEC-24: build the wire for `account`, optionally carrying a tombstone timestamp so `push()` can
    /// deliver an explicit removal marker. All business fields are the
    /// row's real, server-valid values; `deletedAt` non-nil marks it deleted so the server soft-deletes
    /// it and other devices remove it. `nil` reproduces the prior live-wire behavior exactly.
    public init(_ account: Account, deletedAt: String?) {
        self.id = account.id.uuidString
        // S-04: clamp name/bankName to the server's MAX_NAME_LEN bound on egress (mirrors the SH-043
        // note clamp). The server 400s the whole push for one over-long field, so the device must never
        // emit one; the local domain row keeps the full string — only the egress copy is bounded.
        self.name = AccountWire.boundedName(account.name)
        self.bankName = account.bankName.map(AccountWire.boundedName)
        self.type = account.type.rawValue
        self.currencyCode = account.currency.code
        self.currencyScale = account.currency.minorUnitScale
        self.isArchived = account.isArchived
        // SEC-04: capture the previously-dropped account fields. Money carries its own currency scale so
        // a 3-decimal opening balance/limit never round-trips as 2 decimals.
        self.openingBalanceMinor = account.openingBalance?.amountMinor
        self.openingBalanceScale = account.openingBalance?.currency.minorUnitScale
        self.openingBalanceAsOf = account.openingBalanceAsOf.map(SyncDate.string)
        self.creditLimitMinor = account.creditLimit?.amountMinor
        self.creditLimitScale = account.creditLimit?.currency.minorUnitScale
        self.maskedReference = account.maskedReference
        self.ibanTail = account.ibanTail
        self.ownershipShareBasisPoints = account.ownershipShareBasisPoints
        self.deletedAt = deletedAt
        self.updatedAt = nil // server-owned; only set when decoded from a pull
    }

    /// S-04: maximum account name / bank name length emitted on the wire — the server's `MAX_NAME_LEN`
    /// (`_shared/sync.ts`). Kept in lockstep with the edge so a valid local row can never 400 a push.
    static let maxNameLength = 200

    /// S-04: clamp a name to `maxNameLength` characters for egress. Truncates on a character boundary
    /// (not a UTF-16 unit) so a trailing multi-scalar grapheme is never split (mirrors `boundedNote`).
    static func boundedName(_ name: String) -> String {
        name.count <= maxNameLength ? name : String(name.prefix(maxNameLength))
    }

    /// Reconstruct the domain account, or `nil` if an enum/uuid field is unrecognized.
    public func toAccount() -> Account? {
        guard let uuid = UUID(uuidString: id), let accountType = AccountType(rawValue: type),
              WireNumericBounds.isValidScale(currencyScale) else { return nil }   // SEC-82
        // SEC-04: reconstruct the additive money fields in their own persisted scale (falling back to the
        // account currency code's scale when a legacy payload omitted the scale), bounds-checking each so a
        // hostile/compromised source can't inject an out-of-range amount or impossible scale (SEC-82).
        let openingBalance = openingBalanceMinor.flatMap { minor -> Money? in
            guard WireNumericBounds.isValidAmount(minor) else { return nil }
            let scale = openingBalanceScale ?? currencyScale
            guard WireNumericBounds.isValidScale(scale) else { return nil }
            return Money(amountMinor: minor, currency: Currency(code: currencyCode, minorUnitScale: scale))
        }
        let creditLimit = creditLimitMinor.flatMap { minor -> Money? in
            guard WireNumericBounds.isValidAmount(minor) else { return nil }
            let scale = creditLimitScale ?? currencyScale
            guard WireNumericBounds.isValidScale(scale) else { return nil }
            return Money(amountMinor: minor, currency: Currency(code: currencyCode, minorUnitScale: scale))
        }
        return Account(
            id: uuid,
            name: name,
            bankName: bankName,
            type: accountType,
            currency: Currency(code: currencyCode, minorUnitScale: currencyScale),
            isArchived: isArchived,
            openingBalance: openingBalance,
            openingBalanceAsOf: openingBalanceAsOf.flatMap(SyncDate.date),
            creditLimit: creditLimit,
            maskedReference: maskedReference,
            ibanTail: ibanTail,
            // The Account initializer clamps this into [0, 100%]; nil (legacy) → default full ownership.
            ownershipShareBasisPoints: ownershipShareBasisPoints ?? Account.fullOwnershipBasisPoints
        )
    }
}

public struct TransactionWire: Codable, Equatable, Sendable {
    public let id: String
    public let accountId: String
    public let amountMinor: Int64
    public let originalAmountMinor: Int64?
    public let originalCurrencyCode: String?
    public let originalCurrencyScale: Int?
    public let currencyCode: String
    /// Persisted minor-unit scale (INF#44). Optional for backward compatibility with payloads written
    /// before this field existed; when nil, the reader falls back to the code's known scale. Carrying it
    /// explicitly stops a 3-decimal currency (OMR/BHD/KWD) from being re-derived as 2 decimals — a 1000x
    /// mis-scale — if the code is ever absent from the known-scales table.
    public let currencyScale: Int?
    public let direction: String
    public let occurredAt: String
    public let merchantName: String?
    public let categoryId: String?
    public let confidenceLevel: String
    public let confidenceScore: Double
    /// Settlement status (INF#41). Optional for backward compatibility; nil reads back as `.posted`.
    /// Without this, a `.reversed` row round-trips as `.posted` and loses its pill on the second device.
    public let status: String?
    public let note: String?
    /// Branch / location (FB2-51). User-editable, so it must round-trip across devices. Optional for
    /// backward compatibility; a nil reads back as no location.
    public let location: String?
    /// User opt-out from spending reports (Task 102). User-editable, so it must sync — otherwise a
    /// flag-only edit silently never reaches the other device. Optional; nil reads back as `false`.
    public let excludedFromReports: Bool?
    /// Business-scope flag (Task 121), feeding VAT / expense / freelance views. User-editable, must
    /// sync. Optional; nil reads back as `false`.
    public let isBusiness: Bool?
    /// T4 — transfer-link counterpart id. User-created, must sync so the link survives cross-device.
    /// Optional; nil reads back as "not linked".
    public let linkedTransferId: String?
    /// SEC-03 — NF-008 free-form tags ("trip:Dubai", "reimbursable"). User-set data, so it must round-trip
    /// across a portable export→import (and sync, once the server mirrors it) instead of being silently
    /// dropped. Optional for back-compat; nil reads back as no tags.
    public let tags: [String]?
    /// SEC-03 — NF-009 deterministic category split. User-set; children sum exactly to the parent (integer
    /// minor units, no float drift). Must round-trip so a split isn't lost on export→import. Optional; nil
    /// reads back as an ordinary single-category row.
    public let splits: [TransactionSplit]?
    /// SEC-03 — NF-014 bank/transaction reference number (parsed or synthesized). User/parser-set; must
    /// round-trip. Optional; nil reads back as no parsed reference.
    public let reference: String?
    public let createdAt: String
    /// ISO8601 tombstone timestamp from the server. Optional so push payloads need no changes.
    /// A non-nil value means the server has soft-deleted this transaction; pull() removes it locally.
    public let deletedAt: String?
    /// B3: SERVER-assigned `updated_at` version token (see AccountWire.updatedAt).
    public let updatedAt: String?

    /// Build the wire for a live row (no tombstone). Kept as the primary initializer used for diffing.
    public init(_ transaction: Transaction) { self.init(transaction, deletedAt: nil) }

    /// SEC-24: build the wire for `transaction`, optionally carrying a tombstone timestamp so `push()`
    /// can deliver an explicit removal marker. `nil` reproduces the
    /// prior live-wire behavior exactly.
    public init(_ transaction: Transaction, deletedAt: String?) {
        self.id = transaction.id.uuidString
        self.accountId = transaction.accountId.uuidString
        self.amountMinor = transaction.amount.amountMinor
        self.originalAmountMinor = transaction.originalAmount?.amountMinor
        self.originalCurrencyCode = transaction.originalAmount?.currency.code
        self.originalCurrencyScale = transaction.originalAmount?.currency.minorUnitScale
        self.currencyCode = transaction.amount.currency.code
        self.currencyScale = transaction.amount.currency.minorUnitScale
        self.direction = transaction.direction.rawValue
        self.occurredAt = SyncDate.string(transaction.date)
        // S-04: clamp the merchant to the server's MAX_MERCHANT_LEN bound on egress (mirrors the SH-043
        // note clamp below) so one over-long parsed merchant can never 400 the whole push. The local
        // domain row keeps the full string; only the egress copy is bounded.
        self.merchantName = transaction.merchantName.map(TransactionWire.boundedMerchant)
        self.categoryId = transaction.categoryId?.uuidString
        self.confidenceLevel = transaction.confidence.level.rawValue
        self.confidenceScore = transaction.confidence.score
        self.status = transaction.status.rawValue
        // SH-043: a `note` is arbitrary user text that may carry PII (names, account numbers). Bound its
        // length on the device BEFORE it ever reaches the sync wire (and the CSV/iCloud backup that reuse
        // this shape), so the device never emits an unbounded note even though the server also caps it.
        // The local domain model keeps the full note; only the egress copy is clamped.
        self.note = TransactionWire.boundedNote(transaction.note)
        self.location = transaction.location
        // (merchantName is clamped above, next to the other identity fields — see S-04.)
        self.excludedFromReports = transaction.excludedFromReports
        self.isBusiness = transaction.isBusiness
        self.linkedTransferId = transaction.linkedTransferId?.uuidString
        // SEC-03: carry the previously-dropped user data (tags / split / reference). Emit nil for the empty
        // cases so an unedited row's wire stays byte-identical to the old shape (no spurious push diff).
        self.tags = transaction.tags.isEmpty ? nil : transaction.tags
        self.splits = transaction.splits
        self.reference = transaction.reference
        self.createdAt = SyncDate.string(transaction.createdAt)
        self.deletedAt = deletedAt
        self.updatedAt = nil // server-owned; only set when decoded from a pull
    }

    /// SH-043: maximum note length emitted on the wire / into backups. Generous enough for any genuine
    /// user note, tight enough to cap a pathological/abusive payload (and the PII surface) on egress.
    static let maxNoteLength = 2000

    /// S-04: maximum merchant name length emitted on the wire — the server's `MAX_MERCHANT_LEN`
    /// (`_shared/sync.ts`). Kept in lockstep with the edge so a valid local row can never 400 a push.
    static let maxMerchantLength = 200

    /// S-04: clamp a merchant name to `maxMerchantLength` characters for egress, on a character
    /// boundary so a trailing multi-scalar grapheme is never split.
    static func boundedMerchant(_ merchant: String) -> String {
        merchant.count <= maxMerchantLength ? merchant : String(merchant.prefix(maxMerchantLength))
    }

    /// SH-043: clamp a note to `maxNoteLength` characters for egress, preserving nil. Truncates on a
    /// character boundary (not a UTF-16 unit) so a trailing multi-scalar grapheme is never split.
    static func boundedNote(_ note: String?) -> String? {
        guard let note else { return nil }
        return note.count <= maxNoteLength ? note : String(note.prefix(maxNoteLength))
    }

    /// Reconstruct the domain transaction, or `nil` if a field is unrecognized/unparsable. `rawMessage`
    /// is always nil — raw source is never synced; the local copy (if any) is preserved by the store.
    public func toTransaction() -> Transaction? {
        guard let uuid = UUID(uuidString: id),
              let account = UUID(uuidString: accountId),
              let dir = TransactionDirection(rawValue: direction),
              let level = ConfidenceLevel(rawValue: confidenceLevel),
              let occurred = SyncDate.date(occurredAt),
              let created = SyncDate.date(createdAt),
              // SEC-82: reject out-of-range money and impossible minor-unit scales before any store write.
              WireNumericBounds.isValidAmount(amountMinor),
              currencyScale.map(WireNumericBounds.isValidScale) ?? true,
              let settlementStatus = resolvedSettlementStatus else { return nil }
        // INF#44: reconstruct the currency from the persisted scale when present, so the amount keeps the
        // exact scale it was written with rather than re-deriving (and possibly mis-scaling) from the code.
        let currency = currencyScale.map { Currency(code: currencyCode, minorUnitScale: $0) }
            ?? Currency(code: currencyCode)
        let original: Money?
        switch (originalAmountMinor, originalCurrencyCode, originalCurrencyScale) {
        case (nil, nil, nil): original = nil
        case let (minor?, code?, scale?):
            guard minor > 0, WireNumericBounds.isValidAmount(minor), WireNumericBounds.isValidScale(scale),
                  code.utf8.count == 3, code.utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
            switch code {
            case "OMR", "BHD", "KWD", "JOD", "TND", "LYD": guard scale == 3 else { return nil }
            case "JPY", "KRW", "VND", "ISK", "CLP", "UGX", "RWF", "XOF", "XAF", "XPF":
                guard scale == 0 else { return nil }
            default: break
            }
            original = Money(amountMinor: minor, currency: Currency(code: code, minorUnitScale: scale))
        default: return nil
        }
        return Transaction(
            id: uuid,
            accountId: account,
            amount: Money(amountMinor: amountMinor, currency: currency),
            originalAmount: original,
            direction: dir,
            date: occurred,
            merchantName: merchantName,
            categoryId: categoryId.flatMap { UUID(uuidString: $0) },
            confidence: Confidence(level: level, score: WireNumericBounds.clampedScore(confidenceScore)),   // SEC-82
            status: settlementStatus,
            note: note,
            location: location,
            rawMessage: nil,
            excludedFromReports: excludedFromReports ?? false,
            isBusiness: isBusiness ?? false,
            // SEC-03: reconstruct the user data that was previously lost. tags are normalized by the
            // Transaction initializer; nil (legacy) → empty. splits/reference round-trip verbatim (the
            // source already reconciled the split at edit time via `withSplit`), preserving exactly what
            // was persisted; nil reads back as an ordinary single-category row / no parsed reference.
            tags: tags ?? [],
            splits: splits,
            reference: reference,
            linkedTransferId: linkedTransferId.flatMap { UUID(uuidString: $0) },
            createdAt: created
        )
    }

    /// Missing/empty legacy status means posted. An explicit unsupported status must defer the row,
    /// preserving the pull cursor; it may represent an unsettled event from a newer peer.
    var resolvedSettlementStatus: TransactionStatus? {
        guard let status, !status.isEmpty else { return .posted }
        return TransactionStatus(rawValue: status)
    }

    // Rollout limitation: unpaid is a local iOS state; the current backend validator/constraint
    // rejects it, and older Android clients default unknown statuses to posted. Do not coerce it to
    // another status or enable backend acceptance until client compatibility is separately proved.
}

/// ISO8601 with fractional seconds, tolerant of server timestamps that omit them. Centralized so the
/// device produces and parses one canonical format.
enum SyncDate {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func string(_ date: Date) -> String { withFraction.string(from: date) }
    static func date(_ string: String) -> Date? { withFraction.date(from: string) ?? plain.date(from: string) }
}

// MARK: - Transport

public struct SyncPullResponse: Decodable, Sendable {
    public let accounts: [AccountWire]
    public let transactions: [TransactionWire]
    public let cursor: String
    /// S-06: the server truncated the page (`PAGE_SIZE` = 500 per kind); the client must loop with the
    /// returned cursor to drain the backlog. Optional/lenient so an older server response decodes as
    /// "no more" (the previous behavior).
    public let hasMore: Bool?

    public init(accounts: [AccountWire], transactions: [TransactionWire], cursor: String, hasMore: Bool? = nil) {
        self.accounts = accounts
        self.transactions = transactions
        self.cursor = cursor
        self.hasMore = hasMore
    }

    enum CodingKeys: String, CodingKey { case accounts, transactions, cursor, hasMore }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try c.decode([AccountWire].self, forKey: .accounts)
        transactions = try c.decode([TransactionWire].self, forKey: .transactions)
        cursor = try c.decode(String.self, forKey: .cursor)
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore)
    }
}

public struct SyncPushResponse: Decodable, Sendable {
    /// S-05: the server's FULL per-kind upsert outcome (`sync-push/index.ts` `UpsertOutcome`), not just
    /// the `upserted` count. `rejected` carries the ids the server refused (ownership/validation);
    /// `failed` is the count of rows that hit a write error. Both decode leniently (absent → empty/0)
    /// so an older server response still decodes. Rejections accept both legacy ID strings and
    /// current `{id, reason}` records; unidentified rejections keep the entire kind dirty.
    public struct Outcome: Decodable, Sendable {
        public let upserted: Int
        public let rejected: [String]
        public let failed: Int
        private let acceptedIds: [String]?
        private let failedIds: [String]?

        /// A null/malformed rejection ID cannot be safely matched to an outgoing row.
        var hasUnidentifiedRejections: Bool {
            rejected.contains { UUID(uuidString: $0) == nil }
        }

        /// Counts alone identify accepted rows only when they cover the complete sent kind.
        /// Old servers can replay an empty ACK after losing a partial/rejected response.
        /// Unknown, foreign or inconsistent verdicts must leave this entire kind dirty.
        func acknowledgedRejectionIDs(for sentIDs: [String]) -> Set<UUID>? {
            guard failed == 0, upserted >= 0 else { return nil }
            let sent = sentIDs.compactMap(UUID.init(uuidString:))
            let refused = rejected.compactMap(UUID.init(uuidString:))
            let sentSet = Set(sent)
            let refusedSet = Set(refused)
            guard sent.count == sentIDs.count, sentSet.count == sentIDs.count,
                  refused.count == rejected.count, refusedSet.isSubset(of: sentSet),
                  upserted == sentSet.count - refusedSet.count else { return nil }
            guard failedIds?.isEmpty != false else { return nil }
            if let acceptedIds {
                let accepted = Set(acceptedIds.compactMap(UUID.init(uuidString:)))
                guard accepted.count == acceptedIds.count, accepted == sentSet.subtracting(refusedSet)
                else { return nil }
            }
            return refusedSet
        }

        private struct RejectedRow: Decodable {
            let id: String
            private enum CodingKeys: String, CodingKey { case id }

            init(from decoder: Decoder) throws {
                if let legacyID = try? decoder.singleValueContainer().decode(String.self) {
                    id = legacyID
                } else {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    // Preserve the rejection count even when the server cannot identify the row.
                    id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
                }
            }
        }

        public init(upserted: Int, rejected: [String] = [], failed: Int = 0) {
            self.upserted = upserted
            self.rejected = rejected
            self.failed = failed
            self.acceptedIds = nil
            self.failedIds = nil
        }

        enum CodingKeys: String, CodingKey { case upserted, rejected, failed, acceptedIds, failedIds }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            upserted = try c.decodeIfPresent(Int.self, forKey: .upserted) ?? 0
            rejected = try c.decodeIfPresent([RejectedRow].self, forKey: .rejected)?.map(\.id) ?? []
            failed = try c.decodeIfPresent(Int.self, forKey: .failed) ?? 0
            acceptedIds = try c.decodeIfPresent([String].self, forKey: .acceptedIds)
            failedIds = try c.decodeIfPresent([String].self, forKey: .failedIds)
        }
    }
    public let accounts: Outcome
    public let transactions: Outcome
    public let serverTime: String
    /// S-05: server-declared partial success (mirrors its HTTP 207; 207 is already inside the client's
    /// 2xx acceptance window). Lenient: absent → not partial.
    public let partial: Bool?

    public init(accounts: Outcome, transactions: Outcome, serverTime: String, partial: Bool? = nil) {
        self.accounts = accounts
        self.transactions = transactions
        self.serverTime = serverTime
        self.partial = partial
    }

    enum CodingKeys: String, CodingKey { case accounts, transactions, serverTime, partial }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try c.decode(Outcome.self, forKey: .accounts)
        transactions = try c.decode(Outcome.self, forKey: .transactions)
        serverTime = try c.decode(String.self, forKey: .serverTime)
        partial = try c.decodeIfPresent(Bool.self, forKey: .partial)
    }
}

public enum SyncError: Error, Equatable, Sendable {
    /// No bearer token — sync requires a signed-in (premium) user; the app stays usable offline.
    case notAuthenticated
    /// The verified service rights do not include this operation.
    case notEntitled
    case recoverySuspended, identityChanged, busy
    case malformedResponse
    case server(status: Int)
}

/// The two server calls, abstracted so `SyncService` is testable without a network.
public protocol SyncClient: Sendable {
    func pull(deviceId: String, since: String?) async throws -> SyncPullResponse
    /// S-16: `idempotencyKey` is one UUID string minted per push batch (chunk) and REUSED across
    /// transport retries of that batch, so the server's `sync_push_dedup` table (SYNC-06) can drop a
    /// duplicate delivery instead of double-applying it.
    func push(deviceId: String, accounts: [AccountWire], transactions: [TransactionWire], idempotencyKey: String) async throws -> SyncPushResponse
}

/// Talks to the `sync-pull` / `sync-push` edge functions over `URLSession` (mirrors `CloudAIClient`).
///
/// SEC-31: the default session is `EdgeFunctionSession.make(...)` — a dedicated session with a tight
/// request timeout (PERF-27) and an optional TLS SPKI pinning delegate (SEC-31) — instead of
/// `URLSession.shared`, so the bearer JWT and financial payload can't be read by a trusted-root MITM
/// proxy. Pass the same `pinningDelegate` used by `GoTrueAuthBackend`/`CloudAIClient`.
///
/// PERF-27: a stalled connection on a flaky Oman mobile link fails fast (the tight timeout) instead of
/// hanging the calling task for the 60s default, and transient failures (5xx / transient `URLError`)
/// are retried with bounded exponential backoff so a brief blip is not a hard miss.
public struct HTTPSyncClient: SyncClient {
    /// SEC-98: hard cap on a sync response body before decode, so a hostile/compromised server can't OOM
    /// the client. 32 MB is well above any legitimate incremental sync page.
    static let maxResponseBytes = 32 * 1024 * 1024

    /// SEC-001: refresh proactively when the access token has less than this long left to live, so a
    /// request isn't spent on a bearer the server is about to reject. Small relative to the ~1h token
    /// lifetime — a whole sync round-trip comfortably fits inside the window after a pre-flight refresh.
    static let refreshLeadTime: TimeInterval = 60

    private let config: SupabaseConfig
    private let accessToken: @Sendable () -> String?
    private let session: URLSession
    private let maxAttempts: Int
    /// SH-059: optional request signer. When non-nil, every mutating sync request is stamped with a
    /// timestamp + body-HMAC for replay/tamper protection; when nil, the request is sent bearer-only
    /// exactly as before (no behavior change until the edge is wired to verify).
    private let requestSigner: SyncRequestSigner?
    /// SEC-102: optional, opt-in, counts-only recorder for suspected pin/TLS-trust failures — the same
    /// `PinFailureTelemetry` the cloud-AI client uses. Wired in so a `session.data(for:)` failure on the
    /// sync path (active-MITM / botched-pin-rotation handshake vs. a plain offline link) is classified and
    /// recorded, not just silently retried/propagated. Purely additive: it is itself opt-in (a no-op until
    /// consented) and never changes the offline-first fallback, so `nil` (default) records nothing.
    private let pinFailureTelemetry: PinFailureTelemetry?
    /// SEC-001/SEC-002: optional session refresher. When injected, `send()` (a) proactively refreshes a
    /// near-expiry access token BEFORE building the request and (b) does a single refresh-and-retry on a
    /// 401. `nil` (default) preserves the prior behavior exactly — no refresh, and a 401 fails straight to
    /// the offline path. Purely additive, like `requestSigner` / `pinFailureTelemetry`.
    private let sessionRefresher: AuthSessionRefreshing?

    public init(
        config: SupabaseConfig,
        accessToken: @escaping @Sendable () -> String?,
        session: URLSession,
        maxAttempts: Int = 3,
        requestSigner: SyncRequestSigner? = nil,
        pinFailureTelemetry: PinFailureTelemetry? = nil,
        sessionRefresher: AuthSessionRefreshing? = nil
    ) {
        self.config = config
        self.accessToken = accessToken
        self.session = session
        self.maxAttempts = max(1, maxAttempts)
        self.requestSigner = requestSigner
        self.pinFailureTelemetry = pinFailureTelemetry
        self.sessionRefresher = sessionRefresher
    }

    /// Convenience: build the dedicated pinned/tight session for the sync client (SEC-31 + PERF-27).
    public init(
        config: SupabaseConfig,
        accessToken: @escaping @Sendable () -> String?,
        pinningDelegate: PinnedSessionDelegate? = nil,
        maxAttempts: Int = 3,
        requestSigner: SyncRequestSigner? = nil,
        pinFailureTelemetry: PinFailureTelemetry? = nil,
        sessionRefresher: AuthSessionRefreshing? = nil
    ) {
        self.init(
            config: config,
            accessToken: accessToken,
            session: EdgeFunctionSession.make(pinningDelegate: pinningDelegate),
            maxAttempts: maxAttempts,
            requestSigner: requestSigner,
            pinFailureTelemetry: pinFailureTelemetry,
            sessionRefresher: sessionRefresher
        )
    }

    public func pull(deviceId: String, since: String?) async throws -> SyncPullResponse {
        try await send("sync-pull", PullRequestBody(deviceId: deviceId, since: since))
    }

    public func push(deviceId: String, accounts: [AccountWire], transactions: [TransactionWire], idempotencyKey: String) async throws -> SyncPushResponse {
        // S-16: carry the per-batch idempotency key in the body (the server also accepts an
        // `Idempotency-Key` header; the body field is the primary contract). `send()` retries reuse the
        // same encoded body, so the key is stable across transport retries by construction.
        try await send("sync-push", PushRequestBody(deviceId: deviceId, accounts: accounts, transactions: transactions, idempotencyKey: idempotencyKey))
    }

    private func send<Body: Encodable, Decoded: Decodable>(_ function: String, _ body: Body) async throws -> Decoded {
        // SEC-002: at most ONE token refresh per send() — set once a refresh (pre-flight or reactive) has
        // run, so a persistently-401ing server can never drive an unbounded refresh/retry loop.
        var didRefresh = false
        // S-15: at most ONE HMAC re-sign per send(). A 401 on a signed request may be clock skew beyond
        // the edge's 300s window rather than a bad bearer; when the 401 response carries a `Date` header
        // we derive `serverDate − deviceNow` and retry once with a skew-adjusted signer.
        var didResignForSkew = false
        var signerSkewOffset: TimeInterval = 0

        // SEC-001: proactive pre-flight refresh. When the access token is within the near-expiry window,
        // exchange the refresh token for a fresh session BEFORE reading the bearer, so the request is built
        // with the freshest token instead of spending a round-trip the server would 401. Offline-first: a
        // failed/absent refresh (nil expiry, flaky link, no refresh token) is swallowed — we proceed with
        // the current bearer and let the reactive 401 path handle a real rejection, never forcing a sign-out.
        if let sessionRefresher,
           let expiry = await sessionRefresher.accessTokenExpiry(),
           expiry.timeIntervalSinceNow < Self.refreshLeadTime {
            didRefresh = await sessionRefresher.refreshSession()
        }

        guard let token = accessToken() else { throw SyncError.notAuthenticated }
        var request = URLRequest(url: Self.endpoint(config, function))
        request.httpMethod = "POST"
        // SH-058: never serve a financial sync response from a cache, and never attach/retain cookies on
        // the sync path. Defense-in-depth even on the ephemeral edge session, and the only protection if
        // a future caller ever routes this request through a shared session.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        // PERF-27: bounded exponential-backoff retry on transient failures only. A 4xx (e.g. 400
        // malformed) is never retried — only 5xx and transient URLErrors (timeout, network loss) get
        // another attempt, so we fail fast to the offline path on a hard error. SEC-002 is the one
        // exception: a 401 gets a single refresh-and-retry (see below) before it becomes terminal.
        var attempt = 0
        while true {
            try await SyncAttempt.current?.check(upload: function == "sync-push")
            attempt += 1
            // SH-059 + SEC-17: bind the request to a short time window + its exact body (timestamp +
            // body-HMAC) so a captured bearer request can't be replayed for the token's lifetime. Re-sign
            // on EVERY attempt: `sign` replaces (not appends) the timestamp/signature headers, so a fresh
            // timestamp is stamped before each try. The body is unchanged, so the body-HMAC stays valid;
            // this keeps a slow retry inside the edge's skew window instead of aging out on the first
            // attempt's stale timestamp. No-op when no signer is configured (bearer-only, as before).
            // S-15: after a skew-diagnosed 401, sign with the server-derived clock offset applied.
            (signerSkewOffset == 0 ? requestSigner : requestSigner?.offset(by: signerSkewOffset))?.sign(&request)
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw SyncError.malformedResponse }
                guard (200..<300).contains(http.statusCode) else {
                    if (500..<600).contains(http.statusCode), attempt < maxAttempts {
                        try await Self.backoff(attempt: attempt)
                        continue
                    }
                    // SEC-002: a 401 means the bearer JWT expired or was revoked mid-session. Attempt ONE
                    // refresh-and-retry: exchange the refresh token for a fresh session, restamp the
                    // Authorization header with the new bearer, and re-send once. Gated by `didRefresh` so
                    // at most one refresh runs per send() (across the pre-flight + reactive paths) — never a
                    // loop on a server that keeps returning 401. Offline-first: refreshSession() returns
                    // false on a flaky link / missing refresh token, so we fall through to the terminal
                    // error (degrade to offline) instead of downgrading the session.
                    if http.statusCode == 401, !didRefresh, let sessionRefresher {
                        didRefresh = true
                        if await sessionRefresher.refreshSession(), let fresh = accessToken() {
                            request.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
                            continue
                        }
                    }
                    // S-15: a 401 on a SIGNED request may be HMAC clock skew (the edge rejects outside a
                    // 300s window with an opaque 401), not a bad bearer. Derive the device↔server clock
                    // offset from the response's standard `Date` header and retry ONCE with the signer's
                    // timestamp shifted by it. Gated by `didResignForSkew` so a genuinely-unauthorized
                    // request can never loop, and skipped entirely when no signer is configured.
                    if http.statusCode == 401, requestSigner != nil, !didResignForSkew,
                       let serverDate = Self.httpDate(http.value(forHTTPHeaderField: "Date")) {
                        didResignForSkew = true
                        signerSkewOffset = serverDate.timeIntervalSince(Date())
                        continue
                    }
                    throw SyncError.server(status: http.statusCode)
                }
                // SH-056: reject a 2xx whose body is clearly not JSON (a captive-portal / proxy HTML
                // interstitial — common on Oman hotel/mobile networks) before decoding it as ledger data.
                // A missing Content-Type is tolerated (the decode below still guards shape); only a
                // present, non-JSON type fails closed to the offline path.
                guard Self.isJSONResponse(http) else { throw SyncError.malformedResponse }
                // SEC-98: cap the response body before decode so a hostile/compromised server can't OOM
                // the client with a giant payload. 32 MB is far above any legitimate incremental sync page.
                guard data.count <= Self.maxResponseBytes else { throw SyncError.malformedResponse }
                guard let decoded = try? JSONDecoder().decode(Decoded.self, from: data) else { throw SyncError.malformedResponse }
                return decoded
            } catch let error as URLError where Self.isTransient(error) && attempt < maxAttempts {
                try await Self.backoff(attempt: attempt)
                continue
            } catch {
                // SEC-102: classify the thrown transport error (offline vs pin/TLS-trust failure) and record
                // it to the same opt-in, counts-only telemetry the cloud-AI client uses, so an active-MITM /
                // botched-pin-rotation handshake on the sync path is surfaced once instead of being lost in a
                // plain "sync failed" log. Purely additive and offline-first-safe: `noteError` is a no-op for
                // non-TLS errors and while telemetry is unconsented, and the error still propagates to the
                // offline fallback exactly as before.
                pinFailureTelemetry?.noteError(error)
                // INF#91: surface the terminal sync failure to the unified log before it propagates to the
                // offline fallback, so a production sync break is diagnosable from a device sysdiagnose.
                // No PII: only the function name and the error description (never request/response bodies).
                AppLog.sync.error("sync \(function, privacy: .public) failed (attempt \(attempt)): \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }

    /// S-15: parse an RFC 7231 `Date` response header ("Sun, 06 Nov 1994 08:49:37 GMT"). Returns nil for
    /// an absent/malformed value so the skew retry simply doesn't fire.
    static func httpDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return httpDateFormatter.date(from: value)
    }

    private static let httpDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    /// SH-056: whether a 2xx response declares a JSON body. A present `Content-Type` must be `*/json`
    /// (or `*+json`); an absent header is tolerated so a lean edge response isn't wrongly rejected.
    static func isJSONResponse(_ http: HTTPURLResponse) -> Bool {
        guard let contentType = (http.value(forHTTPHeaderField: "Content-Type"))?.lowercased() else { return true }
        return contentType.contains("application/json") || contentType.contains("+json")
    }

    /// Transient network conditions worth retrying (vs. a hard, non-retryable failure).
    private static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost:
            return true
        default:
            return false
        }
    }

    /// Exponential backoff: ~0.4s, 0.8s, 1.6s … capped, so retries don't hammer a struggling server.
    private static func backoff(attempt: Int) async throws {
        let seconds = min(0.4 * pow(2, Double(attempt - 1)), 4)
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    static func endpoint(_ config: SupabaseConfig, _ function: String) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/functions/v1/" + function) ?? config.url
    }

    struct PullRequestBody: Encodable {
        let deviceId: String
        let since: String
        let expectedUserId: String?
        let downloadOnly: Bool?
        init(deviceId: String, since: String?) {
            self.deviceId = deviceId
            self.since = since ?? "1970-01-01T00:00:00Z"
            self.expectedUserId = SyncAttempt.current?.rights?.userId.uuidString.lowercased()
            self.downloadOnly = SyncAttempt.current?.rights.map { !$0.canUpload(at: Date()) }
        }
    }
    struct PushRequestBody: Encodable {
        let expectedUserId = SyncAttempt.current?.rights?.userId.uuidString.lowercased()
        let deviceId: String
        let accounts: [AccountWire]
        let transactions: [TransactionWire]
        /// S-16: per-batch dedup key for the server's SYNC-06 `sync_push_dedup` table.
        let idempotencyKey: String
    }
}

// MARK: - Baseline persistence

/// The last server-agreed state, persisted so `push()` can compute a delta and survive relaunches.
/// If lost, the device simply does a full pull (cursor resets) and re-pushes its set — safe, just
/// more data once. Stored without `rawMessage` (transactions come from `toTransaction()`).
public struct SyncState: Codable, Equatable, Sendable {
    var owner: UUID?
    var generation: UUID?
    var pendingAccountDeletes: Set<UUID> = []
    var acknowledgedRemovals: [UUID: Date] = [:]
    public var cursor: String?
    public var accounts: [Account]
    public var transactions: [Transaction]
    /// B3: the SERVER-assigned `updated_at` (version token) last agreed with the server, per row id.
    /// `pull()` compares an incoming wire's `updatedAt` against this to resolve a concurrent-edit
    /// conflict (server strictly newer than baseline ⇒ adopt server, else keep local + re-push). Absent
    /// for a baseline written before this existed → an empty map, which safely keeps a local edit until
    /// a version is recorded on the next pull.
    public var accountVersions: [UUID: String]
    public var transactionVersions: [UUID: String]
    /// S-15: the last `serverTime` a push response reported (ISO8601). Used to clamp an originated
    /// tombstone's `deletedAt` to `min(deviceNow, lastServerTime)` so a forward-set device clock can't
    /// emit a future-dated delete the server's sanity check would reject. Optional/back-compat.
    public var lastServerTime: String?

    public init(
        cursor: String? = nil, accounts: [Account] = [], transactions: [Transaction] = [],
        accountVersions: [UUID: String] = [:], transactionVersions: [UUID: String] = [:],
        lastServerTime: String? = nil
    ) {
        self.cursor = cursor
        self.accounts = accounts
        self.transactions = transactions
        self.accountVersions = accountVersions
        self.transactionVersions = transactionVersions
        self.lastServerTime = lastServerTime
    }

    // Back-compat decode: a baseline file written before the version maps existed decodes them as empty
    // (rather than failing the whole decode → a forced full resync). encode(to:) stays synthesized.
    enum CodingKeys: String, CodingKey { case cursor, accounts, transactions, accountVersions, transactionVersions, lastServerTime, owner, generation, pendingAccountDeletes, acknowledgedRemovals }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        owner = try c.decodeIfPresent(UUID.self, forKey: .owner)
        generation = try c.decodeIfPresent(UUID.self, forKey: .generation)
        pendingAccountDeletes = try c.decodeIfPresent(Set<UUID>.self, forKey: .pendingAccountDeletes) ?? []
        acknowledgedRemovals = try c.decodeIfPresent([UUID: Date].self, forKey: .acknowledgedRemovals) ?? [:]
        cursor = try c.decodeIfPresent(String.self, forKey: .cursor)
        accounts = try c.decodeIfPresent([Account].self, forKey: .accounts) ?? []
        transactions = try c.decodeIfPresent([Transaction].self, forKey: .transactions) ?? []
        accountVersions = try c.decodeIfPresent([UUID: String].self, forKey: .accountVersions) ?? [:]
        transactionVersions = try c.decodeIfPresent([UUID: String].self, forKey: .transactionVersions) ?? [:]
        lastServerTime = try c.decodeIfPresent(String.self, forKey: .lastServerTime)
    }

    public static let empty = SyncState()
}

public protocol SyncStateStore: Sendable {
    func load() async throws -> SyncState
    func save(_ state: SyncState) async throws
}

/// In-memory baseline store for tests/previews (and a safe default — a lost baseline only costs one
/// full resync).
public actor InMemorySyncStateStore: SyncStateStore {
    private var state: SyncState
    public init(_ initial: SyncState = .empty) { state = initial }
    public func load() -> SyncState { state }
    public func save(_ state: SyncState) { self.state = state }
}

/// JSON-file baseline store for real device persistence.
public struct FileSyncStateStore: SyncStateStore {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() async throws -> SyncState {
        do { return try JSONDecoder().decode(SyncState.self, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return .empty }
    }

    public func save(_ state: SyncState) async throws {
        _ = try await saveMeasured(state)
    }

    func saveMeasured(_ state: SyncState) async throws -> Int {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // SH-006: this baseline is a full mirror of every account + transaction (the whole ledger). Write
        // it with file protection so it matches the SwiftData store's at-rest posture instead of the
        // default (`CompleteUntilFirstUserAuthentication`) — otherwise the entire ledger is readable on a
        // powered-on lost device. `.completeFileProtection` is safe here: sync only runs in the foreground
        // (premium path), so the file never needs to be read while the device is locked.
        let data = try JSONEncoder().encode(state)
        if let attempt = SyncAttempt.current { try await attempt.check() }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        // SH-006: exclude the mirror from device/iCloud backups so the full ledger doesn't ride into a
        // backup outside the file-protected store. Best-effort: a failure here must not fail the sync.
        excludeFromBackup(url)
        return data.count
    }

    /// SH-006: mark a written file as excluded from iCloud/iTunes backups (mirrors the DriftCapture /
    /// MerchantLogoCache posture). Best-effort and non-throwing — backup exclusion is defense-in-depth,
    /// never a reason to fail a save.
    private func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }
}

// MARK: - Audit (local trail mirroring the server's audit_logs for offline / privacy-dashboard use)

/// One recorded sync/backup event. Append-only and `Codable` so a device store can persist a trail.
public struct AuditEvent: Codable, Equatable, Sendable {
    public let event: String          // dotted name, e.g. "sync.pull", "sync.push"
    public let at: Date
    public let metadata: [String: Int] // small numeric context (row counts)

    public init(event: String, at: Date = Date(), metadata: [String: Int] = [:]) {
        self.event = event
        self.at = at
        self.metadata = metadata
    }
}

/// Sink for audit events. The default (`NoopAuditLog`) keeps local-only/offline use untouched; a real
/// implementation persists the trail for the privacy dashboard (Stage 10). Mirrors the server's
/// `audit_logs`, which records the same sync events authoritatively for signed-in users.
public protocol AuditLog: Sendable {
    func record(_ event: AuditEvent) async
}

public struct NoopAuditLog: AuditLog {
    public init() {}
    public func record(_ event: AuditEvent) async {}
}

/// In-memory audit trail for tests/previews.
public actor InMemoryAuditLog: AuditLog {
    public private(set) var events: [AuditEvent] = []
    public init() {}
    public func record(_ event: AuditEvent) { events.append(event) }
    public func all() -> [AuditEvent] { events }
}

// MARK: - Sync outcome (S-05/S-06/S-07 surfacing)

/// What one `pull()` accomplished. Callers (Settings sync row, diagnostics) can surface a held cursor
/// or deferred rows instead of silently losing them.
public struct SyncPullOutcome: Equatable, Sendable {
    /// Pages drained this cycle (S-06 pagination loop).
    public var pages: Int = 0
    public var accountsApplied: Int = 0
    public var transactionsApplied: Int = 0
    /// S-07: rows the device could not apply yet (orphaned transaction, unrecognized enum from a newer
    /// peer, undecodable row). The cursor is HELD at the page containing them, so they are re-requested
    /// next cycle rather than skipped past forever.
    public var deferredRows: Int = 0
    /// S-07: true when the persisted cursor was intentionally not advanced past a deferred row.
    public var cursorHeld: Bool = false
    public var moreWork = false
    /// Local account and movement records materialized for conflict checks and the guarded re-read.
    public var rowsReadPerPage: [Int] = []
    public var baselineRowsPerPage: [Int] = []
    /// File-backed runs only. In-memory tests perform no encoding.
    public var baselineBytesPerPage: [Int] = []

    public init() {}
}

/// What one `push()` accomplished, including the server's per-row verdicts (S-05).
public struct SyncPushOutcome: Equatable, Sendable {
    /// Wires sent (changed + originated deletes), per kind.
    public var accountsPushed: Int = 0
    public var transactionsPushed: Int = 0
    /// S-03: how many ≤500-row-per-kind chunks the batch was split into.
    public var chunks: Int = 0
    /// S-05: rows the server explicitly refused (ownership/validation). They stay dirty (not folded into
    /// the baseline) and are retried on the next sync.
    public var rejectedRows: Int = 0
    /// Rows whose write failed or whose acknowledgement cannot establish success. The affected
    /// kind stays dirty and the incomplete outcome remains visible rather than reporting sync success.
    public var failedRows: Int = 0

    public init() {}
}

/// One full `sync()` round-trip: the pull outcome followed by the push outcome.
public struct SyncOutcome: Equatable, Sendable {
    public var pull: SyncPullOutcome
    public var push: SyncPushOutcome
    public var downloadOnly = false
    public var isComplete: Bool {
        !pull.cursorHeld && !pull.moreWork && pull.deferredRows == 0 &&
            push.failedRows == 0 && push.rejectedRows == 0
    }
    public init(pull: SyncPullOutcome = SyncPullOutcome(), push: SyncPushOutcome = SyncPushOutcome()) {
        self.pull = pull
        self.push = push
    }
}

// MARK: - Service

/// Orchestrates premium multi-device sync.
///
/// PERF-30: an `actor` (not a stateless class) so it can hold a single in-flight `sync()` `Task`.
/// Overlapping callers (foreground, post-ingest, manual refresh) coalesce onto that one task instead
/// of each running a full pull+push — collapsing duplicate round-trips and removing the last-write-wins
/// baseline race where two pushes interleave on `store.save()`. The task is retained so it can be
/// cancelled on sign-out/background via `cancelInFlightSync()`.
public actor SyncService {

    private let transactions: any TransactionRepository
    private let accounts: any AccountRepository
    private let client: any SyncClient
    private let store: any SyncStateStore
    private let deviceId: String
    private let auditLog: any AuditLog
    /// SEC-105 — the on-device "what leaves my phone" ledger. When injected, every completed pull and push
    /// is recorded at its choke point (after the server round-trip succeeds) with a coarse, PII-free row
    /// count, so the user has an honest audit trail of sync egress. Stores only the kind + a short
    /// descriptor (never any transmitted row), matching the ledger's PII-free-by-construction contract.
    /// `nil` (default) records nothing, keeping the offline-first / local-only path untouched.
    private let egressLedger: DataEgressLedger?
    /// Isolated in-memory harness only. File-backed instances require authenticated rights.
    private let testAccess: (@Sendable () -> Bool)?
    private let recovery: SyncRecovery
    private var activeID: UUID?
    private var activeRights: LegacyServiceRights?
    private let recoverableDeletions: RecoverableDeletionStore?

    /// PERF-30: the single in-flight `sync()` task, or `nil` when idle. Concurrent `sync()` callers
    /// await this same task rather than starting their own.
    private var inFlightSync: Task<SyncOutcome, Error>?

    /// `egressLedger` and `recoverableDeletions` are Optional but have **no default on purpose**. They were
    /// defaulted to `nil` once, and the production call site simply never passed them — which silently
    /// turned the SEC-100 recovery window into dead code and left sync egress off the "what leaves my
    /// phone" ledger, for as long as it took an audit to notice. Both omissions were invisible: the code
    /// compiled, the tests (which pass them explicitly) passed, and the only symptom was unrecoverable
    /// data loss in the field. Requiring them at every call site makes that omission a compile error
    /// instead. Pass `nil` deliberately if a caller genuinely wants neither.
    public init(
        transactions: any TransactionRepository,
        accounts: any AccountRepository,
        client: any SyncClient,
        store: any SyncStateStore,
        deviceId: String,
        auditLog: any AuditLog = NoopAuditLog(),
        egressLedger: DataEgressLedger?,
        isCloudSyncEntitled: (@Sendable () -> Bool)? = nil,
        recovery: SyncRecovery? = nil,
        recoverableDeletions: RecoverableDeletionStore?
    ) {
        self.transactions = transactions
        self.accounts = accounts
        self.client = client
        self.store = store
        self.deviceId = deviceId
        self.auditLog = auditLog
        self.egressLedger = egressLedger
        self.testAccess = store is InMemorySyncStateStore ? isCloudSyncEntitled : nil
        self.recovery = recovery ?? (store is InMemorySyncStateStore ? SyncRecovery(url: nil) : .shared)
        self.recoverableDeletions = recoverableDeletions
    }

    /// Production entry point. The caller checks the current authenticated session AND rights
    /// generation. The request also binds that UUID at the edge, including after token refresh.
    func sync(rights: LegacyServiceRights,
              isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> SyncOutcome {
        guard rights.remoteDownload else { throw SyncError.notEntitled }
        guard await isCurrent() else { throw SyncError.identityChanged }
        return try await start(rights: rights, isCurrent: isCurrent)
    }

    @discardableResult
    public func sync() async throws -> SyncOutcome {
        guard testAccess?() == true else { throw SyncError.notEntitled }
        return try await start(rights: nil, isCurrent: { true })
    }

    private func start(rights: LegacyServiceRights?,
                       isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> SyncOutcome {
        if let existing = inFlightSync {
            guard activeRights == rights else { throw SyncError.identityChanged }
            let outcome = try await existing.value
            guard await isCurrent() else { throw SyncError.identityChanged }
            return outcome
        }
        guard activeID == nil else { throw SyncError.busy }
        let stamp = try recovery.begin(owner: rights?.userId)
        let attempt = SyncAttempt(recovery: recovery, generation: stamp.generation, resetAt: stamp.resetAt,
                                  rights: rights, isCurrent: isCurrent)
        let id = UUID()
        activeID = id
        activeRights = rights
        let task = Task<SyncOutcome, Error> {
            try await SyncAttempt.$current.withValue(attempt) { try await self.runSync(attempt) }
        }
        inFlightSync = task
        defer {
            if activeID == id { activeID = nil; activeRights = nil; inFlightSync = nil }
        }
        return try await task.value
    }

    private func runSync(_ attempt: SyncAttempt) async throws -> SyncOutcome {
        try await attempt.check()
        let pullOutcome = try await drain()
        try await attempt.check()
        var result = SyncOutcome(pull: pullOutcome)
        if let rights = attempt.rights { result.downloadOnly = !rights.canUpload(at: Date()) }
        guard !pullOutcome.cursorHeld, !pullOutcome.moreWork, !result.downloadOnly else { return result }
        result.push = try await sendDelta()
        try await attempt.check(upload: true)
        return result
    }

    public func cancelInFlightSync() async {
        let id = activeID
        let task = inFlightSync
        task?.cancel()
        _ = await task?.result
        if task != nil && id == activeID { activeID = nil; activeRights = nil; inFlightSync = nil }
    }

    // Single-phase entry points are reserved for isolated test stores. A production caller
    // cannot bypass a held cursor, the download-only gate or the session binding.
    private func isolated<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        guard testAccess?() == true else { throw SyncError.notEntitled }
        guard activeID == nil else { throw SyncError.busy }
        let stamp = try recovery.begin(owner: nil)
        activeID = UUID()
        defer { activeID = nil }
        let scope = SyncAttempt(recovery: recovery, generation: stamp.generation, resetAt: stamp.resetAt,
                                rights: nil, isCurrent: { true })
        return try await SyncAttempt.$current.withValue(scope) { try await work() }
    }

    @discardableResult public func pull() async throws -> SyncPullOutcome {
        try await isolated { try await drain() }
    }

    @discardableResult public func push() async throws -> SyncPushOutcome {
        try await isolated { try await sendDelta() }
    }

    private func baseline() async throws -> SyncState {
        guard let scope = SyncAttempt.current else { throw SyncError.notEntitled }
        var state = try await store.load()
        try await scope.check()
        if let owner = state.owner, owner != scope.rights?.userId { throw SyncError.identityChanged }
        if state.generation != scope.generation || state.owner != scope.rights?.userId {
            // Mirrors from the old, unbound protocol cannot establish either identity or delivery.
            state = .empty
            state.owner = scope.rights?.userId
            state.generation = scope.generation
        }
        return state
    }

    // MARK: Pull

    /// S-06: hard bound on pages drained per pull cycle, so a hostile/buggy `hasMore` can never spin
    /// the client forever. A larger backlog persists progress for a bounded continuation.
    static let maxPullPages = 20

    /// Apply server changes since the cursor, draining the server's `hasMore` pagination (bounded by
    /// `maxPullPages`) before returning. Only a terminal page permits `push()` to run against
    /// a complete server view (S-06). An edited row is kept per the B3 version compare; a tombstone
    /// always wins (S-08); a row that can't be applied yet holds the cursor for a retry (S-07).
    private func drain() async throws -> SyncPullOutcome {
        var outcome = SyncPullOutcome()
        var state = try await baseline()
        var seen: Set<String> = [state.cursor ?? "1970-01-01T00:00:00Z"]
        for _ in 0..<Self.maxPullPages {
            let page = try await pullPage(state: &state, seen: &seen)
            outcome.moreWork = page.hasMore
            outcome.rowsReadPerPage.append(page.rowsRead)
            outcome.baselineRowsPerPage.append(state.accounts.count + state.transactions.count)
            if let bytes = page.encodedBytes { outcome.baselineBytesPerPage.append(bytes) }
            outcome.pages += 1
            outcome.accountsApplied += page.accountsApplied
            outcome.transactionsApplied += page.transactionsApplied
            outcome.deferredRows += page.deferredRows
            outcome.cursorHeld = page.cursorHeld
            // S-07: a deferred row held the cursor — stop (the same page would just be re-served) and
            // let the NEXT sync cycle re-request it (e.g. after the missing account arrives or an app
            // update teaches the device the unknown enum).
            if page.cursorHeld { break }
            guard page.hasMore else { break }
        }
        await auditLog.record(AuditEvent(
            event: "sync.pull",
            metadata: ["accounts": outcome.accountsApplied, "transactions": outcome.transactionsApplied]
        ))
        // SEC-105: record the completed pull to the on-device egress ledger with a coarse, PII-free row
        // count so the "what leaves my phone" screen shows an honest sync audit trail. Recorded only after
        // the round-trip succeeds; the descriptor carries counts only, never any transmitted row.
        egressLedger?.record(
            .cloudSync,
            detail: "pull: \(outcome.accountsApplied) account(s), \(outcome.transactionsApplied) transaction(s)",
            destination: "Ghawazi sync"
        )
        return outcome
    }

    /// One applied pull page (private accumulator for the S-06 loop).
    private struct PullPageResult {
        var accountsApplied = 0
        var transactionsApplied = 0
        var deferredRows = 0
        var cursorHeld = false
        var hasMore = false
        var rowsRead = 0
        var encodedBytes: Int?
    }

    /// Fetch and apply ONE page of server changes since the persisted cursor, folding applied rows into
    /// the baseline so they aren't seen as local changes later.
    private func pullPage(state: inout SyncState, seen: inout Set<String>) async throws -> PullPageResult {
        guard let scope = SyncAttempt.current else { throw SyncError.notEntitled }
        try await scope.check()
        let response = try await client.pull(deviceId: deviceId, since: state.cursor)
        try await scope.check()
        var result = PullPageResult()
        let hasRows = !response.accounts.isEmpty || !response.transactions.isEmpty
        guard !response.cursor.isEmpty, (!hasRows && response.hasMore != true) || seen.insert(response.cursor).inserted else {
            result.cursorHeld = true
            return result
        }
        guard response.accounts.count <= 500, response.transactions.count <= 500 else { throw SyncError.malformedResponse }
        let accountKeys = response.accounts.compactMap { UUID(uuidString: $0.id) }
        let txIDs = Set(response.transactions.compactMap { UUID(uuidString: $0.id) })
        guard Set(accountKeys).count == response.accounts.count, txIDs.count == response.transactions.count else {
            result.deferredRows = 1
            result.cursorHeld = true
            return result
        }
        let accountIDs = Set(accountKeys).union(response.transactions.compactMap { UUID(uuidString: $0.accountId) })
            .union(state.pendingAccountDeletes)
        var localAccounts: [UUID: Account] = [:]
        var localTransactions: [UUID: Transaction] = [:]
        if let store = accounts as? AccountStore {
            localAccounts = index(try await store.syncAccounts(ids: accountIDs))
        } else {
            for id in accountIDs { localAccounts[id] = try await accounts.fetch(id: id) }
        }
        if let store = transactions as? TransactionStore {
            localTransactions = index(try await store.fetch(ids: Array(txIDs)))
        } else {
            for id in txIDs { localTransactions[id] = try await transactions.fetch(id: id) }
        }
        let removals = try await removalIntents()
        let revisions = try await (transactions as? TransactionStore)?.deletionRevisions(in: scope.generation, ids: txIDs) ?? [:]
        result.rowsRead = localAccounts.count + localTransactions.count
        var baseAccounts = index(state.accounts)
        var baseTransactions = index(state.transactions)
        var changes = SyncPageChanges()
        var acknowledged: [UUID: UUID] = [:]
        for wire in response.accounts {
            guard let id = UUID(uuidString: wire.id) else { throw SyncError.malformedResponse }
            if wire.deletedAt != nil {
                // A parent can arrive before a later page containing moves. Persist the obligation
                // and retry after the last page. A parent tombstone never authorizes a cascade.
                state.pendingAccountDeletes.insert(id)
                continue
            }
            guard let incoming = wire.toAccount() else { result.deferredRows += 1; continue }
            if removals[id] != nil {
                baseAccounts[id] = incoming
                continue
            }
            let local = localAccounts[id]
            let base = baseAccounts[id]
            let pending = local != nil && (local.map { AccountWire($0) } != base.map { AccountWire($0) }
                || local?.name != base?.name || local?.bankName != base?.bankName)
            if pending && local != incoming && !serverIsNewer(wire.updatedAt, than: state.accountVersions[id]) {
                continue
            }
            if local != incoming { changes.accounts[id] = incoming }
            baseAccounts[id] = incoming
            state.accountVersions[id] = wire.updatedAt
        }

        for wire in response.transactions {
            guard let id = UUID(uuidString: wire.id) else { throw SyncError.malformedResponse }
            let local = localTransactions[id]
            if wire.deletedAt != nil {
                if local != nil { changes.deletedTransactions.insert(id) }
                baseTransactions[id] = nil
                state.transactionVersions[id] = nil
                acknowledged[id] = revisions[id]
                continue
            }
            guard let incoming = wire.toTransaction() else { result.deferredRows += 1; continue }
            if local == nil, revisions[id] != nil {
                // Lost push response or lost mirror. Rebuild the wire without reviving the row.
                baseTransactions[id] = incoming
                continue
            }
            if removals[incoming.accountId] != nil, let local, local.accountId != incoming.accountId {
                // Keep the reviewed re-home dirty until its own move is acknowledged.
                baseTransactions[id] = incoming
                continue
            }
            guard !state.pendingAccountDeletes.contains(incoming.accountId),
                  changes.accounts[incoming.accountId] != nil || localAccounts[incoming.accountId] != nil else {
                result.deferredRows += 1
                continue
            }
            let base = baseTransactions[id]
            let pending = local != nil && (local.map { TransactionWire($0) } != base.map { TransactionWire($0) }
                || local?.note != base?.note || local?.merchantName != base?.merchantName)
            let same = local.map { TransactionWire($0) } == TransactionWire(incoming)
                && local?.note == incoming.note && local?.merchantName == incoming.merchantName
            if pending && !same && !serverIsNewer(wire.updatedAt, than: state.transactionVersions[id]) { continue }
            if !same { changes.transactions[id] = incoming }
            baseTransactions[id] = incoming
            state.transactionVersions[id] = wire.updatedAt
        }

        try await scope.check()
        try recovery.validate(scope.generation, acquire: true)
        defer { recovery.release() }
        let now = Date()
        let doomed = changes.deletedTransactions.compactMap { localTransactions[$0] }
        if !doomed.isEmpty {
            await recoverableDeletions?.stage(accounts: [], transactions: doomed, at: now)
        }
        try await scope.check()
        if let store = transactions as? TransactionStore, let accountStore = accounts as? AccountStore {
            guard store.modelContainer === accountStore.modelContainer else { throw SyncError.identityChanged }
            try await store.applySyncPage(changes, accounts: localAccounts, transactions: localTransactions,
                                          accountIDs: accountIDs, transactionIDs: txIDs)
            result.rowsRead *= 2 // preflight and compare under the writer lease
        } else {
            for row in changes.accounts.values {
                try await scope.check()
                try await upsert(account: row, existsLocally: localAccounts[row.id] != nil)
            }
            for row in changes.transactions.values {
                try await scope.check()
                try await upsert(transaction: row, existsLocally: localTransactions[row.id] != nil)
            }
            for id in changes.deletedTransactions {
                try await scope.check()
                try await transactions.delete(id: id)
            }
        }
        result.accountsApplied = changes.accounts.count
        result.transactionsApplied = changes.transactions.count + changes.deletedTransactions.count
        if response.hasMore != true {
            for id in state.pendingAccountDeletes {
                if let account = localAccounts[id] {
                    try await scope.check()
                    await recoverableDeletions?.stage(accounts: [account], transactions: [], at: now)
                    try await scope.check()
                    do { try await accounts.delete(id: id) }
                    catch AccountStoreError.linkedAccount { result.deferredRows += 1; continue }
                    result.accountsApplied += 1
                }
                baseAccounts[id] = nil
                state.accountVersions[id] = nil
                state.acknowledgedRemovals[id] = removals[id]?.removedAt
                state.pendingAccountDeletes.remove(id)
            }
        }
        result.cursorHeld = result.deferredRows > 0
        result.hasMore = !result.cursorHeld && response.hasMore == true
        if !result.cursorHeld { state.cursor = response.cursor }
        state.accounts = Array(baseAccounts.values)
        state.transactions = Array(baseTransactions.values)
        try await scope.check()
        if let file = store as? FileSyncStateStore {
            result.encodedBytes = try await file.saveMeasured(state)
        } else { try await store.save(state) }
        try await scope.check()
        try await (transactions as? TransactionStore)?.acknowledgeDeletions(acknowledged)
        if !doomed.isEmpty || !response.accounts.isEmpty { await recoverableDeletions?.purgeExpired(asOf: now) }
        return result
    }

    private func removalIntents() async throws -> [UUID: AccountRemovalIntent] {
        guard let accountStore = accounts as? AccountStore else { return [:] }
        let after = SyncAttempt.current?.resetAt ?? .distantPast
        return Dictionary(uniqueKeysWithValues: try await accountStore.removalIntents()
            .filter { $0.removedAt > after }.map { ($0.id, $0) })
    }

    // MARK: Push

    /// S-03: max rows per kind per push request — half the server's `MAX_ROWS_PER_KIND` (1000), which
    /// also keeps a maximal chunk comfortably under the server's 2 MB body cap. Without chunking, the
    /// first sync of a 2,500-row ledger 400s forever (a 4xx is never retried).
    static let maxRowsPerPushChunk = 500

    /// Send only rows that differ from the baseline (new, locally edited, or deleted), split into
    /// ≤`maxRowsPerPushChunk`-per-kind chunks (S-03), each under its own idempotency key (S-16). The
    /// baseline is folded per acknowledged chunk, and ONLY for rows the server actually acknowledged
    /// (S-05) — a rejected/failed row stays dirty and is retried on the next sync.
    private func sendDelta() async throws -> SyncPushOutcome {
        guard let scope = SyncAttempt.current else { throw SyncError.notEntitled }
        try await scope.check(upload: true)
        var outcome = SyncPushOutcome()
        var state = try await baseline()
        let txStore = transactions as? TransactionStore
        let snapshot = await txStore?.checkpointIdentity()
        let revisions = try await txStore?.deletionRevisions(in: scope.generation) ?? [:]
        let removals = try await removalIntents()
        let baseAccounts = index(state.accounts)
        let baseTransactions = index(state.transactions)

        let localAccounts = try await accounts.fetchAll(includeArchived: true)
        let localTransactions = try await transactions.fetchAll()

        // PERF-24: build each wire exactly once and reuse it. Previously the diff allocated a fresh
        // wire per row inside the filter and then `.map { Wire($0) }` allocated a SECOND wire for the
        // same changed rows in the push payload. We now construct the wire once, compare it to the
        // baseline wire, and feed the surviving wires straight into the request — no double allocation
        // or re-ISO8601-formatting of the changed set. (Tracking dirty IDs to avoid materializing the
        // whole table needs repository support and is the follow-up; this is the safe in-file win.)
        let changedAccountWires = localAccounts.compactMap { account -> AccountWire? in
            let wire = AccountWire(account)
            let base = baseAccounts[account.id]
            // SEC-16 companion for S-04: the wire clamps name/bankName on egress, so an edit confined to
            // the truncated-away tail would produce an identical wire and never be pushed. Diff the FULL
            // domain strings (which the baseline retains) in addition to the wire.
            let clampedFieldChanged = base.map { $0.name != account.name || $0.bankName != account.bankName } ?? false
            return (wire == base.map { AccountWire($0) } && !clampedFieldChanged) ? nil : wire
        }
        let changedTransactionWires = localTransactions.compactMap { transaction -> TransactionWire? in
            let wire = TransactionWire(transaction)
            let base = baseTransactions[transaction.id]
            // SEC-16: the wire clamps `note` (SH-043) and `merchantName` (S-04) on egress, so an edit
            // confined to the truncated-away tail produces an identical wire and would be judged
            // "unchanged" and never pushed — a silent-loss window. Diff the FULL domain values (which the
            // baseline retains) in addition to the wire, so any edit is detected even though only the
            // clamped copy is transmitted.
            let clampedFieldChanged = base.map { $0.note != transaction.note || $0.merchantName != transaction.merchantName } ?? false
            return (wire == base.map { TransactionWire($0) } && !clampedFieldChanged) ? nil : wire
        }

        // Missing rows are never deletion authority. Only use SyncDeletionIntent and account removal
        // markers. A live row cancels a queued transaction removal (local undo).
        // S-15: clamp the originated `deletedAt` to min(deviceNow, last-known server time) so a
        // forward-set device clock can never emit a future-dated tombstone the server's sane-timestamp
        // check would reject (400ing the whole push). A slightly-early tombstone is harmless — the
        // server assigns its own authoritative `updated_at`.
        let now = Date()
        let lastServerDate = state.lastServerTime.flatMap(SyncDate.date)
        let deletedAt = SyncDate.string(min(now, lastServerDate ?? now))
        let localAccountIds = Set(localAccounts.map { $0.id })
        // SEC-100: keep the baseline domain rows (not just their wires) for the ones this device deleted, so
        // an accidental local delete originated here can be recovered from the window after it is synced away.
        let deletedAccounts = removals.values.compactMap { marker -> Account? in
            guard !localAccountIds.contains(marker.id), state.acknowledgedRemovals[marker.id] != marker.removedAt
            else { return nil }
            return baseAccounts[marker.id]
        }
        let deletedAccountWires = deletedAccounts.map { AccountWire($0, deletedAt: deletedAt) }
        let localTransactionIds = Set(localTransactions.map { $0.id })
        let deletedTransactions = revisions.keys.compactMap { id in
            localTransactionIds.contains(id) ? nil : baseTransactions[id]
        }
        let deletedTransactionWires = deletedTransactions.map { TransactionWire($0, deletedAt: deletedAt) }

        // SEC-100/S-18: stage the originated deletes into the bounded recovery window BEFORE the network
        // call (never after), so a crash mid-push can't lose the recovery copy. Staging is additive and
        // idempotent — if the push then fails, the staged copies are harmless extras.
        if let recoverableDeletions, !deletedAccounts.isEmpty || !deletedTransactions.isEmpty {
            try await scope.check(upload: true)
            try recovery.validate(scope.generation, acquire: true)
            defer { recovery.release() }
            await recoverableDeletions.stage(accounts: Array(deletedAccounts), transactions: Array(deletedTransactions), at: now)
            await recoverableDeletions.purgeExpired(asOf: now)
        }

        let transactionWires = changedTransactionWires + deletedTransactionWires
        let localAccountsById = index(localAccounts)
        let localTransactionsById = index(localTransactions)
        let size = Self.maxRowsPerPushChunk
        let dataChunks = max((changedAccountWires.count + size - 1) / size,
                             (transactionWires.count + size - 1) / size)
        let deleteChunks = (deletedAccountWires.count + size - 1) / size
        // A parent can be retired only after all movement batches and their ACKs are durable.
        for chunkIndex in 0..<max(1, dataChunks + deleteChunks) {
            let retiring = chunkIndex >= dataChunks && deleteChunks > 0
            if retiring {
                guard outcome.failedRows == 0, outcome.rejectedRows == 0 else { break }
                let linked = Set(state.transactions.map(\.accountId))
                guard !deletedAccounts.contains(where: { linked.contains($0.id) }),
                      try await removalIntents() == removals else {
                    outcome.failedRows += deletedAccounts.count
                    break
                }
            }
            let accountSlice = retiring ? Self.pushSlice(deletedAccountWires, chunk: chunkIndex - dataChunks)
                : Self.pushSlice(changedAccountWires, chunk: chunkIndex)
            let transactionSlice = Self.pushSlice(transactionWires, chunk: chunkIndex)
            if let snapshot, let current = await txStore?.checkpointIdentity(),
               snapshot.storeUUID != current.storeUUID || snapshot.epoch != current.epoch {
                throw SyncError.busy
            }
            try await scope.check(upload: true)
            // S-16: mint ONE idempotency key per chunk. `send()` reuses the same encoded body across its
            // transport retries, so the key is stable across retries by construction and the server's
            // SYNC-06 dedup can drop a duplicate delivery instead of double-applying it.
            let response = try await client.push(
                deviceId: deviceId,
                accounts: accountSlice,
                transactions: transactionSlice,
                idempotencyKey: UUID().uuidString
            )
            try await scope.check(upload: true)
            try recovery.validate(scope.generation, acquire: true)
            defer { recovery.release() }
            outcome.chunks += 1
            outcome.accountsPushed += accountSlice.count
            outcome.transactionsPushed += transactionSlice.count
            var acknowledged: [UUID: UUID] = [:]
            outcome.rejectedRows += response.accounts.rejected.count + response.transactions.rejected.count
            outcome.failedRows += min(max(0, response.accounts.failed), max(1, accountSlice.count))
                + min(max(0, response.transactions.failed), max(1, transactionSlice.count))

            // S-05: fold ONLY the rows the server acknowledged into the baseline. A `rejected` id stays
            // out (it remains dirty → retried next sync, and surfaced via `outcome.rejectedRows`). A
            // non-zero `failed` count identifies no ids, so the WHOLE kind's slice stays dirty for that
            // chunk — conservative, and safe because a re-push is an idempotent server upsert. An
            // unidentified rejection likewise cannot safely acknowledge any row in that kind.
            let ambiguous = response.partial == true && response.accounts.failed == 0 &&
                response.transactions.failed == 0 && response.accounts.rejected.isEmpty && response.transactions.rejected.isEmpty
            let rejectedAccountIds = ambiguous ? nil : response.accounts.acknowledgedRejectionIDs(for: accountSlice.map(\.id))
            let rejectedTransactionIds = ambiguous ? nil : response.transactions.acknowledgedRejectionIDs(for: transactionSlice.map(\.id))
            // Preserve the baseline on an incomplete/invalid ACK, including originated deletes.
            // Report otherwise unreported ambiguity through the existing incomplete-sync surface.
            if rejectedAccountIds == nil && response.accounts.failed <= 0 {
                outcome.failedRows += max(1, accountSlice.count)
            }
            if rejectedTransactionIds == nil && response.transactions.failed <= 0 {
                outcome.failedRows += max(1, transactionSlice.count)
            }
            var newBaseAccounts = index(state.accounts)
            var newBaseTransactions = index(state.transactions)
            if let rejectedAccountIds {
                for wire in accountSlice {
                    guard let id = UUID(uuidString: wire.id), !rejectedAccountIds.contains(id) else { continue }
                    if wire.deletedAt != nil {
                        // SEC-24: an agreed originated delete leaves the baseline (and its B3 version),
                        // so it is not re-pushed as a tombstone on every subsequent sync.
                        state.acknowledgedRemovals[id] = removals[id]?.removedAt
                        newBaseAccounts.removeValue(forKey: id)
                        state.accountVersions.removeValue(forKey: id)
                    } else if let local = localAccountsById[id] {
                        newBaseAccounts[id] = local
                    }
                }
            }
            if let rejectedTransactionIds {
                for wire in transactionSlice {
                    guard let id = UUID(uuidString: wire.id), !rejectedTransactionIds.contains(id) else { continue }
                    if wire.deletedAt != nil {
                        acknowledged[id] = revisions[id]
                        newBaseTransactions.removeValue(forKey: id)
                        state.transactionVersions.removeValue(forKey: id)
                    } else if let local = localTransactionsById[id] {
                        // Fold with raw source stripped — it is never synced, and the baseline mirrors
                        // only what the server agreed on.
                        var stripped = local
                        stripped.rawMessage = nil
                        newBaseTransactions[id] = stripped
                    }
                }
            }
            state.accounts = Array(newBaseAccounts.values)
            state.transactions = Array(newBaseTransactions.values)
            // S-15: remember the server's clock so the next originated tombstone can be clamped by it.
            state.lastServerTime = response.serverTime
            // S-03: persist the baseline per acknowledged chunk, so a failure on chunk N+1 never
            // re-pushes (or loses track of) the rows the server already acknowledged in chunks 1…N.
            try await scope.check(upload: true)
            try await store.save(state)
            try await scope.check(upload: true)
            try await txStore?.acknowledgeDeletions(acknowledged)
        }

        // Undo and never-uploaded local rows have no remote deletion to send.
        let inactive = revisions.filter { localTransactionIds.contains($0.key) || baseTransactions[$0.key] == nil }
        if !inactive.isEmpty {
            try await scope.check(upload: true)
            try recovery.validate(scope.generation, acquire: true)
            defer { recovery.release() }
            try await txStore?.acknowledgeDeletions(inactive)
        }
        await auditLog.record(AuditEvent(
            event: "sync.push",
            metadata: [
                "accounts": outcome.accountsPushed,
                "transactions": outcome.transactionsPushed,
            ]
        ))
        // SEC-105: record the completed push to the on-device egress ledger with a coarse, PII-free row
        // count (the delta that left the device) so the user's sync audit trail is honest. Recorded only
        // after the round-trip succeeds; counts only, never any transmitted row.
        egressLedger?.record(
            .cloudSync,
            detail: "push: \(outcome.accountsPushed) account(s), \(outcome.transactionsPushed) transaction(s)",
            destination: "Ghawazi sync"
        )
        return outcome
    }

    /// S-03: the `chunk`-th ≤`maxRowsPerPushChunk` slice of `wires` (empty once past the end).
    private static func pushSlice<W>(_ wires: [W], chunk: Int) -> [W] {
        let start = chunk * maxRowsPerPushChunk
        guard start < wires.count else { return [] }
        return Array(wires[start..<min(start + maxRowsPerPushChunk, wires.count)])
    }

    // MARK: - Helpers

    /// B3: is the server's version token strictly newer than the baseline version we last agreed with the
    /// server? Both are server-assigned `updated_at` strings (never a device clock), compared as instants.
    /// Returns false when the server has no version (nil — keep local), OR when we have no recorded
    /// baseline version (nil — protect unconfirmed local work), OR on a tie/unparseable value — so a local
    /// edit is only overridden when the server has *demonstrably* advanced past our baseline.
    private func serverIsNewer(_ serverVersion: String?, than baselineVersion: String?) -> Bool {
        guard let serverVersion, let server = SyncDate.date(serverVersion) else { return false }
        guard let baselineVersion, let base = SyncDate.date(baselineVersion) else { return false }
        return server > base
    }

    /// PERF-25: `existsLocally` is the insert-vs-update decision resolved from the in-memory map the
    /// caller already built, so this no longer issues a second `fetch(id:)` per row.
    private func upsert(account: Account, existsLocally: Bool) async throws {
        if existsLocally {
            try await accounts.update(account)
        } else {
            try await accounts.insert(account)
        }
    }

    private func upsert(transaction: Transaction, existsLocally: Bool) async throws {
        if existsLocally {
            try await transactions.update(transaction)
        } else {
            try await transactions.insert(transaction)
        }
    }

    private func index(_ accounts: [Account]) -> [UUID: Account] {
        Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }

    private func index(_ transactions: [Transaction]) -> [UUID: Transaction] {
        Dictionary(transactions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    }
}
