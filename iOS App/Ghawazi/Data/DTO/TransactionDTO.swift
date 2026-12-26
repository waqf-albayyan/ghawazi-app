// Maps between domain models and the rows persisted locally or synced to the server.
import SwiftData
import Foundation

/// SwiftData persistence model for `Transaction`.
///
/// `Transaction` is a value type and cannot be used directly with SwiftData (which needs
/// reference types). This DTO flattens nested value types (Money, Confidence) into scalar
/// columns so the schema stays simple and SQL-friendly.
///
/// Column mapping:
///   amountMinor + currencyCode  →  Money
///   directionRaw                →  TransactionDirection.rawValue
///   confidenceLevelRaw + score  →  Confidence
///
/// `id` is marked `.unique` so the fetch-by-id predicate and upsert logic work correctly.
/// `accountId`, `categoryId` are stored as UUIDs without a SwiftData relation — the domain
/// layer owns the relationship semantics, not the store.
///
/// `rawMessage` (added v0.4.6) is an additive optional column — a lightweight SwiftData migration
/// (existing rows default to nil). It is **retention-controlled**: written at `insert`, never touched
/// by `update`, and cleared only by `TransactionStore.deleteRawMessage` — so an ordinary edit can
/// neither lose nor resurrect a purged source.
@Model
final class TransactionDTO {

    /// PERF-10: index the columns every report/list/query filters and sorts on, so date-range and
    /// account/category predicates are index-backed instead of forcing full SQLite table scans.
    /// `date` is the primary sort/filter axis; `accountId`/`categoryId` are the common equality keys.
    ///
    /// NOTE: a `#Index<TransactionDTO>([\.date], [\.accountId], [\.categoryId], [\.date, \.accountId])`
    /// would make these predicates index-backed, but `#Index` requires iOS 18 and the app targets
    /// iOS 17.0 — so it is deferred until the deployment target moves to iOS 18. The bulk of PERF-10's
    /// win is still realized on iOS 17 via the `analyticProperties` projection below (PERF-31), which
    /// avoids faulting `rawMessage` and other heavy columns during analytics reads.

    @Attribute(.unique) var id: UUID
    var accountId: UUID
    var amountMinor: Int64
    var currencyCode: String
    /// Persisted minor-unit scale (INF#44). Additive optional column — existing rows read back `nil` and
    /// fall back to the code's known scale. Storing it stops a 3-decimal currency from being re-derived as
    /// 2 decimals (a 1000x mis-scale) if the code is ever missing from `Currency.knownScales`.
    var currencyScale: Int?
    // Additive fields are all nil for existing rows. Never derive these from a display rate.
    var originalAmountMinor: Int64?
    var originalCurrencyCode: String?
    var originalCurrencyScale: Int?
    var directionRaw: String        // TransactionDirection.rawValue
    var date: Date
    var merchantName: String?
    var categoryId: UUID?
    var confidenceLevelRaw: String  // ConfidenceLevel.rawValue
    var confidenceScore: Double     // 0.0 – 1.0
    /// `TransactionStatus.rawValue` (added v0.13.8). An additive **optional** column (like `rawMessage`):
    /// SwiftData's automatic lightweight migration adds it without a new versioned schema, and existing
    /// rows read back `nil`, which `domainModel` maps to `.posted`.
    var statusRaw: String?
    var note: String?
    /// FB2-51 — branch/location (parsed from the message, or filled from the user's region). Additive
    /// optional column; legacy rows read back nil.
    var location: String?
    var rawMessage: String?         // original parsed source text; nil once purged for retention
    /// Task 102 — per-transaction opt-out of spending reports. Additive optional column; legacy rows read nil -> false.
    var excludedFromReports: Bool?
    /// Business flag for VAT / expense-report / freelance-income views. Additive optional column; legacy rows read nil -> false.
    var isBusiness: Bool?
    /// Fabricated-data honesty flag (portfolio review, 2026-07-22): `true` only for a row seeded from
    /// `SampleData` (demo cohort / demo-mode scope), never a real parsed/imported/manual row. Additive
    /// optional column; legacy rows (all real data, written before this column existed) read back
    /// nil -> false. Must round-trip through every persistence/export path a real transaction does, so a
    /// fabricated figure can never silently lose its marker on the way to disk or to an export file.
    var isSampleData: Bool?
    /// NF-008 — free-form tags, persisted as JSON-encoded `[String]`. Additive optional column; legacy rows
    /// read back nil, which decodes to an empty tag set. Stored as `Data?` (not a relation) because tags are a
    /// normalized on-device value array, not an entity.
    var tagsData: Data?
    /// NF-009 — category split, persisted as JSON-encoded `[TransactionSplit]`. Additive optional column; legacy
    /// rows read back nil, which decodes to "no split" (ordinary single-category row). nil and `[]` are kept
    /// distinct: nil = not split, so an empty-children edge case never masquerades as a split parent.
    var splitsData: Data?
    /// NF-014 — bank/transaction reference number (parsed from the source, or nil for legacy rows / when the
    /// bank supplied none). Additive optional scalar column; legacy rows read back nil and fall back to the
    /// domain's synthesized reference.
    var reference: String?
    /// T4 — counterpart id when this row is one leg of a linked internal transfer pair. Additive optional
    /// column; legacy rows read back nil (not part of a transfer).
    var linkedTransferId: UUID?
    /// LP-5 (design decision B) — per-field parse provenance ({source, score} keyed by
    /// `ParsedFieldKind.rawValue`), JSON-encoded. Additive optional column, same pattern as `tagsData` /
    /// `splitsData`: legacy rows and manual/CSV/OFX entries read back nil (no snapshot). Supplementary
    /// display/audit data for the review-row "which field to focus" UI — never a second source of truth
    /// for confidence banding, which stays `confidenceLevelRaw`/`confidenceScore` exactly as today.
    var fieldProvenanceData: Data?
    var createdAt: Date

