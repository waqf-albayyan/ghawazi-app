// Storage-agnostic contract for reading/writing transactions (keeps the domain free of Apple APIs).
import Foundation

/// J1-01/J1-02 — a stable keyset cursor for store-side paging: the `(date, createdAt, id)` of the last
/// row already loaded. A page fetch returns rows strictly after this position (older date, or the same
/// date with an older `createdAt`, tie-broken on `id`), so successive pages never overlap and a repeat
/// fetch never re-reads rows already delivered. Living in the Domain layer (not the UI) so any
/// `TransactionRepository` conformer — the SwiftData store, the decoy scope, test doubles — can push it
/// into its own query instead of the caller pulling the whole table and cutting it in memory.
public struct TransactionCursor: Equatable, Sendable {
    public let date: Date
    public let createdAt: Date
    public let id: UUID

    /// Matches the descending SwiftData sort, including rows migrated with identical timestamps.
    public func includes(_ row: Transaction) -> Bool {
        if row.date != date { return row.date < date }
        if row.createdAt != createdAt { return row.createdAt < createdAt }
        return row.id < id
    }

    public init(date: Date, createdAt: Date, id: UUID) {
        self.date = date
        self.createdAt = createdAt
        self.id = id
    }
}

/// Composable filter passed to `TransactionRepository.fetch(query:)`.
///
/// All fields are optional — unset fields are ignored (i.e. they do not filter).
/// Using a query struct avoids proliferating `fetch(accountId:)`, `fetch(from:to:)`, … overloads
/// and lets callers combine predicates without a combinatorial method explosion.
public struct TransactionQuery: Sendable {
    public var accountId: UUID?
    public var categoryId: UUID?
    public var from: Date?
    public var to: Date?
    /// When set, returns only transactions at or below this confidence level.
    /// e.g. `.low` → only low-confidence; `.medium` → low and medium.
    public var maxConfidenceLevel: ConfidenceLevel?
    public var limit: Int?

    // MARK: NF-005 — pushable text/amount/direction predicates
    //
    // These let the SQLite-backed store filter search/amount/direction *in the descriptor*
    // (parity with the date/account/category/confidence predicates) instead of every keystroke
    // doing `fetchAll()` then filtering in Swift — O(table) per keystroke. All fields are
    // optional and additive: unset fields never filter, so existing callers/queries are unaffected.

    /// Case-insensitive substring match against merchant name / note / raw source text.
    /// Empty / whitespace-only strings are treated as unset (no filtering).
    public var searchText: String?
    /// Inclusive lower bound on the transaction's *positive* amount in minor units
    /// (OMR 3-decimal: bounds stay integer minor units, never a floating major value).
    public var minAmountMinor: Int64?
    /// Inclusive upper bound on the transaction's *positive* amount in minor units.
    public var maxAmountMinor: Int64?
    /// Restrict to debit or credit. `nil` returns both directions.
    public var direction: TransactionDirection?

    // MARK: perf-12 — pushable "uncategorized" flag + in-memory canonical-merchant filter
    //
    // Both scope the merchant-history / category back-fill fetches (TransactionDetailView) so they no
    // longer `fetchAll()` then filter in Swift over the whole table. Additive and optional: unset fields
    // never filter, so existing callers are unaffected.

    /// When true, returns only transactions with **no** category (`categoryId == nil`). This is a
    /// clean equality that the SwiftData store pushes into the `#Predicate` (SQL/index-backed).
    public var onlyUncategorized: Bool = false
    /// Case-insensitive **exact** match against the raw `merchantName` (trimmed). Unlike the *canonical*
    /// merchant key (which requires locale-aware normalization + aliasing and so isn't expressible in a
    /// `#Predicate`), this narrows the fetch by the stored merchant string. Callers that need the
    /// canonical grouping still re-run their normalizer over the (now much smaller) result set.
    /// Empty / whitespace-only strings are treated as unset (no filtering).
    public var merchantNameExact: String?

    /// J1-01/J1-02 — keyset paging cursor. When set, only rows strictly after this position (in the
    /// store's `date desc, createdAt desc, id desc` order) are returned, so a `limit`-bounded page fetch never
    /// re-scans rows already delivered by an earlier page.
    public var cursor: TransactionCursor?

    public init(
        accountId: UUID? = nil,
        categoryId: UUID? = nil,
        from: Date? = nil,
        to: Date? = nil,
        maxConfidenceLevel: ConfidenceLevel? = nil,
        limit: Int? = nil,
        searchText: String? = nil,
        minAmountMinor: Int64? = nil,
        maxAmountMinor: Int64? = nil,
        direction: TransactionDirection? = nil,
        onlyUncategorized: Bool = false,
        merchantNameExact: String? = nil,
        cursor: TransactionCursor? = nil
    ) {
        self.accountId = accountId
        self.categoryId = categoryId
        self.from = from
        self.to = to
        self.maxConfidenceLevel = maxConfidenceLevel
        self.limit = limit
        self.searchText = Self.normalizedSearch(searchText)
        self.minAmountMinor = minAmountMinor
        self.maxAmountMinor = maxAmountMinor
        self.direction = direction
        self.onlyUncategorized = onlyUncategorized
        self.merchantNameExact = Self.normalizedSearch(merchantNameExact)
        self.cursor = cursor
    }

