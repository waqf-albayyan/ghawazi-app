// Core transaction entity: amount as integer minor units + currency, direction, date, confidence.
import Foundation

/// A single financial event on an account: money in or money out.
///
/// `amount` is always positive minor units; `direction` carries the debit/credit signal.
/// This avoids the signed-amount ambiguity that breaks sign-dependent balance logic.
///
/// `merchantName` is the display name (normalized); the raw parsed merchant lives in `ParseResult`.
/// `confidence` reflects the parse quality — UI reacts to `.low` with a badge.
///
/// `rawMessage` is the original source text this transaction was parsed from (nil for manual entry).
/// It is **retention-controlled**: set once at ingestion and removable on its own so users can purge
/// raw source while keeping the structured transaction (privacy posture). Persistence treats it as
/// insert-only + explicit delete — a normal `update` never changes it (see `TransactionDTO`).
public struct Transaction: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public private(set) var accountId: UUID
    /// Positive booked movement in the account currency. All arithmetic uses this field.
    public private(set) var amount: Money
    /// Receipt amount before settlement. Never a second movement or a display-rate estimate.
    public private(set) var originalAmount: Money?
    public private(set) var direction: TransactionDirection
    public let date: Date
    /// Normalized display name. `nil`/blank means "no merchant on file" — the parser found nothing to
    /// extract, OR the user explicitly cleared the field in the editor; the model has no separate bit
    /// for which of the two happened (mirrors `categoryId`, which is similarly overloaded between "AI
    /// never suggested one" and "the user explicitly uncategorized this row"). This is a deliberate,
    /// documented choice rather than an oversight: every display/read site treats a nil/blank name the
    /// same honest way — shown as "Unknown" (`TransactionListViewModel.unknownMerchant`,
    /// `Institution.unknown.localizedName()` for the bank side) rather than silently vanishing — and
    /// every merchant-keying seam (`MerchantInsights.merchantKey(for:)`, `RuleLearner.key(for:)`,
    /// `AutoCategorizeFuture`) treats it as unkeyable rather than as a fabricated "Unknown" merchant.
    public var merchantName: String?
    public var categoryId: UUID?
    public var confidence: Confidence
    public var status: TransactionStatus // settlement state; `.posted` for ordinary movements
    public var note: String?             // user-supplied annotation
    public var location: String?         // FB2-51: branch/location — parsed from the message, or filled from the user's region
    public var rawMessage: String?       // original parsed source text; deletable for retention control
    public var excludedFromReports: Bool  // user opt-out: kept in the ledger/list but excluded from spending reports (Task 102)
    public var isBusiness: Bool           // user flag: counts toward VAT / expense-report / freelance-income views

    /// Fabricated-data honesty flag (portfolio review, 2026-07-22): `true` only for a row that originated
    /// from `SampleData` (previews, the demo cohort, the in-memory demo-mode scope) rather than a real
    /// parsed/imported/manually-entered transaction. Defaults to `false` for every real row. This is the
    /// SAME flag that must survive into every export artifact — see `CSVBackupBundle.transactionColumns`
    /// and `LocalDataExportService`, which both surface it so a fabricated net-worth/spending figure can
    /// never leave the device looking like real money without saying so.
    public var isSampleData: Bool

    /// NF-008 — Free-form, cross-cutting labels ("trip:Dubai", "reimbursable", "gift"). Distinct from the
    /// single-purpose `isBusiness` / `excludedFromReports` flags and from the single `categoryId`: a row can
    /// carry any number of tags. On-device only; persisted as a normalized array (see `withTags`). Order is
    /// preserved for display but membership is what matters — use `hasTag`/`allTags` for set semantics.
    public var tags: [String]

    /// NF-009 — Deterministic category split. When non-nil this transaction's amount is divided across
    /// several categories whose minor-unit amounts sum **exactly** to the parent (no float drift). The parent
    /// is then excluded from per-category spend (`isSplitParent`) and the children are counted instead.
    /// nil = an ordinary single-category transaction. Stored on-device; reporting consumes `splitAllocations`.
    public var splits: [TransactionSplit]?

    /// NF-014 — Bank/transaction reference number. Parsed from the source message when present (e.g. an
    /// authorization / RRN / reference field), or synthesized deterministically (`synthesizedReference`)
    /// when absent. Shown in detail's Source section, included in search, and used as a strong dedup
    /// tiebreaker. nil only for legacy rows written before this field existed.
    public var reference: String?
    /// T4 — when set, this row is one leg of a linked internal transfer pair (points at the counterpart's
    /// id). Linked legs keep their real debit/credit direction (so balances stay correct) but are flagged
    /// `excludedFromReports`, so the pair never counts as spending or income.
    public var linkedTransferId: UUID?

    /// LP-5 (design decision B) — a compact, per-field provenance snapshot captured at write time: which
    /// source produced each extracted field (`"template"` / `"heuristic"` / `"positional"` / `"salvage"` /
    /// `"ai"` / `"user"`) and the confidence score it carried, keyed by `ParsedFieldKind.rawValue`. This is
    /// **supplementary display/audit data for the review-row "which field to focus" UI** — never a second
    /// source of truth for review-queue banding, which stays exactly `confidence`/`confidence.level` as
    /// today. Deliberately captured here rather than re-derived by re-parsing `rawMessage` on demand: the
    /// app ships a privacy promise that raw source text can be purged while keeping the structured
    /// transaction (`RawMessageView`'s delete-raw flow), so a re-derive-on-demand design would silently
    /// break the moment a user exercises that right, and would also disagree with itself after any parser
    /// update. `nil` for manual entry, CSV/OFX import, and every legacy row. An edit made in the review
    /// flow stamps the edited field's entry as `"user"` (see `TransactionDetailView`).
    public var fieldProvenance: [String: FieldProvenanceEntry]?

    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        accountId: UUID,
        amount: Money,
        originalAmount: Money? = nil,
        direction: TransactionDirection,
        date: Date,
        merchantName: String? = nil,
        categoryId: UUID? = nil,
        confidence: Confidence = .high,
        status: TransactionStatus = .posted,
        note: String? = nil,
        location: String? = nil,
        rawMessage: String? = nil,
        excludedFromReports: Bool = false,
        isBusiness: Bool = false,
        isSampleData: Bool = false,
        tags: [String] = [],
        splits: [TransactionSplit]? = nil,
        reference: String? = nil,
        linkedTransferId: UUID? = nil,
        fieldProvenance: [String: FieldProvenanceEntry]? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.accountId = accountId
        self.amount = amount
        self.originalAmount = originalAmount
        self.direction = direction
        self.date = date
        self.merchantName = merchantName
        self.categoryId = categoryId
        self.confidence = confidence
        self.status = status
        self.note = note
        self.location = location
        self.rawMessage = rawMessage
        self.excludedFromReports = excludedFromReports
        self.isBusiness = isBusiness
        self.isSampleData = isSampleData
        self.tags = Transaction.normalizeTags(tags)
        self.splits = splits
        self.reference = reference
        self.linkedTransferId = linkedTransferId
        self.fieldProvenance = fieldProvenance
        self.createdAt = createdAt
    }

    // MARK: - Codable (backward-compatible)

    private enum CodingKeys: String, CodingKey {
        case id, accountId, amount, originalAmount, direction, date, merchantName, categoryId
        case confidence, status, note, location, rawMessage, excludedFromReports, isBusiness, createdAt
        case tags, splits, reference, linkedTransferId, isSampleData, fieldProvenance
    }

    /// Custom decoder so a backup/sync payload written **before** `status` existed still loads: a row
    /// lacking the key defaults to `.posted`. `encode(to:)` stays synthesized. All other fields decode
    /// exactly as the synthesized initializer would.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id            = try c.decode(UUID.self, forKey: .id)
        accountId     = try c.decode(UUID.self, forKey: .accountId)
        amount        = try c.decode(Money.self, forKey: .amount)
        originalAmount = try c.decodeIfPresent(Money.self, forKey: .originalAmount)
        direction     = try c.decode(TransactionDirection.self, forKey: .direction)
        date          = try c.decode(Date.self, forKey: .date)
        merchantName  = try c.decodeIfPresent(String.self, forKey: .merchantName)
        categoryId    = try c.decodeIfPresent(UUID.self, forKey: .categoryId)
        confidence    = try c.decode(Confidence.self, forKey: .confidence)
        status        = try c.decodeIfPresent(TransactionStatus.self, forKey: .status) ?? .posted
        note          = try c.decodeIfPresent(String.self, forKey: .note)
        location      = try c.decodeIfPresent(String.self, forKey: .location)
        rawMessage    = try c.decodeIfPresent(String.self, forKey: .rawMessage)
        excludedFromReports = try c.decodeIfPresent(Bool.self, forKey: .excludedFromReports) ?? false
        isBusiness    = try c.decodeIfPresent(Bool.self, forKey: .isBusiness) ?? false
        // Fabricated-data honesty flag: additive, so a payload written before it existed decodes to
        // `false` — i.e. "not sample data" — which is correct for every real row ever persisted.
        isSampleData  = try c.decodeIfPresent(Bool.self, forKey: .isSampleData) ?? false
        // NF-008 / NF-009 / NF-014: all additive — a payload written before these fields existed decodes
        // to empty tags / no split / nil reference, so old backups and sync rows still load.
        tags          = Transaction.normalizeTags(try c.decodeIfPresent([String].self, forKey: .tags) ?? [])
        splits        = try c.decodeIfPresent([TransactionSplit].self, forKey: .splits)
        reference     = try c.decodeIfPresent(String.self, forKey: .reference)
        linkedTransferId = try c.decodeIfPresent(UUID.self, forKey: .linkedTransferId)
        // LP-5: additive, like every other field added since v0.4.6 — a payload written before this
        // column existed decodes to nil (no provenance snapshot), never a decode failure.
        fieldProvenance = try c.decodeIfPresent([String: FieldProvenanceEntry].self, forKey: .fieldProvenance)
        createdAt     = try c.decode(Date.self, forKey: .createdAt)
    }

    public var isDebit: Bool    { direction == .debit }
    public var isCredit: Bool   { direction == .credit }
    public var isTransfer: Bool { direction == .transfer }

    /// Signed amount in minor units: negative for debits, positive for credits, **zero for
    /// transfers** (balance-neutral). Use only for arithmetic that needs a single signed number
    /// (e.g. running balance).
    public var signedAmountMinor: Int64 {
        status.affectsBalance ? direction.signedMinor(amount.amountMinor) : 0
    }

    /// Amount-display sign glyph: "−" debit, "+" credit, "" transfer (neutral, no sign).
    public var displaySignPrefix: String {
        guard status.affectsBalance else { return "" }
        switch direction {
        case .debit:    return "−"
        case .credit:   return "+"
        case .transfer: return ""
        }
    }

    /// An imported declined row can contain an available balance misparsed as the attempted charge.
    /// Keep that evidence in storage while withholding the amount until a human establishes it.
    public var hasUnconfirmedAttemptAmount: Bool {
        status == .declined && fieldProvenance?["amount"]?.source != FieldProvenanceEntry.userSource
    }

    public func displayAmountString(locale: Locale = .current, showCode: Bool = true) -> String {
        hasUnconfirmedAttemptAmount
            ? String(localized: "integrity.amountUnknown", defaultValue: "Attempt amount unknown")
            : displaySignPrefix + amount.displayString(locale: locale, showCode: showCode)
    }

    // MARK: - NF-008 Free-form tags

    /// Canonicalize a tag set: trim whitespace, drop empties, de-duplicate **case-insensitively** while
    /// preserving first-seen order and the user's chosen casing. Keeps the chip editor and tag filter
    /// deterministic ("Gift" and "gift" are one tag) without losing display intent.
    public static func normalizeTags(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for tag in raw {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted { out.append(trimmed) }
        }
        return out
    }

    /// Case-insensitive membership test for the tag filter chip.
    public func hasTag(_ tag: String) -> Bool {
        let key = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return false }
        return tags.contains { $0.lowercased() == key }
    }

    /// A copy with `tag` added (idempotent, normalized). Use from the chip editor.
    public func addingTag(_ tag: String) -> Transaction {
        guard !hasTag(tag) else { return self }
        var copy = self
        copy.tags = Transaction.normalizeTags(tags + [tag])
        return copy
    }

    /// A copy with `tag` removed (case-insensitive).
    public func removingTag(_ tag: String) -> Transaction {
        let key = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var copy = self
        copy.tags = tags.filter { $0.lowercased() != key }
        return copy
    }

    /// A copy with a fully-replaced, normalized tag set.
    public func withTags(_ newTags: [String]) -> Transaction {
        var copy = self
        copy.tags = Transaction.normalizeTags(newTags)
        return copy
    }

    // MARK: - NF-009 Category splits

    /// `true` when this row's amount is divided across multiple categories. A split parent is excluded
    /// from per-category spend; its children carry the category-level amounts instead.
    public var isSplitParent: Bool {
        guard let splits else { return false }
        return !splits.isEmpty
    }

    /// The split allocations, or an empty array when this is an ordinary single-category row.
    public var splitAllocations: [TransactionSplit] { splits ?? [] }

    /// Sum of the split children in minor units (0 when not split).
    public var splitTotalMinor: Int64 {
        splitAllocations.reduce(0) { $0 + $1.amountMinor }
    }

    /// Deterministic integrity check: a split must have ≥1 child and the children must sum **exactly**
    /// to the parent amount in minor units (no float drift). Children must be non-negative. Use before
    /// persisting an edited split so reporting never sees a parent that doesn't reconcile.
    public var splitsReconcile: Bool {
        guard isSplitParent else { return true }   // not split → trivially consistent
        let kids = splitAllocations
        guard kids.allSatisfy({ $0.amountMinor >= 0 }) else { return false }
        return splitTotalMinor == amount.amountMinor
    }

    /// Build an exact-sum split from category→minor-unit allocations, distributing any rounding
    /// remainder deterministically onto the **first** child so the children always reconcile to the
    /// parent to the last baisa (OMR 3-decimal safe). Returns nil if `allocations` is empty or any
    /// amount is negative; the caller should fall back to a single-category assignment.
    ///
    /// `allocations` are taken as authoritative minor-unit amounts; this only corrects a residual gap
    /// (e.g. a UI that split by percentage and lost a unit to rounding) against `amount`.
    public func makingSplit(_ allocations: [TransactionSplit]) -> [TransactionSplit]? {
        guard !allocations.isEmpty, allocations.allSatisfy({ $0.amountMinor >= 0 }) else { return nil }
        let parentMinor = amount.amountMinor
        let sum = allocations.reduce(Int64(0)) { $0 + $1.amountMinor }
        let residual = parentMinor - sum
        guard residual != 0 else { return allocations }
        var corrected = allocations
        let firstAdjusted = corrected[0].amountMinor + residual
        guard firstAdjusted >= 0 else { return nil }   // residual can't push a child negative
        corrected[0] = TransactionSplit(
            categoryId: corrected[0].categoryId,
            amountMinor: firstAdjusted,
            note: corrected[0].note
        )
        return corrected
    }

    /// A copy carrying a validated, exact-sum split. The parent is automatically excluded from spending
    /// reports (children are counted instead). Returns the row unchanged if the split can't reconcile —
    /// callers should surface that rather than persist a drifting split.
    public func withSplit(_ allocations: [TransactionSplit]) -> Transaction {
        guard let reconciled = makingSplit(allocations) else { return self }
        var copy = self
        copy.splits = reconciled
        copy.excludedFromReports = true
        return copy
    }

    /// A copy with any split removed; the row reverts to its single `categoryId`. Does not re-enable
    /// `excludedFromReports` (that's a separate user flag) — call site decides.
    public func clearingSplit() -> Transaction {
        guard isSplitParent else { return self }
        var copy = self
        copy.splits = nil
        return copy
    }

    // MARK: - NF-014 Reference number

    /// The reference to show/search/dedup on: the parsed `reference` when present, otherwise a
    /// deterministic synthesized one derived from the row's content signature. Never nil.
    public var displayReference: String {
        if let reference, !reference.trimmingCharacters(in: .whitespaces).isEmpty { return reference }
        return synthesizedReference
    }

    /// `true` when the reference was actually parsed from the source (vs. synthesized). UI can label a
    /// synthesized reference differently (e.g. dimmed) so the user knows it's derived, not from the bank.
    public var hasParsedReference: Bool {
        guard let reference else { return false }
        return !reference.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A short, stable, deterministic reference synthesized from the transaction's content when the bank
    /// didn't supply one. Same inputs → same string, so it's usable as a dedup tiebreaker and is stable
    /// across re-renders **and process launches**. Format: `GHW-` + 8 uppercase hex chars of a content hash.
    ///
    /// Uses a fixed-seed FNV-1a hash rather than Swift's `Hasher` — the standard library's `Hasher` is
    /// seeded with per-process randomness, so it would produce a different string every launch and break
    /// the stability promise above (search / dedup tiebreaker).
    public var synthesizedReference: String {
        // Same field signature as before, joined with a separator that can't appear inside a field.
        let day = Int(date.timeIntervalSinceReferenceDate / 86_400)
        let signature = [
            accountId.uuidString,
            String(amount.amountMinor),
            amount.currency.code,
            String(describing: direction),
            String(day),
            merchantName?.lowercased() ?? ""
        ].joined(separator: "\u{1F}")

        // FNV-1a (64-bit) over the UTF-8 bytes — deterministic across launches and platforms.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in signature.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        let hex = String(hash & 0xFFFF_FFFF, radix: 16, uppercase: true)
        let padded = String(repeating: "0", count: max(0, 8 - hex.count)) + hex
        return "GHW-\(padded)"
    }

    /// Editing a single posting must never move only half a transfer, orphan
    /// allocations, reinterpret a currency or return a corrected row to the inbox.
    func canReassign(to destination: Account) -> Bool {
        !isSampleData && !isTransfer && linkedTransferId == nil && !isSplitParent
            && !destination.isArchived && destination.id != IngestionComposition.unassignedAccountId
            && destination.currency == amount.currency
    }

    /// Preserve the source identity and duplicate key when a posting changes accounts.
    public func withAccountId(_ newAccountId: UUID) -> Transaction {
        var copy = self
        copy.accountId = newAccountId
        return copy
    }

    func withDirection(_ direction: TransactionDirection) -> Transaction {
        var copy = self
        copy.direction = direction
        return copy
    }

    /// Explicit review of legacy foreign entries only. Split allocations and transfer pairs
    /// require separate reconciliation and cannot be silently re-denominated.
    func booking(_ booked: Money, on account: Account) -> Transaction? {
        guard account.id == accountId, booked.currency == account.currency,
              amount.currency.code != booked.currency.code, booked.amountMinor > 0,
              amount.amountMinor > 0, status.affectsBalance, originalAmount == nil,
              !isSplitParent, linkedTransferId == nil else { return nil }
        var copy = self
        copy.originalAmount = amount
        copy.amount = booked
        return copy
    }

    public func withReference(_ ref: String?) -> Transaction {
        var copy = self
        let trimmed = ref?.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.reference = (trimmed?.isEmpty == false) ? trimmed : nil
        return copy
    }

    /// Whether `query` matches this transaction's reference (NF-014 search inclusion). Case-insensitive,
    /// substring; checks both the parsed and the synthesized reference so either is findable.
    public func referenceMatches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return false }
        if let reference, reference.lowercased().contains(q) { return true }
        return synthesizedReference.lowercased().contains(q)
    }

    // MARK: - Hashable (tag-order-invariant)

    /// DOM-29 — Custom `==`/`hash(into:)` instead of the synthesized conformance so that `tags`, which is
    /// an **ordered** array kept only for display, contributes with **set** (order-independent) semantics.
    /// Two transactions identical in every meaningful field but differing only in tag *order* must be equal
    /// and hash equal (the synthesized version folded the array in positionally and treated them as unequal).
    /// Membership is what matters for tags (matching `hasTag`), so both sides compare a case-insensitive tag
    /// set. Every other field keeps ordinary value semantics.
    public static func == (lhs: Transaction, rhs: Transaction) -> Bool {
        lhs.id == rhs.id &&
        lhs.accountId == rhs.accountId &&
        lhs.amount == rhs.amount &&
        lhs.originalAmount == rhs.originalAmount &&
        lhs.direction == rhs.direction &&
        lhs.date == rhs.date &&
        lhs.merchantName == rhs.merchantName &&
        lhs.categoryId == rhs.categoryId &&
        lhs.confidence == rhs.confidence &&
        lhs.status == rhs.status &&
        lhs.note == rhs.note &&
        lhs.location == rhs.location &&
        lhs.rawMessage == rhs.rawMessage &&
        lhs.excludedFromReports == rhs.excludedFromReports &&
        lhs.isBusiness == rhs.isBusiness &&
        lhs.splits == rhs.splits &&
        lhs.reference == rhs.reference &&
        lhs.linkedTransferId == rhs.linkedTransferId &&
        lhs.createdAt == rhs.createdAt &&
        lhs.tagSet == rhs.tagSet
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(accountId)
        hasher.combine(amount)
        hasher.combine(originalAmount)
        hasher.combine(direction)
        hasher.combine(date)
        hasher.combine(merchantName)
        hasher.combine(categoryId)
        hasher.combine(confidence)
        hasher.combine(status)
        hasher.combine(note)
        hasher.combine(location)
        hasher.combine(rawMessage)
        hasher.combine(excludedFromReports)
        hasher.combine(isBusiness)
        hasher.combine(splits)
        hasher.combine(reference)
        hasher.combine(linkedTransferId)
        hasher.combine(createdAt)
        // Order-independent: hash the case-insensitive set, not the ordered array.
        hasher.combine(tagSet)
    }

    /// Case-insensitive tag membership as a `Set` — the order-independent view used by `==`/`hash`.
    private var tagSet: Set<String> { Set(tags.map { $0.lowercased() }) }
}