    init(
        id: UUID,
        accountId: UUID,
        amountMinor: Int64,
        currencyCode: String,
        currencyScale: Int? = nil,
        originalAmount: Money? = nil,
        directionRaw: String,
        date: Date,
        merchantName: String?,
        categoryId: UUID?,
        confidenceLevelRaw: String,
        confidenceScore: Double,
        statusRaw: String? = nil,
        note: String?,
        location: String? = nil,
        rawMessage: String?,
        excludedFromReports: Bool? = nil,
        isBusiness: Bool? = nil,
        isSampleData: Bool? = nil,
        tagsData: Data? = nil,
        splitsData: Data? = nil,
        reference: String? = nil,
        linkedTransferId: UUID? = nil,
        fieldProvenanceData: Data? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.accountId = accountId
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        self.currencyScale = currencyScale
        self.originalAmountMinor = originalAmount?.amountMinor
        self.originalCurrencyCode = originalAmount?.currency.code
        self.originalCurrencyScale = originalAmount?.currency.minorUnitScale
        self.directionRaw = directionRaw
        self.date = date
        self.merchantName = merchantName
        self.categoryId = categoryId
        self.confidenceLevelRaw = confidenceLevelRaw
        self.confidenceScore = confidenceScore
        self.statusRaw = statusRaw
        self.note = note
        self.location = location
        self.rawMessage = rawMessage
        self.excludedFromReports = excludedFromReports
        self.isBusiness = isBusiness
        self.isSampleData = isSampleData
        self.tagsData = tagsData
        self.splitsData = splitsData
        self.reference = reference
        self.linkedTransferId = linkedTransferId
        self.fieldProvenanceData = fieldProvenanceData
        self.createdAt = createdAt
    }

    // MARK: - JSON encode/decode for value-array columns (NF-008 / NF-009)

    /// JSON-encode tags for the `tagsData` column. An empty set is stored as nil so an unset legacy row and a
    /// deliberately-empty one read back identically (both → no tags), keeping migration round-trips clean.
    private static func encodeTags(_ tags: [String]) -> Data? {
        guard !tags.isEmpty else { return nil }
        return try? JSONEncoder().encode(tags)
    }

    /// Decode `tagsData` back to a normalized tag set; nil/garbage → empty (safe fallback, never throws).
    private static func decodeTags(_ data: Data?) -> [String] {
        guard let data, let tags = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Transaction.normalizeTags(tags)
    }

    /// JSON-encode splits for the `splitsData` column. nil (not split) stays nil; a non-nil split — even an
    /// empty array — is preserved so the parent/child distinction survives the round-trip.
    private static func encodeSplits(_ splits: [TransactionSplit]?) -> Data? {
        guard let splits else { return nil }
        return try? JSONEncoder().encode(splits)
    }

    /// Outcome of reading the `splitsData` column, distinguishing the three states that matter to
    /// reporting (DOM-27): a genuinely unsplit row vs. a decoded split vs. a *corrupt* split blob that
    /// must not be silently treated as unsplit.
    private enum DecodedSplits {
        /// Column was nil — an ordinary single-category row (not a split parent).
        case notSplit
        /// Column decoded cleanly to these allocations.
        case splits([TransactionSplit])
        /// Non-nil bytes that failed to decode — the row *was* a split parent but its children are
        /// unrecoverable. We keep it excluded from reports so the parent's amount can't re-enter spend.
        case corrupt
    }