    /// Trim a raw search string to `nil` when it carries no searchable content, so a stray
    /// space from a cleared search box doesn't filter everything out.
    private static func normalizedSearch(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// True when any NF-005 text/amount/direction field is set. The SwiftData store uses this to
    /// decide whether an in-memory filtering pass is needed (and therefore whether the SQL
    /// `fetchLimit` can be safely applied). Account/category/date/confidence are excluded — those
    /// are pushed into the descriptor.
    public var hasTextAmountDirectionFilter: Bool {
        searchText != nil || minAmountMinor != nil || maxAmountMinor != nil || direction != nil
            || merchantNameExact != nil
    }

    /// Pure, deterministic application of the NF-005 text/amount/direction predicates to a single
    /// transaction. The SwiftData store pushes the equivalent clauses into the `FetchDescriptor`;
    /// in-memory fakes and any caller still on a `fetchAll()` path can reuse this so behavior is
    /// identical regardless of where the filtering happens. The account/category/date/confidence
    /// fields are intentionally *not* re-checked here — those are already store-side predicates.
    ///
    /// Offline-first / deterministic-first: no AI, no network, no locale-dependent number parsing.
    public func matchesTextAmountDirection(_ transaction: Transaction) -> Bool {
        if let direction, transaction.direction != direction { return false }
        let minor = transaction.amount.amountMinor
        if let minAmountMinor, minor < minAmountMinor { return false }
        if let maxAmountMinor, minor > maxAmountMinor { return false }
        if let needle = searchText?.lowercased() {
            let haystacks = [
                transaction.merchantName,
                transaction.note,
                transaction.rawMessage,
                transaction.location
            ]
            var hit = haystacks.contains { ($0?.lowercased().contains(needle)) == true }
            // NF-008 tags and NF-014 reference (parsed + synthesized) are documented search fields.
            if !hit {
                hit = transaction.tags.contains { $0.lowercased().contains(needle) }
            }
            if !hit {
                hit = transaction.referenceMatches(needle)
            }
            if !hit { return false }
        }
        if let exact = merchantNameExact?.lowercased() {
            let name = transaction.merchantName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if name != exact { return false }
        }
        return true
    }
}

/// Storage-agnostic CRUD + query contract for `Transaction`.
///
/// Concrete implementations live in the `Data` layer (SwiftData, in-memory for tests).
/// The domain and UI layers depend only on this protocol — never on SwiftData types directly.
/// All operations are `async throws` so implementations are free to use any storage backend.
public protocol TransactionRepository: Sendable {
    // MARK: Writes
    func insert(_ transaction: Transaction) async throws
    /// Persists all of `transaction`'s fields **except `rawMessage`**, which is retention-controlled:
    /// set at `insert` and removed only via `deleteRawMessage`, so an edit never loses or resurrects it.
    func update(_ transaction: Transaction) async throws
    func delete(id: UUID) async throws
    /// Erase every transaction (account deletion / right-to-erasure, SEC#30).
    func deleteAll() async throws
    /// Retention control: remove a transaction's raw source text while keeping the structured row.
    /// Throws if no transaction with `id` exists. A no-op (already nil) still succeeds.
    func deleteRawMessage(id: UUID) async throws

    // MARK: Reads
    func fetch(id: UUID) async throws -> Transaction?
    func fetch(query: TransactionQuery) async throws -> [Transaction]
    func fetchAll() async throws -> [Transaction]

    // MARK: Counts / projections
    //
    // PERF-069 / PERF-299 — conditional logic ("is the ledger empty?", "how many rows match this
    // window?") only needs a count, not the materialized rows. A dedicated `count(query:)` lets the
    // SwiftData store answer with `ModelContext.fetchCount` (a `SELECT COUNT(*)` — no row hydration,
    // no domain-model mapping) instead of fetching the full result set just to read `.count`.

    /// Number of transactions matching `query`, without materializing the rows. Applies the same
    /// account/category/date/confidence/uncategorized predicates as `fetch(query:)`; the NF-005
    /// text/amount/direction predicates are still honored (see the default implementation note).
    func count(query: TransactionQuery) async throws -> Int
}

/// Atomic compare-and-update used when a confirmed operation changes two ledger rows.
protocol ConditionalTransactionUpdating: TransactionRepository {
    func updatePair(_ first: Transaction, _ second: Transaction,
                    ifUnchangedFrom originalFirst: Transaction, and originalSecond: Transaction) async throws
}

public extension TransactionRepository {
    /// Default erase-all: delete each transaction (best-effort). The SwiftData store overrides this with
    /// a single batch delete; this default keeps lightweight fakes conforming without boilerplate.
    func deleteAll() async throws {
        for transaction in try await fetchAll() { try? await delete(id: transaction.id) }
    }

    /// Default count: run the query and count the result. Correct for every conformer (including
    /// in-memory fakes) and honors the in-memory NF-005 predicates. The SwiftData store overrides this
    /// with `ModelContext.fetchCount` when no in-memory filtering is needed, so the common case never
    /// hydrates the rows just to count them.
    func count(query: TransactionQuery = TransactionQuery()) async throws -> Int {
        try await fetch(query: query).count
    }
}

/// PF-I — a `TransactionRepository` that can also produce the lightweight, `rawMessage`-free analytic
/// projection (PERF-31: `TransactionAnalyticRow` — id/account/amount/currency/direction/date/category/
/// status/excludedFromReports) instead of hydrating full domain models. Mirrors the
/// `BatchInsertingTransactionRepository` opt-in pattern: a store conforms and callers that want the
/// lighter path cast `as? any AnalyticProjectingTransactionRepository`; stores that don't conform simply
/// aren't offered it, and the caller falls back to `fetchAll()`.
public protocol AnalyticProjectingTransactionRepository: TransactionRepository {
    func fetchAnalyticRows(query: TransactionQuery) async throws -> [TransactionAnalyticRow]
}