/// NF-009 — One allocation of a split transaction: a category and the exact minor-unit amount assigned to
/// it. A parent's children must sum **exactly** to the parent amount (integer minor units, no float drift);
/// `Transaction.splitsReconcile` enforces that before persistence. On-device only.
public struct TransactionSplit: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var categoryId: UUID?
    /// Non-negative minor units (same currency as the parent — splits never cross currencies).
    public var amountMinor: Int64
    public var note: String?

    public init(id: UUID = UUID(), categoryId: UUID?, amountMinor: Int64, note: String? = nil) {
        self.id = id
        self.categoryId = categoryId
        self.amountMinor = amountMinor
        self.note = note
    }

    // Backward/forward-compatible decode: `id`/`note` are optional so a payload written without them
    // still loads.
    private enum CodingKeys: String, CodingKey { case id, categoryId, amountMinor, note }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id          = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        categoryId  = try c.decodeIfPresent(UUID.self, forKey: .categoryId)
        amountMinor = try c.decode(Int64.self, forKey: .amountMinor)
        note        = try c.decodeIfPresent(String.self, forKey: .note)
    }

    /// This allocation expressed as `Money` in the parent's currency.
    public func amount(in currency: Currency) -> Money {
        Money(amountMinor: amountMinor, currency: currency)
    }
}

/// LP-5 (design decision B) — one field's provenance: which source produced it, and the confidence score
/// it carried. `source` is a small closed vocabulary kept as a plain `String` (not an enum) so this stays
/// forward-compatible the same way every other DTO-adjacent raw-value column in this file is (mirrors
/// `TransactionStatus`/`TransactionDirection` decoding — an unrecognized future value round-trips instead
/// of failing to decode): `"template"` (any built-in/generic/custom bank template match), `"heuristic"`
/// (the pre-layered flat pass, or a layered L1/L2 anchored/keyword match), `"positional"` (L3), `"salvage"`
/// (L4), `"ai"` (the premium AI extractor/validator), or `"user"` (the value came from an edit in the
/// review flow — always the strongest possible source).
public struct FieldProvenanceEntry: Hashable, Codable, Sendable {
    public let source: String
    public let score: Double

    public init(source: String, score: Double) {
        self.source = source
        self.score = score
    }

    /// The dedicated source label stamped whenever a user edits a field in the review flow — the single
    /// source of truth for that string so `TransactionDetailView` and any future writer never drift.
    public static let userSource = "user"
}