    /// Decode `splitsData` once, classifying it so callers can react to corruption instead of conflating
    /// it with "not split".
    private static func classifySplits(_ data: Data?) -> DecodedSplits {
        guard let data else { return .notSplit }
        guard let decoded = try? JSONDecoder().decode([TransactionSplit].self, from: data) else {
            return .corrupt
        }
        return .splits(decoded)
    }

    /// LP-5: JSON-encode the provenance map for `fieldProvenanceData`. `nil`/empty both persist as nil —
    /// mirrors `encodeTags`'s "empty stores as nil" so an unset legacy row and a deliberately-empty one
    /// read back identically.
    private static func encodeFieldProvenance(_ map: [String: FieldProvenanceEntry]?) -> Data? {
        guard let map, !map.isEmpty else { return nil }
        return try? JSONEncoder().encode(map)
    }

    /// Decode `fieldProvenanceData` back to a provenance map; nil/garbage → nil (safe fallback, never
    /// throws) — a corrupt or pre-column blob is supplementary audit data, never worth failing the read.
    private static func decodeFieldProvenance(_ data: Data?) -> [String: FieldProvenanceEntry]? {
        guard let data else { return nil }
        return try? JSONDecoder().decode([String: FieldProvenanceEntry].self, from: data)
    }

    // MARK: - Domain → DTO

    convenience init(transaction: Transaction) {
        self.init(
            id: transaction.id,
            accountId: transaction.accountId,
            amountMinor: transaction.amount.amountMinor,
            currencyCode: transaction.amount.currency.code,
            currencyScale: transaction.amount.currency.minorUnitScale,
            originalAmount: transaction.originalAmount,
            directionRaw: transaction.direction.rawValue,
            date: transaction.date,
            merchantName: transaction.merchantName,
            categoryId: transaction.categoryId,
            confidenceLevelRaw: transaction.confidence.level.rawValue,
            confidenceScore: transaction.confidence.score,
            statusRaw: transaction.status.rawValue,
            note: transaction.note,
            location: transaction.location,
            rawMessage: transaction.rawMessage,
            excludedFromReports: transaction.excludedFromReports,
            isBusiness: transaction.isBusiness,
            isSampleData: transaction.isSampleData,
            tagsData: TransactionDTO.encodeTags(transaction.tags),
            splitsData: TransactionDTO.encodeSplits(transaction.splits),
            reference: transaction.reference,
            linkedTransferId: transaction.linkedTransferId,
            fieldProvenanceData: TransactionDTO.encodeFieldProvenance(transaction.fieldProvenance),
            createdAt: transaction.createdAt
        )
    }

    // MARK: - DTO → Domain

    var originalAmount: Money? {
        guard let amount = originalAmountMinor, let code = originalCurrencyCode,
              let scale = originalCurrencyScale, Currency.scaleRange.contains(scale) else { return nil }
        return Money(amountMinor: amount, currency: Currency(code: code, minorUnitScale: scale))
    }

    var domainModel: Transaction {
        // DOM-14 / INF#44: guard the legacy nil-scale read fallback. A row with no persisted
        // `currencyScale` (written before the column existed) whose code is ALSO absent from
        // `Currency.knownScales` would have its scale silently re-derived — risking a mis-scale (a
        // 3-decimal OMR amount read as 2 decimals, a 1000x error). We can't recover the true scale
        // here, so flag such a row for review via `excludedFromReports` rather than trusting a
        // possibly mis-scaled amount in reports. Shipping codes all have known scales, so this only
        // trips for genuinely unknown codes with no persisted scale (money-scale invariant: OMR=3).
        let scaleUnrecoverable = (currencyScale == nil) && !Currency.hasKnownScale(currencyCode)

        // DOM-27: read the split blob once. A corrupt blob means the row *was* a split parent whose
        // children can't be rebuilt — keep it excluded from reports so its full amount can't re-enter
        // per-category spend, instead of silently reverting it to an ordinary single-category row.
        let splitState = TransactionDTO.classifySplits(splitsData)
        let decodedSplits: [TransactionSplit]?
        let splitsCorrupt: Bool
        switch splitState {
        case .notSplit:
            decodedSplits = nil
            splitsCorrupt = false
        case .splits(let allocations):
            decodedSplits = allocations
            splitsCorrupt = false
        case .corrupt:
            decodedSplits = nil
            splitsCorrupt = true
        }

        return Transaction(
            id: id,
            accountId: accountId,
            // INF#44: use the persisted scale when present; only fall back to the code's known scale for
            // legacy rows written before the column existed.
            amount: Money(
                amountMinor: amountMinor,
                currency: currencyScale.map { Currency(code: currencyCode, minorUnitScale: $0) }
                    ?? Currency(code: currencyCode)
            ),
            originalAmount: originalAmount,
            direction: TransactionDirection(rawValue: directionRaw) ?? .debit,
            date: date,
            merchantName: merchantName,
            categoryId: categoryId,
            confidence: Confidence(
                level: ConfidenceLevel(rawValue: confidenceLevelRaw) ?? .low,
                score: confidenceScore
            ),
            status: TransactionStatus(rawValue: statusRaw ?? "") ?? .posted,
            note: note,
            location: location,
            rawMessage: rawMessage,
            excludedFromReports: (excludedFromReports ?? false) || splitsCorrupt || scaleUnrecoverable,
            isBusiness: isBusiness ?? false,
            isSampleData: isSampleData ?? false,
            tags: TransactionDTO.decodeTags(tagsData),
            splits: decodedSplits,
            reference: reference,
            linkedTransferId: linkedTransferId,
            fieldProvenance: TransactionDTO.decodeFieldProvenance(fieldProvenanceData),
            createdAt: createdAt
        )
    }

    // MARK: - In-place update

    func update(from transaction: Transaction) {
        accountId = transaction.accountId
        amountMinor = transaction.amount.amountMinor
        currencyCode = transaction.amount.currency.code
        currencyScale = transaction.amount.currency.minorUnitScale
        // A legacy client omitting the optional triple cannot erase the receipt.
        if let original = transaction.originalAmount {
            originalAmountMinor = original.amountMinor
            originalCurrencyCode = original.currency.code
            originalCurrencyScale = original.currency.minorUnitScale
        }
        directionRaw = transaction.direction.rawValue
        date = transaction.date
        merchantName = transaction.merchantName
        categoryId = transaction.categoryId
        confidenceLevelRaw = transaction.confidence.level.rawValue
        confidenceScore = transaction.confidence.score
        statusRaw = transaction.status.rawValue
        note = transaction.note
        location = transaction.location
        excludedFromReports = transaction.excludedFromReports
        isBusiness = transaction.isBusiness
        isSampleData = transaction.isSampleData
        tagsData = TransactionDTO.encodeTags(transaction.tags)
        splitsData = TransactionDTO.encodeSplits(transaction.splits)
        reference = transaction.reference
        linkedTransferId = transaction.linkedTransferId
        fieldProvenanceData = TransactionDTO.encodeFieldProvenance(transaction.fieldProvenance)
        // id, createdAt are immutable. `accountId` IS mutable here (JI-05/JI-09 account-delete and
        // sender-mapping re-home both rebuild a `Transaction` via `reassignedToAccount(_:)` and persist
        // it through this same `update(from:)` path — it must carry the new account through).
        // rawMessage is intentionally NOT updated here: it is retention-controlled (insert-only +
        // explicit delete), so a normal edit can neither lose nor resurrect a purged source.
    }

    /// Retention control: drop the raw source text while keeping the structured row intact.
    func clearRawMessage() {
        rawMessage = nil
    }

    // MARK: - Analytic projection (PERF-31)

    /// The columns reports / Home insights / `BalanceService` actually read. They deliberately
    /// EXCLUDE `rawMessage` — the full original SMS/notification text — and `note`, which hot read
    /// paths never touch. Pair this with a `FetchDescriptor` whose `propertiesToFetch` is set to
    /// these key paths so the large `rawMessage` column is faulted out of bulk analytic scans
    /// instead of being decoded for the whole table on every load.
    ///
    /// The persistence layer owns the fetch: `TransactionStore.fetchAnalyticRows(query:)` builds the
    /// descriptor below (reusing the same predicate/sort/limit as `fetch(query:)`) so callers get a
    /// `[TransactionAnalyticRow]` without the raw source text:
    /// ```swift
    /// var descriptor = FetchDescriptor<TransactionDTO>(sortBy: [SortDescriptor(\.date)])
    /// descriptor.propertiesToFetch = TransactionDTO.analyticProperties
    /// let rows = try context.fetch(descriptor).map(\.analyticRow)
    /// ```
    /// PF-I: `statusRaw` + `excludedFromReports` added so `BalanceService`/`HomeViewModel` consumers that
    /// used to require a full `fetchAll()` (declined-transaction exclusion, per-transaction report
    /// opt-out) can read this lighter projection instead. Still no `rawMessage`/`note`/`splitsData`.
    static let analyticProperties: [PartialKeyPath<TransactionDTO>] = [
        \.id, \.accountId, \.amountMinor, \.currencyCode, \.currencyScale, \.directionRaw,
        \.date, \.categoryId, \.statusRaw, \.excludedFromReports, \.linkedTransferId
    ]

    /// A lightweight, `rawMessage`-free read projection for analytic/dashboard paths.
    ///
    /// PF-I: `excludedFromReports` folds in the DOM-14 "scale unrecoverable" safety exclusion the same
    /// way `domainModel` does (both read `currencyScale`/`currencyCode`, already faulted into this
    /// projection) — so a row a report screen would exclude never silently re-enters a projection-backed
    /// consumer's spend/balance sum. `splitsCorrupt` is deliberately NOT replicated: detecting it needs
    /// decoding `splitsData`, the exact heavy-column fault this projection exists to avoid, and a corrupt
    /// persisted split blob is an at-rest data-corruption edge case, not a normal parsing/exclusion path.
    var analyticRow: TransactionAnalyticRow {
        let scaleUnrecoverable = (currencyScale == nil) && !Currency.hasKnownScale(currencyCode)
        return TransactionAnalyticRow(
            id: id,
            accountId: accountId,
            amountMinor: amountMinor,
            currencyCode: currencyCode,
            currencyScale: currencyScale,
            directionRaw: directionRaw,
            date: date,
            categoryId: categoryId,
            statusRaw: statusRaw,
            excludedFromReports: (excludedFromReports ?? false) || linkedTransferId != nil || scaleUnrecoverable
        )
    }
}

/// Minimal read model for hot analytic paths (reports, Home insights, balance sums).
///
/// Carries only the columns those paths consume — no `rawMessage`, `note`, or splits/tags — so the
/// large source text stays faulted out of bulk scans (PERF-31). For full detail / audit, use
/// `TransactionDTO.domainModel`.
///
/// PF-I: `public` (with a public init) because it now flows through public API — `BalanceService.balance
/// (rows:)`, `WidgetSnapshotWriter.write(rows:)`, and the `AnalyticProjectingTransactionRepository`
/// refinement — mirroring `BalanceSummand`'s existing public-projection shape in `BalanceService.swift`.
public struct TransactionAnalyticRow: Sendable, Identifiable {
    public let id: UUID
    public let accountId: UUID
    public let amountMinor: Int64
    public let currencyCode: String
    public let currencyScale: Int?
    public let directionRaw: String
    public let date: Date
    public let categoryId: UUID?
    /// PF-I — `TransactionStatus.rawValue` (mirrors `TransactionDTO.statusRaw`), so a projection consumer
    /// can apply the same `.status != .declined` (and future pending-hold) rules `BalanceService` applies
    /// to full domain models, without hydrating one.
    public let statusRaw: String?
    /// PF-I — the same per-transaction report opt-out `Transaction.excludedFromReports` carries, folded
    /// with the DOM-14 scale-unrecoverable safety exclusion at projection time (see `TransactionDTO.analyticRow`).
    public let excludedFromReports: Bool

    public init(
        id: UUID, accountId: UUID, amountMinor: Int64, currencyCode: String, currencyScale: Int?,
        directionRaw: String, date: Date, categoryId: UUID?, statusRaw: String?, excludedFromReports: Bool
    ) {
        self.id = id
        self.accountId = accountId
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        self.currencyScale = currencyScale
        self.directionRaw = directionRaw
        self.date = date
        self.categoryId = categoryId
        self.statusRaw = statusRaw
        self.excludedFromReports = excludedFromReports
    }

    public var direction: TransactionDirection { TransactionDirection(rawValue: directionRaw) ?? .debit }
    /// Mirrors `TransactionDTO.domainModel`'s exact fallback (`TransactionStatus(rawValue:) ?? .posted`),
    /// so a status value not yet a defined `TransactionStatus` case (NF-050) resolves identically on both
    /// the full domain model and this projection.
    public var status: TransactionStatus { TransactionStatus(rawValue: statusRaw ?? "") ?? .posted }
    // INF#44: honor the persisted scale so analytic sums never re-derive (and mis-scale) the amount.
    public var amount: Money {
        Money(
            amountMinor: amountMinor,
            currency: currencyScale.map { Currency(code: currencyCode, minorUnitScale: $0) }
                ?? Currency(code: currencyCode)
        )
    }

    /// Signed amount in minor units (negative for debits, zero for transfers) for running-balance / total sums.
    public var signedAmountMinor: Int64 {
        status.affectsBalance ? direction.signedMinor(amountMinor) : 0
    }
}
