// The readable transaction list: merchant, bank, amount, date — the core "where did my money go" screen.
import SwiftUI

/// A `TransactionRepository` that can update many transactions in **one** store write (PERF-22).
/// Bulk recategorize uses this when the backing store conforms (it fetches the affected ids in a
/// single `id IN (…)` descriptor, mutates them, and saves once) — far cheaper than N per-row updates,
/// each with its own `save()`. Stores that don't conform fall back to the per-row `update`.
/// Mirrors the `BatchInsertingTransactionRepository` opt-in pattern.
public protocol BatchUpdatingTransactionRepository: TransactionRepository {
    /// Updates all matching rows in one save; returns the ids actually found and written.
    @discardableResult
    func update(_ transactions: [Transaction]) async throws -> [UUID]
}

/// The SwiftData store already implements the batch update (one `id IN (…)` fetch + single `save()`,
/// PERF-22); this declares its conformance so the runtime `as?` cast in `recategorize` resolves and
/// the batched path is actually taken.
extension TransactionStore: BatchUpdatingTransactionRepository {}

/// J1-10 — a `TransactionRepository` that can delete many transactions in **one** store write, mirroring
/// `BatchUpdatingTransactionRepository`. Batch delete (select-all → Delete) uses this when the backing
/// store conforms; stores that don't fall back to the per-id `delete(id:)`.
public protocol BatchDeletingTransactionRepository: TransactionRepository {
    /// Deletes all matching rows in one save; returns the ids actually found and removed.
    @discardableResult
    func delete(ids: [UUID]) async throws -> [UUID]
}

/// The SwiftData store already implements the batch delete (one `id IN (…)` fetch + single `save()`,
/// J1-10); this declares its conformance so the runtime `as?` cast in `TransactionListViewModel` resolves.
extension TransactionStore: BatchDeletingTransactionRepository {}

/// One presented transaction. Kept free of SwiftUI and persistence types so the list's shape is pure
/// and unit-testable; the view formats `amount`/`date` for display and colors by `direction`.
struct TransactionRow: Identifiable, Equatable, Sendable {
    let id: UUID                 // the transaction id
    let merchant: String         // display name; a fallback is substituted when the parse had none
    /// Resolved from the owning account's `bankName`. `nil` ONLY for a genuinely bank-less account
    /// (`.cash` — no institution concept applies); for any other account whose `bankName` is blank, or
    /// when no owning account could be resolved at all, this carries `Institution.unknown.localizedName()`
    /// ("Unknown"/"غير معروف") instead of omitting the bank silently (see `makeRows`).
    let bankName: String?
    let amount: Money
    let date: Date
    /// Retain the store's secondary ordering key for restoring an edited or deleted row.
    let createdAt: Date
    let direction: TransactionDirection
    let confidenceLevel: ConfidenceLevel   // drives the inline low/medium badge; high shows nothing
    let status: TransactionStatus
    var hasUnconfirmedAttemptAmount: Bool = false
    /// Pre-rendered "3 Jun 2026" — computed once in `makeRows` (off the body) with one shared
    /// formatter, so the row body never resolves a locale-bound `Date.FormatStyle` per cell/scroll
    /// (PERF-06).
    let dateText: String
    /// The owning account, so the persistent filter chips (NF-002) can filter per-account without a
    /// second lookup, and the row stays self-describing for client-side text/filter matching.
    let accountId: UUID
    /// Current category (nil = uncategorized). Drives the inline quick-tag chip (NF-003) and the
    /// "Uncategorized" filter chip (NF-002). Kept on the row so neither needs a back-reference fetch.
    let categoryId: UUID?
    /// Optional user note — included in the client-side text search haystack (NF-001) alongside merchant.
    let note: String?
    /// B1/F4 — true when this row's category is a transfer category (ATM/CDM/account move). Such a row is
    /// neither income nor expense: it's excluded from the Income/Expense filter chips and rendered with a
    /// neutral sign/color, matching how Reports/Insights already treat transfers. Defaulted so non-list
    /// constructors and previews are unaffected; `makeRows` stamps it from the injected transfer-id set.
    var isTransfer: Bool = false
}

/// Built-in, deterministic filter chips for the list (NF-002). Backed by `SmartFilter.matches` so the
/// list reuses the already-tested predicate engine instead of re-implementing the logic. Per-account
/// chips are generated dynamically from the loaded accounts (so they're not modeled here).
enum TransactionListChip: Hashable, Sendable {
    case income
    case expense
    case lowConfidence
    case uncategorized
    case account(UUID)

    static let quickChoices: [Self] = [.lowConfidence, .uncategorized, .income, .expense]

    /// English title for the chip (user-facing strings localize inline at the call site).
    var titleKey: String.LocalizationValue {
        switch self {
        case .income:        return "Income"
        case .expense:       return "Expense"
        case .lowConfidence: return "Needs review"
        case .uncategorized: return "Uncategorized"
        case .account:       return "Account"   // overridden with the account name at render time
        }
    }
}

/// T5 — the advanced filter sheet's criteria, applied on top of the text search and chips. Every field
/// is optional and AND-combined; an unset field doesn't constrain. Pure, row-level matcher so the visible
/// list and the batch selection both derive from one predicate. Amount bounds apply only within
/// `amountCurrency` (no implicit FX), mirroring `SmartFilter`.
struct TransactionListFilter: Equatable, Sendable {
    var direction: TransactionDirection?
    var categoryId: UUID?
    var minAmountMinor: Int64?
    var maxAmountMinor: Int64?
    var amountCurrency: Currency?
    /// Confidence ceiling — match rows at or below this level (e.g. `.low` → only low-confidence rows).
    var maxConfidence: ConfidenceLevel?
    var startDate: Date?
    var endDate: Date?

    var isActive: Bool {
        direction != nil || categoryId != nil || minAmountMinor != nil || maxAmountMinor != nil
            || maxConfidence != nil || startDate != nil || endDate != nil
    }

    func matches(_ row: TransactionRow) -> Bool {
        if let direction, row.direction != direction { return false }
        if let categoryId, row.categoryId != categoryId { return false }
        if minAmountMinor != nil || maxAmountMinor != nil {
            guard let amountCurrency, row.amount.currency == amountCurrency else { return false }
            if let lo = minAmountMinor, row.amount.amountMinor < lo { return false }
            if let hi = maxAmountMinor, row.amount.amountMinor > hi { return false }
        }
        if let maxConfidence, !SmartFilter.confidence(row.confidenceLevel, isAtOrBelow: maxConfidence) { return false }
        if let startDate, row.date < startDate { return false }
        if let endDate, row.date > endDate { return false }
        return true
    }

    /// H3 — a "today" preset reachable from Home's "Spent today" card. bug-19/ACC-22: default to the
    /// report calendar (Asia/Muscat) so the day window matches how `HomeViewModel` buckets "Spent today";
    /// otherwise, near a day boundary in a non-Muscat zone, the card total and the opened list disagree.
    static func today(calendar: Calendar = ReportingService.reportCalendar, now: Date = Date()) -> TransactionListFilter {
        var f = TransactionListFilter()
        let start = calendar.startOfDay(for: now)
        f.startDate = start
        // UI1-28: end just before next-day start so a transaction timestamped in the final sub-second
        // window (23:59:59.xxx) isn't dropped by the old `-1 second` gap. A 1 ns offset is below Date's
        // float resolution at current epochs (collapses back to midnight), so subtract a representable 1 ms.
        f.endDate = calendar.date(byAdding: .day, value: 1, to: start)?.addingTimeInterval(-0.001)
        return f
    }
}

/// One immutable filter per generation. Only predicates which SwiftData applies BEFORE
/// fetchLimit belong in the query. Text/direction would trigger an unbounded store scan,
/// and a raw substring would discard matches on folded Arabic, bank or formatted amount.
struct TransactionListStoreFilter: Equatable, Sendable {
    let needle: String
    let chips: Set<TransactionListChip>
    let advanced: TransactionListFilter
    private let accountIDs: Set<UUID>

    init(searchText: String = "", chips: Set<TransactionListChip> = [], advanced: TransactionListFilter = .init()) {
        needle = Self.fold(searchText)
        self.chips = chips
        self.advanced = advanced
        accountIDs = Set(chips.compactMap {
            if case let .account(id) = $0 { return id }
            return nil
        })
    }

    var isActive: Bool { !needle.isEmpty || !chips.isEmpty || advanced.isActive }

    func query(after cursor: TransactionCursor?, limit: Int) -> TransactionQuery {
        // Needs review includes medium. Preserve a stricter advanced ceiling.
        let ceiling: ConfidenceLevel? = chips.contains(.lowConfidence) && advanced.maxConfidence != .low
            ? .medium : advanced.maxConfidence
        return TransactionQuery(
            accountId: accountIDs.count == 1 ? accountIDs.first : nil,
            categoryId: advanced.categoryId, from: advanced.startDate, to: advanced.endDate,
            maxConfidenceLevel: ceiling, limit: limit,
            onlyUncategorized: chips.contains(.uncategorized), cursor: cursor
        )
    }

    private static func fold(_ text: String) -> String {
        SmartFilter.fold(TemplateRegex.foldArabicForMatch(text))
    }

    func matches(_ row: TransactionRow, transaction: Transaction? = nil) -> Bool {
        guard advanced.matches(row), accountIDs.isEmpty || accountIDs.contains(row.accountId) else { return false }
        if chips.contains(.lowConfidence), row.confidenceLevel == .high { return false }
        if chips.contains(.uncategorized), row.categoryId != nil { return false }
        if chips.contains(.income) || chips.contains(.expense) {
            guard !row.isTransfer, (row.direction == .credit && chips.contains(.income))
                || (row.direction == .debit && chips.contains(.expense)) else { return false }
        }
        guard !needle.isEmpty else { return true }
        func contains(_ text: String?) -> Bool {
            guard let text else { return false }
            let folded = Self.fold(text)
            // Arabic names match at the start of a token, including partial typing.
            // Keep literal substring search for notes, amounts and Latin references.
            if let scalar = needle.unicodeScalars.first, (0x0621...0x064A).contains(scalar.value) {
                return folded.ranges(of: needle).contains { range in
                    range.lowerBound == folded.startIndex ||
                        !folded[folded.index(before: range.lowerBound)].isLetter
                }
            }
            return folded.contains(needle)
        }
        if contains(row.merchant) || contains(row.bankName) || contains(row.note) { return true }
        if needle.contains(where: { $0.isNumber }),
           row.amount.decimalString.contains(needle) || contains(row.amount.displayString(showCode: false)) { return true }
        // Search structured metadata without copying protected raw messages into the display model.
        guard let transaction else { return false }
        if contains(transaction.location) || contains(transaction.reference)
            || transaction.tags.contains(where: { contains($0) }) { return true }
        // Synthesized references are ASCII and derive an integer day from the date.
        guard needle.utf8.allSatisfy({ $0 < 128 }),
              Int(exactly: (transaction.date.timeIntervalSinceReferenceDate / 86_400).rounded(.towardZero)) != nil
        else { return false }
        return contains(transaction.synthesizedReference)
    }
}

enum TransactionPageOutcome: Equatable {
    case advanced, exhausted, paused, busy, cancelled, failed, stalled, invalidated
}

struct TransactionListRevision: Equatable, Sendable {
    let storeUUID: UUID
    let epoch: Int64
}

/// J1-04 — how many of a batch mutation's targets actually succeeded, so a caller can roll back / report
/// a failure instead of the old try?-swallowed error silently pretending the whole batch worked.
struct BatchOutcome<T: Sendable>: Sendable {
    let succeeded: [T]
    let failedCount: Int
    var hasFailures: Bool { failedCount > 0 }
}

/// Loads stored transactions and turns them into display rows. The data source is injected as a
/// `fetch` closure rather than a concrete repository so the screen previews and tests without a
/// SwiftData store; the app uses the `repository:` convenience init.
///
/// Account → bank resolution is done here from an injected `accounts` set (a managed account store
/// arrives in v0.5.0); until then callers pass the accounts they know (sample accounts in previews).
/// Each row carries its `confidenceLevel` so the list can flag low/medium parses with a badge; the
/// full `Transaction` is retained by id so tapping a row can push the detail/edit screen.
@MainActor
final class TransactionListViewModel: ObservableObject {

    /// Substituted when a transaction has no parsed/entered merchant, so the row is never blank.
    /// `nonisolated` so the `nonisolated` `makeRows(...)` (run off the main actor) can read it.
    nonisolated static let unknownMerchant = String(localized: "Unknown merchant")

    /// PART A — the bank side of "Unknown". `account.bankName` is free text the user typed (or that an
    /// onboarding/import flow filled in); `nil` for it can mean two different things this resolves
    /// honestly instead of both silently vanishing:
    ///   - a `.cash` account: there is genuinely no institution to show — stays `nil`, unchanged.
    ///   - any other account with a blank/absent `bankName`, OR no owning account resolved at all (a
    ///     stale/unmapped `accountId`): the bank was never identified — shows `Institution.unknown`'s
    ///     bilingual name ("Unknown"/"غير معروف") rather than omitting the subtitle/search field.
    /// `Institution` itself models `ParseResult.bankId` (the parser's own attribution), not this free-text
    /// field; reusing its `.unknown` label here keeps "Unknown" worded identically on both sides.
    nonisolated private static func resolvedBankName(for account: Account?) -> String? {
        if let account, account.id == IngestionComposition.unassignedAccountId {
            return account.localizedDisplayName
        }
        if let account, account.isCash { return nil }
        if let bank = account?.bankName?.trimmingCharacters(in: .whitespacesAndNewlines), !bank.isEmpty {
            return bank
        }
        return Institution.unknown.localizedName()
    }

    /// Page size for the keyset-cursor paging (PE-061/PE-062). The first page loads on `load()`; each
    /// `loadNextPage` pulls another window. Kept modest so the initial render is cheap on long ledgers.
    nonisolated static let pageSize = 50

    /// J1-03 — safety valve on the "keep paging while a filtered page comes back empty" loop (fixes the
    /// filtered-empty-first-page deadlock). Bounds a single `load`/`loadNextPage` call to at most this many
    /// round trips (10 × `pageSize` = 500 rows scanned) so a filter that matches nothing deep in a very
    /// long ledger can't spin indefinitely; `hasMore` still reflects whether more rows remain to try.
    nonisolated static let maxAutoPageAttempts = 10

    // Publish state changes, not a fresh copy of every retained row per append.
    private(set) var rows: [TransactionRow] = []
    private(set) var lastCommitNanoseconds: UInt64 = 0
    @Published private(set) var hasLoaded = false
    /// True while a `loadNextPage` is in flight, so the `onAppear` trigger (PE-062) doesn't stack
    /// overlapping page fetches.
    @Published private(set) var isPaging = false
    /// False once a page returns fewer than `pageSize` rows — there is nothing more to load (PE-061).
    @Published private(set) var hasMore = true
    /// J1-04 — true when the most recent `load()`/`loadNextPage()` threw instead of returning rows. Kept
    /// distinct from "the store has zero transactions" so the view can show a retryable error state
    /// instead of quietly rendering the empty-ledger illustration for what is actually a read failure.
    @Published private(set) var loadFailed = false

    private(set) var sections: [TransactionSection] = []
    private(set) var filter = TransactionListStoreFilter()
    private(set) var scannedCount = 0
    @Published private(set) var progress = 0
    @Published private(set) var paused = false
    private var generation: UInt64 = 0
    private var cursor: TransactionCursor?
    private var restoreDepth = 0
    private var restartRequired = false
    private var revision: TransactionListRevision?
    private let readRevision: () async -> TransactionListRevision?

    private let accounts: [Account]
    /// B1/F4 — transfer-category ids, stamped onto each row by `makeRows` so the list filter/sign know a
    /// row is an ATM/CDM/account move (neither income nor expense). Defaulted empty for previews/tests.
    private let transferCategoryIds: Set<UUID>
    private let fetchTransactions: () async throws -> [Transaction]
    /// Keyset page fetch: returns up to `limit` transactions strictly older than `cursor` (newest-first),
    /// narrowed by `storeFilter` (J1-03). `nil` cursor = the first page. When the backing fetch can't
    /// page, this is nil and the list loads the whole table at once via `fetchTransactions` (back-compat).
    private let fetchPage: ((_ after: TransactionCursor?, _ limit: Int, _ storeFilter: TransactionListStoreFilter) async throws -> [Transaction])?
    /// Resolve one transaction by id for the detail push without retaining the whole table (PE-063).
    private let fetchOne: (UUID) async throws -> Transaction?
    /// Persists one edited transaction. A closure (not the repository directly) so previews/tests can
    /// inject a no-op or an in-memory double; the app wires it to `repository.update`. J1-04: now throws
    /// instead of swallowing the store's error, so callers can roll back an optimistic UI change.
    private let applyUpdate: (Transaction) async throws -> Void
    /// Persists many edited transactions in one store write (PERF-22). Returns the ids actually
    /// written, or `nil` when the backing store can't batch (then we fall back to `applyUpdate`).
    private let applyBatchUpdate: ([Transaction]) async throws -> [UUID]?
    /// Removes one transaction from the store (NF-004 soft-delete commits the tombstone here).
    private let applyDelete: (UUID) async throws -> Void
    /// J1-10 — batch delete: returns the ids actually removed, or `nil` when the backing store can't
    /// batch (then callers fall back to per-id `applyDelete`).
    private let applyBatchDelete: ([UUID]) async throws -> [UUID]?
    /// Re-inserts a previously-deleted transaction on restore (NF-004/NF-006 Undo). A closure so
    /// previews/tests inject a no-op; the app wires it to `repository.insert`.
    private let applyInsert: (Transaction) async throws -> Void
    /// FIX-4: feeds one merchant→category correction into the self-feeding learning loop. A closure (not
    /// a direct `LearnedRuleStore.record` call) so tests can inject an isolated `UserDefaults` suite or a
    /// spy instead of writing into the real on-device store; the app default wires the production path.
    private let recordLearnedCorrection: (String, UUID) -> Void
    /// Task 49 — user merchant-alias merges, loaded ONCE for this view model's lifetime (not per row/per
    /// bulk-recategorize call) and used to key the "distinct merchant" dedup in `recategorize` so it
    /// matches `RuleLearner`'s own alias-resolved fold key exactly.
    private let resolver: MerchantAliasResolver
    /// The loaded transactions keyed by id, so a tapped row resolves to the full entity for detail.
    private var loadedById: [UUID: Transaction] = [:]

    init(
        accounts: [Account],
        fetchTransactions: @escaping () async throws -> [Transaction],
        fetchPage: ((_ after: TransactionCursor?, _ limit: Int, _ storeFilter: TransactionListStoreFilter) async throws -> [Transaction])? = nil,
        readRevision: @escaping () async -> TransactionListRevision? = { nil },
        fetchOne: @escaping (UUID) async throws -> Transaction? = { _ in nil },
        applyUpdate: @escaping (Transaction) async throws -> Void = { _ in },
        applyBatchUpdate: @escaping ([Transaction]) async throws -> [UUID]? = { _ in nil },
        applyDelete: @escaping (UUID) async throws -> Void = { _ in },
        applyBatchDelete: @escaping ([UUID]) async throws -> [UUID]? = { _ in nil },
        applyInsert: @escaping (Transaction) async throws -> Void = { _ in },
        transferCategoryIds: Set<UUID> = [],
        recordLearnedCorrection: @escaping (String, UUID) -> Void = { LearnedRuleStore.record(merchant: $0, categoryId: $1) },
        resolver: MerchantAliasResolver = MerchantAliasStore.loadResolver()
    ) {
        self.accounts = accounts
        self.transferCategoryIds = transferCategoryIds
        self.fetchTransactions = fetchTransactions
        self.fetchPage = fetchPage
        self.readRevision = readRevision
        self.fetchOne = fetchOne
        self.applyUpdate = applyUpdate
        self.applyBatchUpdate = applyBatchUpdate
        self.applyDelete = applyDelete
        self.applyBatchDelete = applyBatchDelete
        self.applyInsert = applyInsert
        self.recordLearnedCorrection = recordLearnedCorrection
        self.resolver = resolver
    }

    /// App wiring: read stored transactions newest-first from the repository, and persist edits back.
    ///
    /// Reads go through `fetch(query:)` so SQLite applies the sort (and any predicate/limit) — rows
    /// arrive already ordered newest-first (PERF-02, PERF-11), so `makeRows` does no Swift-side sort.
    /// Bulk recategorize is wired to the store's batch update when available (PERF-22). J1-01/J1-02:
    /// page requests use the repository cursor and limit. The filter pushes only bounded
    /// predicates to the store and applies its residuals on each returned page.
    convenience init(repository: any TransactionRepository, accounts: [Account], transferCategoryIds: Set<UUID> = [],
                     recordLearnedCorrection: @escaping (String, UUID) -> Void = { LearnedRuleStore.record(merchant: $0, categoryId: $1) }) {
        self.init(
            accounts: accounts,
            fetchTransactions: { try await repository.fetch(query: TransactionQuery()) },
            fetchPage: { cursor, limit, storeFilter in
                try await repository.fetch(query: storeFilter.query(after: cursor, limit: limit))
            },
            readRevision: {
                guard let source = repository as? any BalanceCheckpointIdentitySource else { return nil }
                let identity = await source.checkpointIdentity()
                return TransactionListRevision(storeUUID: identity.storeUUID, epoch: identity.epoch)
            },
            fetchOne: { id in try await repository.fetch(id: id) },
            applyUpdate: { try await repository.update($0) },
            applyBatchUpdate: { transactions in
                guard let batch = repository as? any BatchUpdatingTransactionRepository else { return nil }
                return try await batch.update(transactions)
            },
            applyDelete: { try await repository.delete(id: $0) },
            applyBatchDelete: { ids in
                guard let batch = repository as? any BatchDeletingTransactionRepository else { return nil }
                return try await batch.delete(ids: ids)
            },
            applyInsert: { try await repository.insert($0) },
            transferCategoryIds: transferCategoryIds,
            recordLearnedCorrection: recordLearnedCorrection
        )
    }

    /// Reopening an unchanged versioned list preserves its depth and selection.
    /// A preview or decoy without an epoch always reads through its own repository.
    func open(_ requested: TransactionListStoreFilter) async {
        guard !Task.isCancelled else { return }
        if requested == filter, hasLoaded, !loadFailed, !paused, let revision {
            let request = generation
            let current = await readRevision()
            guard generation == request, !Task.isCancelled else { return }
            if current == revision { return }
            await refresh()
        } else {
            await load(storeFilter: requested, debounce: !requested.needle.isEmpty && requested.needle != filter.needle)
        }
    }

    /// Replacing a filter invalidates pending fetches before the debounce, even when the
    /// repository ignores task cancellation. Don't show or select rows from the old filter.
    @discardableResult
    func load(storeFilter: TransactionListStoreFilter = .init(), debounce: Bool = false) async -> TransactionPageOutcome {
        guard !Task.isCancelled else { return .cancelled }
        if filter != storeFilter {
            filter = storeFilter
            resetWindow()
        }
        return await read(replacing: true, target: 0, debounce: debounce)
    }

    @discardableResult
    func refresh() async -> TransactionPageOutcome {
        guard !isPaging else { return .busy }
        return await read(replacing: true, target: max(scannedCount, restoreDepth))
    }

    @discardableResult
    func loadNextPage() async -> TransactionPageOutcome {
        guard !isPaging else { return .busy }
        guard hasMore else { return .exhausted }
        return await read(replacing: cursor == nil, target: restoreDepth)
    }

    @discardableResult
    func retry() async -> TransactionPageOutcome {
        guard !isPaging else { return .busy }
        return await read(replacing: restartRequired || cursor == nil, target: restoreDepth)
    }

    func cancelPaging() {
        guard isPaging else { return }
        generation &+= 1
        isPaging = false
        hasLoaded = true
        paused = true
    }

    private func resetWindow() {
        rows = []
        sections = []
        loadedById = [:]
        cursor = nil
        revision = nil
        scannedCount = 0
        restoreDepth = 0
        hasMore = true
        hasLoaded = false
    }

    /// Each action stages at most 500 candidates. Refresh restores the previously scanned
    /// depth in bounded chunks, never by looping on the visible row count. Failures leave
    /// the previous coherent window available for an explicit retry.
    private func read(replacing: Bool, target: Int, debounce: Bool = false) async -> TransactionPageOutcome {
        guard !Task.isCancelled else { return .cancelled }
        generation &+= 1
        let request = generation
        let snapshot = filter
        isPaging = true
        paused = false
        loadFailed = false
        restartRequired = replacing
        restoreDepth = target
        progress = 0
        defer {
            if generation == request {
                isPaging = false
                hasLoaded = true
            }
        }

        func checkCurrent() throws {
            guard generation == request, !Task.isCancelled else { throw CancellationError() }
        }
        do {
            if debounce {
                try await Task.sleep(nanoseconds: 200_000_000)
                try checkCurrent()
            }
            let start = await readRevision()
            try checkCurrent()
            guard start?.epoch != -1 else { return invalidate() }
            // A write between gestures requires a fresh prefix. Never append a page from
            // another revision, including a same-size replacement or a new store lifetime.
            let replace = replacing || revision != start
            if revision != nil && revision != start {
                let depth = replacing ? target : max(target, scannedCount + Self.pageSize)
                resetWindow()
                restartRequired = true
                restoreDepth = depth
            }
            var boundary = replace ? nil : cursor
            var count = replace ? 0 : scannedCount
            var more = true
            var additions: [TransactionRow] = []
            var entities: [UUID: Transaction] = [:]
            for _ in 0..<Self.maxAutoPageAttempts {
                let page: [Transaction]
                if let fetchPage {
                    page = try await fetchPage(boundary, Self.pageSize, snapshot)
                } else {
                    page = try await fetchTransactions() // non-paged preview/test source
                }
                try checkCurrent()
                if fetchPage != nil {
                    guard page.count <= Self.pageSize else { throw PagingError.stalled }
                    for tx in page {
                        if let cursor = boundary, !cursor.includes(tx) { throw PagingError.stalled }
                        boundary = TransactionCursor(date: tx.date, createdAt: tx.createdAt, id: tx.id)
                    }
                }
                count += page.count
                progress += page.count
                more = fetchPage != nil && page.count == Self.pageSize
                let matches = try await Self.matchingPage(page, accounts: accounts, transfers: transferCategoryIds, filter: snapshot)
                try checkCurrent()
                for (row, tx) in matches {
                    guard entities[row.id] == nil, replace || loadedById[row.id] == nil else { throw PagingError.stalled }
                    additions.append(row)
                    entities[row.id] = tx
                }
                if !more || (!additions.isEmpty && count >= restoreDepth) { break }
            }

            let end = await readRevision()
            try checkCurrent()
            guard start == end else { return invalidate() }
            let commitStart = DispatchTime.now().uptimeNanoseconds
            if replace {
                rows = additions
                loadedById = entities
                sections = TransactionGrouping.sections(from: additions)
            } else {
                rows.append(contentsOf: additions)
                loadedById.merge(entities) { _, new in new }
                appendSections(for: additions)
            }
            revision = end
            cursor = boundary
            scannedCount = count
            hasMore = more
            if count >= restoreDepth || !more { restoreDepth = 0 }
            restartRequired = false
            paused = more && (additions.isEmpty || restoreDepth > 0 || progress >= Self.pageSize * Self.maxAutoPageAttempts)
            lastCommitNanoseconds = DispatchTime.now().uptimeNanoseconds - commitStart
            return paused ? .paused : (more ? .advanced : .exhausted)
        } catch {
            guard request == generation else { return .cancelled }
            if error is CancellationError || Task.isCancelled {
                paused = true
                return .cancelled
            }
            loadFailed = true
            return error is PagingError ? .stalled : .failed
        }
    }

    private enum PagingError: Error { case stalled }

    private func invalidate() -> TransactionPageOutcome {
        let depth = max(restoreDepth, scannedCount)
        resetWindow()
        restoreDepth = depth
        restartRequired = true
        loadFailed = true
        return .invalidated
    }

    /// A nonisolated async function runs on the generic executor (Swift 5.10).
    /// Only matching transactions survive the page, for selection, editing and undo.
    nonisolated private static func matchingPage(
        _ page: [Transaction], accounts: [Account], transfers: Set<UUID>, filter: TransactionListStoreFilter
    ) async throws -> [(TransactionRow, Transaction)] {
        try Task.checkCancellation()
        let mapped = makeRows(transactions: page, accounts: accounts, transferCategoryIds: transfers)
        return try zip(mapped, page).filter { row, tx in
            try Task.checkCancellation()
            return filter.matches(row, transaction: tx)
        }
    }

    /// Ordered pages can share only their boundary day. Never regroup the entire
    /// retained history when a new page arrives.
    private func appendSections(for additions: [TransactionRow]) {
        let next = TransactionGrouping.sections(from: additions)
        guard let first = next.first else { return }
        if sections.last?.id == first.id {
            sections[sections.count - 1].rows.append(contentsOf: first.rows)
            sections.append(contentsOf: next.dropFirst())
        } else {
            sections.append(contentsOf: next)
        }
    }

    /// The full transaction behind a row, for pushing the detail screen. `nil` if it has since
    /// disappeared (e.g. deleted on another surface) between load and tap. Synchronous fast path off
    /// the retained window; `resolveTransaction(id:)` is the paging-safe async resolver (PE-063).
    func transaction(id: UUID) -> Transaction? { loadedById[id] }

    /// PE-063: resolve a tapped row to its full entity. Prefers the retained window; on a miss (a row
    /// from a page that's no longer in memory) it does a single `fetch(id:)` so the list never has to
    /// retain every fetched `Transaction` just to satisfy a tap.
    func resolveTransaction(id: UUID) async -> Transaction? {
        if let tx = loadedById[id] { return tx }
        return try? await fetchOne(id)
    }

    /// J1-08 — resolve and refresh exactly one row after its detail editor saves, instead of `load()`
    /// collapsing the whole list back to page 1 (losing scroll position and every page loaded past it).
    /// A miss (row no longer exists) is a silent no-op — the row will simply stay as last known until the
    /// next full reload.
    func refreshRow(id: UUID) async {
        let request = generation
        guard let fetched = try? await fetchOne(id), request == generation, !Task.isCancelled,
              loadedById[id] != nil else { return }
        loadedById[id] = fetched
        refreshRow(for: fetched)
        reconcileEdits()
    }

    /// Bulk-recategorize the selected transactions to one category (or `nil` to clear). Unchanged rows
    /// and unknown ids are skipped so we don't write needlessly. This is the engine behind selection-
    /// mode "Set Category": selecting N and applying updates all N.
    ///
    /// PERF-22: write all changed rows in **one** store save when the repository can batch, instead of
    /// N per-row saves, and update the in-memory `loadedById` map locally afterwards rather than
    /// re-reading the whole table with `load()`. (Category changes don't affect ordering, so the
    /// existing row order stays valid; only the retained `Transaction` entities need refreshing.)
    ///
    /// NF-006 / J1-04: returns the **pre-edit snapshot** of the rows it actually changed (for the Undo
    /// toast + `restore(snapshot:deleted:)`) plus how many of the targeted rows failed to write — a per-row
    /// failure is now surfaced instead of the old try?-swallowed error silently applying the local
    /// (in-memory) change even when the store write never happened.
    @discardableResult
    func recategorize(ids: Set<UUID>, to categoryId: UUID?) async -> BatchOutcome<Transaction> {
        let before: [Transaction] = ids.compactMap { id in
            guard let transaction = loadedById[id], transaction.categoryId != categoryId else { return nil }
            return transaction
        }
        let changed: [Transaction] = before.map { transaction in
            var updated = transaction
            updated.categoryId = categoryId
            return updated
        }
        guard !changed.isEmpty else { return BatchOutcome(succeeded: [], failedCount: 0) }

        // Prefer a single batched save; fall back to per-row updates when the store can't batch.
        var succeeded: [Transaction] = []
        if let writtenIds = try? await applyBatchUpdate(changed) {
            let written = Set(writtenIds)
            for transaction in changed where written.contains(transaction.id) {
                loadedById[transaction.id] = transaction
                refreshRow(for: transaction)
                succeeded.append(transaction)
            }
        } else {
            for transaction in changed {
                do {
                    try await applyUpdate(transaction)
                    loadedById[transaction.id] = transaction
                    refreshRow(for: transaction)
                    succeeded.append(transaction)
                } catch {
                    continue   // J1-04: leave the failed row's in-memory state untouched (no phantom edit).
                }
            }
        }
        if !succeeded.isEmpty { reconcileEdits() }
        let succeededIds = Set(succeeded.map(\.id))
        let succeededBefore = before.filter { succeededIds.contains($0.id) }
        // FIX-4: feed the self-feeding learning loop from this bulk recategorize the same way
        // `TransactionDetailView.applyCategoryLearning` does for a single edit — ONE event per DISTINCT
        // merchant among the rows that actually changed category and were successfully written, not one
        // per transaction. This is the highest-signal correction event in the list UI (a user just told
        // us N transactions belong to category X) and previously never reached `LearnedRuleStore` at all.
        // Uncategorizing (`categoryId == nil`) teaches nothing — there is no category to learn.
        //
        // "Distinct merchant" is keyed by `RuleLearner`'s OWN fold (`MerchantNormalizer.fold(normalize(_:))`),
        // not raw string equality — see the matching comment in `ReviewQueueViewModel.correctAll`: two
        // differently-cased spellings of the same merchant fold to one internal tally key regardless of
        // how the caller dedupes, so deduping on the raw string would still double-count.
        if let categoryId {
            let normalizer = MerchantNormalizer()
            var seenMerchantKeys: Set<String> = []
            var correctedMerchants: [String] = []
            for original in succeededBefore {
                guard let merchant = original.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !merchant.isEmpty else { continue }
                let key = MerchantNormalizer.fold(normalizer.normalize(merchant, applying: resolver))
                guard !key.isEmpty, seenMerchantKeys.insert(key).inserted else { continue }
                correctedMerchants.append(merchant)
            }
            for merchant in correctedMerchants {
                recordLearnedCorrection(merchant, categoryId)
            }
        }
        return BatchOutcome(succeeded: succeededBefore, failedCount: changed.count - succeeded.count)
    }

    /// NF-004: soft-delete one transaction. Removes it from the in-memory rows and the store, and
    /// returns the full entity so the caller can stash it in the Recently-Deleted bin (and offer an
    /// Undo toast). Returns `nil` if the id isn't known. J1-04: now `throws` when the store write itself
    /// fails — the row is left in `rows`/`loadedById` untouched (no optimistic removal) so a failed
    /// delete never makes a still-stored transaction vanish from the list.
    @discardableResult
    func delete(id: UUID) async throws -> Transaction? {
        // UI1-07/PE-063: on a long ledger the row may still be on screen after its page was dropped from
        // the retained window. Fall back to a single `fetch(id:)` (like `resolveTransaction`) so any
        // visible row can actually be deleted instead of silently no-op'ing.
        let removed: Transaction?
        if let cached = loadedById[id] {
            removed = cached
        } else {
            removed = try await fetchOne(id)
        }
        guard let removed else { return nil }
        try await applyDelete(id)   // J1-04: propagates; caller keeps the row on failure.
        loadedById.removeValue(forKey: id)
        rows.removeAll { $0.id == id }
        reconcileEdits()
        return removed
    }

    /// J1-10: batch soft-delete — resolves every id to its full entity (retained window first, a single
    /// fetch on a miss), writes the removal in **one** store save when the repository can batch (falling
    /// back to per-id deletes otherwise), then removes every deleted row from `rows`/`loadedById` in a
    /// single Set-based pass instead of one `removeAll` per id. Returns the entities actually removed (for
    /// the Recently-Deleted bin, written in one batch by the caller) plus how many targets failed.
    @discardableResult
    func delete(ids: Set<UUID>) async -> BatchOutcome<Transaction> {
        var resolved: [Transaction] = []
        for id in ids {
            if let cached = loadedById[id] {
                resolved.append(cached)
            } else if let fetched = try? await fetchOne(id) {
                resolved.append(fetched)
            }
        }
        // UI1-29: an id that couldn't even be resolved (already gone from the store) is a failure too, not
        // a silent drop — it must still count toward `failedCount` so the caller's toast reflects the true
        // outcome instead of implying every selected row was removed.
        let unresolvedCount = ids.count - resolved.count
        guard !resolved.isEmpty else { return BatchOutcome(succeeded: [], failedCount: unresolvedCount) }
        let resolvedIds = Set(resolved.map(\.id))

        var removedIds: Set<UUID>
        if let batchDeleted = try? await applyBatchDelete(Array(resolvedIds)) {
            removedIds = Set(batchDeleted)
        } else {
            removedIds = []
            for id in resolvedIds {
                do {
                    try await applyDelete(id)
                    removedIds.insert(id)
                } catch {
                    continue
                }
            }
        }
        let removed = resolved.filter { removedIds.contains($0.id) }
        for id in removedIds { loadedById.removeValue(forKey: id) }
        rows.removeAll { removedIds.contains($0.id) }   // one Set-based removal pass, not per id
        if !removed.isEmpty { reconcileEdits() }
        return BatchOutcome(succeeded: removed, failedCount: (resolved.count - removed.count) + unresolvedCount)
    }

    /// NF-006 / NF-004: restore previously-deleted or pre-edit transactions back into the store and the
    /// list (re-inserting deleted ones; re-writing edited ones to their snapshot). J1-04: a snapshot entry
    /// whose write fails is skipped (not spliced back into `rows`/`loadedById`) instead of the old
    /// try?-swallowed error pretending the undo succeeded; returns how many entries failed so the caller
    /// can surface a failure toast.
    @discardableResult
    func restore(snapshot: [Transaction], deleted: Bool) async -> Int {
        var failedCount = 0
        for tx in snapshot {
            do {
                if deleted {
                    // Re-insert the row that was soft-deleted, then splice it back in date order.
                    try await applyInsert(tx)
                } else {
                    try await applyUpdate(tx)
                }
                let inWindow = cursor?.includes(tx) != true || !hasMore
                if loadedById[tx.id] != nil {
                    refreshRow(for: tx)
                } else if inWindow {
                    rows.append(contentsOf: Self.makeRows(transactions: [tx], accounts: accounts, transferCategoryIds: transferCategoryIds))
                }
                if inWindow { loadedById[tx.id] = tx }
            } catch {
                failedCount += 1   // J1-04: leave this entry's prior (post-mutation) state as-is.
            }
        }
        if failedCount < snapshot.count {
            rows.sort { ($0.date, $0.createdAt, $0.id) > ($1.date, $1.createdAt, $1.id) }
            reconcileEdits()
        }
        return failedCount
    }

    /// A write may remove the last visible match. Keep the independent scan boundary
    /// and the continuation, and never interpret a filtered-out edit as a deletion.
    private func reconcileEdits() {
        objectWillChange.send()
        cancelPaging()
        rows.removeAll { !filter.matches($0, transaction: loadedById[$0.id]) }
        let retained = Set(rows.map(\.id))
        loadedById = loadedById.filter { retained.contains($0.key) }
        sections = TransactionGrouping.sections(from: rows)
        if rows.isEmpty && hasMore { paused = true }
    }

    /// Re-derive a single row in place after its backing transaction changed, so the list reflects the
    /// new category/note without a full reload (keeps quick-tag and bulk edits snappy).
    private func refreshRow(for transaction: Transaction) {
        guard let index = rows.firstIndex(where: { $0.id == transaction.id }),
              let fresh = Self.makeRows(transactions: [transaction], accounts: accounts, transferCategoryIds: transferCategoryIds).first else { return }
        rows[index] = fresh
    }

    /// One shared, locale-bound date formatter reused for every row's `dateText` (PERF-06). Resolving
    /// a `Date.FormatStyle` is expensive; doing it once here keeps it out of the per-cell row body.
    nonisolated private static let rowDateStyle = Date.FormatStyle(date: .abbreviated, time: .omitted)

    /// Keyset paging cut (PE-061): from an already newest-first list, return up to `limit` rows strictly
    /// after `cursor`. J1-02: tie-break on `(date, createdAt, id)` — matching the store's `date desc,
    /// createdAt desc` sort — so a run of same-date rows (CSV/SMS imports with a date-only timestamp)
    /// pages deterministically instead of a same-date row being duplicated or silently skipped when the
    /// old id-only tie-break disagreed with the store's actual order. A `nil` cursor returns the first
    /// `limit`. Pure + deterministic so it's unit-testable; this remains the in-memory fallback used when
    /// no store-side pager is wired (previews/legacy callers) — the app path pushes the cursor into the
    /// store instead (`TransactionStore`/`TransactionQuery.cursor`).
    nonisolated static func page(
        from sorted: [Transaction],
        after cursor: TransactionCursor?,
        limit: Int
    ) -> [Transaction] {
        guard let cursor else { return Array(sorted.prefix(limit)) }
        let tail = sorted.drop { !cursor.includes($0) }
        return Array(tail.prefix(limit))
    }

    /// Pure mapping: rows arrive already newest-first from the store (date desc, createdAt desc — see
    /// `TransactionStore.fetch(query:)`, PERF-11), so this no longer re-sorts; it just resolves the
    /// merchant fallback, bank, and a pre-rendered `dateText` (PERF-06).
    nonisolated static func makeRows(
        transactions: [Transaction],
        accounts: [Account],
        calendar: CalendarPreference = FeatureFlags.persistedCalendar(),   // S14-4 display calendar
        transferCategoryIds: Set<UUID> = []   // B1/F4 — ids of categories whose direction is .transfer
    ) -> [TransactionRow] {
        let accountsById = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // PERF-06: build the one styled formatter for this batch (once), then reuse it per row.
        let dateStyle = DisplayDate.style(rowDateStyle, preference: calendar)
        return transactions.map { tx in
            let merchant = tx.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return TransactionRow(
                id: tx.id,
                merchant: (merchant?.isEmpty == false ? merchant! : unknownMerchant),
                bankName: resolvedBankName(for: accountsById[tx.accountId]),
                amount: tx.amount,
                date: tx.date,
                createdAt: tx.createdAt,
                direction: tx.direction,
                confidenceLevel: tx.confidence.level,
                status: tx.status,
                hasUnconfirmedAttemptAmount: tx.hasUnconfirmedAttemptAmount,
                dateText: tx.date.formatted(dateStyle),
                accountId: tx.accountId,
                categoryId: tx.categoryId,
                note: tx.note,
                isTransfer: tx.linkedTransferId != nil || (tx.categoryId.map { transferCategoryIds.contains($0) } ?? false)
            )
        }
    }
}

// MARK: - Recently-Deleted bin (NF-004)

/// One soft-deleted transaction held in the on-device Recently-Deleted bin. Stores the full
/// `Transaction` so a restore re-inserts it byte-for-byte, plus the moment it was binned so entries
/// auto-expire after the retention window. Offline-first: a binned tombstone never re-syncs (it only
/// re-enters the ledger if the user explicitly restores it).
struct DeletedTransaction: Codable, Identifiable, Equatable, Sendable {
    var id: UUID { transaction.id }
    let transaction: Transaction
    let deletedAt: Date
}

/// Persists soft-deleted transactions **on device only** (UserDefaults, JSON), mirroring
/// `SmartFilterStore`. Entries older than `retention` are pruned on every load/access so the bin is a
/// rolling 30-day window. No network, no AI — purely local recovery (NF-004).
@MainActor
final class RecentlyDeletedStore: ObservableObject {

    @Published private(set) var entries: [DeletedTransaction] = []

    private let defaults: UserDefaults
    /// 30-day on-device retention, matching the item spec.
    private let retention: TimeInterval
    nonisolated static let storageKey = "ghawazi.recentlyDeletedTransactions"

    init(defaults: UserDefaults = .standard, retention: TimeInterval = 30 * 24 * 60 * 60) {
        self.defaults = defaults
        self.retention = retention
        self.entries = Self.pruned(Self.load(defaults: defaults), retention: retention, now: Date())
        persist()
    }

    /// Move a deleted transaction into the bin (newest first).
    ///
    /// J1-06: the raw source text is stripped before it ever reaches this bin. `RawMessageView` calls the
    /// raw message "the single most sensitive string in the app" (account tail, amount, balance) and
    /// concealed it behind a fresh biometric reveal; this bin, by contrast, is a **plaintext, unencrypted,
    /// non-biometric-gated** `UserDefaults` entry that survives up to 30 days. Persisting the stripped copy
    /// here also makes a bin restore purge-sticky by construction — it physically cannot resurrect a raw
    /// source the store already purged, since the bin never held it in the first place. The live, in-session
    /// 5-second Undo toast (a separate, ephemeral `@State` snapshot, not this persisted bin) is what actually
    /// restores the just-deleted row's raw text within its short window, which is the expected "undo my last
    /// action" behavior rather than a privacy-purge bypass.
    func add(_ transaction: Transaction, now: Date = Date()) {
        add([transaction], now: now)
    }

    /// J1-10 — batch variant: strips every entry's raw message the same way, then re-encodes and persists
    /// the whole bin **once** instead of once per transaction (a batch delete of N rows previously meant N
    /// full JSON re-encodes of the bin).
    func add(_ transactions: [Transaction], now: Date = Date()) {
        guard !transactions.isEmpty else { return }
        let ids = Set(transactions.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        let stripped = transactions.map { tx -> DeletedTransaction in
            var copy = tx
            copy.rawMessage = nil
            return DeletedTransaction(transaction: copy, deletedAt: now)
        }
        entries.insert(contentsOf: stripped, at: 0)
        entries = Self.pruned(entries, retention: retention, now: now)
        persist()
    }

    /// Remove an entry from the bin (after a restore re-inserts it, or on permanent purge).
    func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        persist()
    }

    /// Drop everything (empty-the-bin action).
    func clear() {
        entries.removeAll()
        persist()
    }

    /// Entries still within the retention window, newest first.
    nonisolated static func pruned(
        _ entries: [DeletedTransaction],
        retention: TimeInterval,
        now: Date
    ) -> [DeletedTransaction] {
        entries
            .filter { now.timeIntervalSince($0.deletedAt) < retention }
            .sorted { $0.deletedAt > $1.deletedAt }
    }

    private func persist() {
        DefaultsJSON.persist(entries, forKey: Self.storageKey, in: defaults)
    }

    nonisolated static func load(defaults: UserDefaults = .standard) -> [DeletedTransaction] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([DeletedTransaction].self, from: data) else {
            return []
        }
        return decoded
    }
}

// MARK: - Undo toast (NF-006)

/// A transient, in-session "undo" prompt. Holds the pre-edit/pre-delete snapshot so a mis-applied bulk
/// recategorize or an accidental delete is reversible with one tap. Pure value type so it's trivially
/// testable; the view shows it as a bottom snackbar that auto-dismisses.
struct UndoAction: Identifiable, Equatable {
    let id = UUID()
    /// Localized message, e.g. "Deleted 1 transaction" / "Recategorized 3 transactions".
    let message: String
    /// The transactions to restore when the user taps Undo (their pre-change state).
    let snapshot: [Transaction]
    var deleted = false

    static func == (lhs: UndoAction, rhs: UndoAction) -> Bool { lhs.id == rhs.id }
}

/// A compact bottom snackbar with an Undo button. Flat, brand-restrained (no gradient/glow), auto-
/// dismissing after a few seconds. Shown over the list when an edit/delete just happened (NF-006).
struct UndoToast: View {
    let action: UndoAction
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: ThemeTokens.spaceMD) {
            Text(action.message)
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textPrimary)
                .lineLimit(1)
            Spacer(minLength: ThemeTokens.spaceSM)
            Button(String(localized: "Undo"), action: onUndo)
                .font(ThemeTokens.fontFootnote.weight(.semibold))
                .foregroundStyle(ThemeTokens.brand)
        }
        .padding(.horizontal, ThemeTokens.spaceMD)
        .padding(.vertical, ThemeTokens.spaceSM + ThemeTokens.spaceXS)
        .background(
            RoundedRectangle(cornerRadius: ThemeTokens.cornerMD, style: .continuous)
                .fill(ThemeTokens.surface)
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        )
        .padding(.horizontal, ThemeTokens.spaceMD)
        .accessibilityElement(children: .combine)
    }
}

/// J1-04 — a compact bottom snackbar reporting a mutation the store actually rejected. Distinct from
/// `UndoToast` (which only ever appears after a successful write): there is nothing to undo here, just a
/// calm acknowledgement that something didn't save, tinted with the warning color instead of the brand.
struct FailureToast: View {
    let message: String

    var body: some View {
        HStack(spacing: ThemeTokens.spaceMD) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ThemeTokens.semanticWarning)
            Text(message)
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textPrimary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, ThemeTokens.spaceMD)
        .padding(.vertical, ThemeTokens.spaceSM + ThemeTokens.spaceXS)
        .background(
            RoundedRectangle(cornerRadius: ThemeTokens.cornerMD, style: .continuous)
                .fill(ThemeTokens.surface)
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        )
        .padding(.horizontal, ThemeTokens.spaceMD)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - List grouping (NF-016)

/// One day/month section in the grouped list (NF-016). The header label is pre-rendered under the
/// persisted display calendar so the body never resolves a formatter per section.
struct TransactionSection: Identifiable, Equatable {
    let id: String          // a stable day-key, e.g. "2026-06-22"
    let title: String       // calendar-aware header, e.g. "Today" / "22 Jun 2026" / Hijri equivalent
    var rows: [TransactionRow]
}

enum TransactionGrouping {
    /// PERF-084: the day-bucket key formatter is fixed (`.withFullDate`); build it once instead of on every
    /// `sections()` call (which runs per body pass on a scrolling list).
    private static let dayKeyFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate]
        return f
    }()

    /// PERF-085: the bucketing calendar is fixed (Gregorian, pinned to the report zone so day sections
    /// agree with Home/Reports — UI1-01/ACC-22); build and configure it once instead of allocating it on
    /// every `sections()` call (which runs per body pass on a scrolling list). `Calendar` is a value type,
    /// so handing out this constant is safe.
    private static let bucketCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ReportingService.reportCalendar.timeZone
        return cal
    }()


    /// Group already newest-first rows into day sections, preserving order (NF-016). Calendar-aware:
    /// the section header is rendered through `DisplayDate` so Hijri/RTL users see headers in their
    /// chosen calendar, while bucketing keys stay on the Gregorian start-of-day so totals/order are
    /// unaffected (display-only, per the `DisplayDate` contract).
    static func sections(
        from rows: [TransactionRow],
        calendar: CalendarPreference = FeatureFlags.persistedCalendar(),
        referenceDate: Date = Date(),
        locale: Locale = .current
    ) -> [TransactionSection] {
        // Bucketing stays on a fixed Gregorian calendar so "which day" is stable regardless of the
        // display preference; only the rendered header switches calendar systems. UI1-01/ACC-22: pin the
        // day boundary to the report calendar's zone (Asia/Muscat) so a travelling device's day sections
        // agree with Home's "Spent today" and Reports (which bucket in that same zone).
        let bucketCalendar = Self.bucketCalendar   // PERF-085: cached static, not allocated per body pass
        let headerStyle = DisplayDate.style(
            Date.FormatStyle(date: .abbreviated, time: .omitted),
            preference: calendar,
            locale: locale,
            timeZone: bucketCalendar.timeZone
        )
        let keyFormatter = Self.dayKeyFormatter   // PERF-084: cached static, not allocated per body pass

        var order: [Date] = []
        var grouped: [Date: [TransactionRow]] = [:]
        for row in rows {
            let day = bucketCalendar.startOfDay(for: row.date)
            if grouped[day] == nil { order.append(day); grouped[day] = [] }
            grouped[day]?.append(row)
        }

        let today = bucketCalendar.startOfDay(for: referenceDate)
        let yesterday = bucketCalendar.date(byAdding: .day, value: -1, to: today)

        return order.compactMap { day in
            guard let sectionRows = grouped[day] else { return nil }
            let key = keyFormatter.string(from: day)
            let title: String
            if bucketCalendar.isDate(day, inSameDayAs: today) {
                title = String(localized: "Today")
            } else if let yesterday, bucketCalendar.isDate(day, inSameDayAs: yesterday) {
                title = String(localized: "Yesterday")
            } else {
                title = day.formatted(headerStyle)
            }
            return TransactionSection(id: key, title: title, rows: sectionRows)
        }
    }
}

/// Tab-level screen showing stored transactions in a clean, premium list (light + dark).
///
/// Tapping any row pushes the detail/edit screen; the `repository` + `accounts` are held here (not
/// just inside the view model) because the detail screen needs them to load, edit, and save. An
/// edit's `onSaved` reloads the list so the change reflects immediately.
struct TransactionListView: View {
    @StateObject private var viewModel: TransactionListViewModel
    @StateObject private var deletedBin = RecentlyDeletedStore()
    private let repository: any TransactionRepository
    private let accounts: [Account]
    private let categories: [Category]
    /// J1-05 — threaded down into `TransactionDetailView` (mirroring how `repository`/`accounts`/
    /// `categories` are threaded rather than read from an environment object; see `RawMessageView`'s
    /// same explicit-dependency pattern). Defaulted so existing call sites compile unchanged; a caller
    /// that wants the app-wide instance (sharing its telemetry + "reported" state) passes
    /// `AppEnvironment.parseFeedback` explicitly.
    private let parseFeedback: ParseFeedbackService

    /// Honor Reduce Motion: the undo toast still appears/disappears and selection mode still toggles —
    /// just without the slide/fade motion when the setting is on.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Selection-mode state. `editMode` is owned here (injected into the environment) rather than left
    /// to `EditButton`, so the bottom action bar can react to it reliably.
    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<UUID>()
    @State private var showingBulkCategoryPicker = false
    @State private var showingManualEntry = false
    // U-04: the "+" toolbar action is now a two-option menu (Enter manually / Paste a bank message) so the
    // free tier's core capture path isn't buried behind Home → Tools → More tools.
    @State private var showingPasteMessage = false

    // NF-001: offline search over the bounded candidate pages.
    @State private var searchText = ""
    // NF-002: active built-in/per-account filter chips.
    @State private var activeChips = Set<TransactionListChip>()
    // NF-003: which uncategorized row is being quick-tagged (its CategoryPicker is presented).
    @State private var quickTagRowId: UUID?
    // NF-006: the current undo toast (nil = hidden), and its auto-dismiss task.
    @State private var undo: UndoAction?
    @State private var undoDismissTask: Task<Void, Never>?
    // J1-04: a distinct, non-undoable failure toast (mutation write actually failed), separate from `undo`.
    @State private var failureToast: String?
    @State private var failureDismissTask: Task<Void, Never>?
    // T3: the navigation path the UIKit table pushes onto on a row tap (replaces the row NavigationLink,
    // which the table doesn't use). Resolved by `.navigationDestination(for: UUID.self)`.
    @State private var navPath: [UUID] = []
    @Binding private var initialTransactionID: UUID?
    // T5: the advanced filter (sheet) applied on top of search + chips, and the sheet's presentation.
    @State private var listFilter: TransactionListFilter
    @State private var showingFilterSheet = false
    // T5: batch actions over the current selection.
    @State private var exportPayload: ExportPayload?
    @State private var showingDeleteConfirm = false

    private let categoriesById: [UUID: Category]

    /// The currency used for the filter sheet's amount bounds — the accounts' most common currency,
    /// defaulting to OMR. Cross-currency amount comparison is meaningless, so one currency is chosen.
    /// ease-20: pick the actually-most-common account currency (not just `accounts.first`) so the Min/Max
    /// amount filter isn't silently interpreted in a rarely-used foreign currency; the sheet header
    /// surfaces the chosen code so it's never ambiguous.
    /// PERF-109: `accounts` is immutable, so compute the frequency map once at init rather than rebuilding
    /// it on every `body` evaluation.
    private let filterCurrency: Currency

    init(repository: any TransactionRepository, accounts: [Account], categories: [Category] = [],
         initialFilter: TransactionListFilter = TransactionListFilter(),
         initialTransactionID: Binding<UUID?> = .constant(nil),
         parseFeedback: ParseFeedbackService = ParseFeedbackService(telemetry: Telemetry())) {
        // B1/F4: derive the transfer-category ids once so the VM can stamp `isTransfer` onto each row.
        let transferIds = Set(categories.filter { $0.direction == .transfer }.map(\.id))
        _viewModel = StateObject(wrappedValue: TransactionListViewModel(repository: repository, accounts: accounts, transferCategoryIds: transferIds))
        self.repository = repository
        self.accounts = accounts
        self.categories = categories
        self.categoriesById = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        self.filterCurrency = Self.mostCommonCurrency(in: accounts)
        self.parseFeedback = parseFeedback
        _listFilter = State(initialValue: initialFilter)
        _initialTransactionID = initialTransactionID
    }

    /// Seam for previews/tests that inject a pre-configured view model; still needs the repository +
    /// accounts (and categories) so row taps can push a working detail screen.
    init(viewModel: TransactionListViewModel, repository: any TransactionRepository, accounts: [Account], categories: [Category] = [],
         parseFeedback: ParseFeedbackService = ParseFeedbackService(telemetry: Telemetry())) {
        _viewModel = StateObject(wrappedValue: viewModel)
        _initialTransactionID = .constant(nil)
        self.repository = repository
        self.accounts = accounts
        self.categories = categories
        self.categoriesById = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { f, _ in f })
        self.filterCurrency = Self.mostCommonCurrency(in: accounts)
        self.parseFeedback = parseFeedback
        _listFilter = State(initialValue: TransactionListFilter())
    }

    private var isEditing: Bool { editMode.isEditing }

    /// The most common account currency (ties break on currency code for determinism), defaulting to OMR.
    private static func mostCommonCurrency(in accounts: [Account]) -> Currency {
        var counts: [Currency: Int] = [:]
        for account in accounts { counts[account.currency, default: 0] += 1 }
        // Most frequent wins; ties break on currency code for determinism.
        return counts.max { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key.code > rhs.key.code
        }?.key ?? .omr
    }

    private var storeFilter: TransactionListStoreFilter {
        TransactionListStoreFilter(searchText: searchText, chips: activeChips, advanced: listFilter)
    }

    private var visibleRows: [TransactionRow] { viewModel.filter == storeFilter ? viewModel.rows : [] }

    static func filtered(
        _ rows: [TransactionRow],
        searchText: String,
        chips: Set<TransactionListChip>
    ) -> [TransactionRow] {
        let filter = TransactionListStoreFilter(searchText: searchText, chips: chips)
        return rows.filter { filter.matches($0) }
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            ZStack(alignment: .bottom) {
                content
                if let undo {
                    UndoToast(action: undo) { Task { await performUndo(undo) } }
                        .padding(.bottom, ThemeTokens.spaceMD)
                        // Reduce Motion: drop the upward slide, keep a plain fade so the toast still
                        // appears/disappears without sliding.
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                } else if let failureToast {
                    // J1-04: a failed mutation gets its own (non-undoable) toast, shown only when the Undo
                    // toast isn't already occupying the same slot.
                    FailureToast(message: failureToast)
                        .padding(.bottom, ThemeTokens.spaceMD)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .background(ThemeTokens.backgroundPrimary.ignoresSafeArea())
            .navigationTitle("Transactions")
            .navigationDestination(for: UUID.self) { id in
                detailDestination(for: id)
            }
            // NF-001: inline search; folded, client-side so it works offline.
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search transactions"))
            .toolbar { toolbarContent }
            .sheet(isPresented: $showingBulkCategoryPicker) {
                // selectedId is nil: a bulk apply sets one category onto a mixed selection.
                CategoryPickerView(categories: categories, selectedId: nil, onSelect: applyBulkCategory)
            }
            // NF-003: per-row quick-tag picker.
            .sheet(item: quickTagBinding) { target in
                CategoryPickerView(categories: categories, selectedId: target.categoryId) { picked in
                    applyQuickTag(rowId: target.id, categoryId: picked)
                }
            }
            .sheet(isPresented: $showingManualEntry) {
                ManualEntryView(repository: repository, accounts: accounts, categories: categories) { _ in
                    Task { await viewModel.load(storeFilter: viewModel.filter) }
                }
            }
            // U-04: "Paste a bank message" — the same free, offline, deterministic capture path as
            // Home → Tools → More tools, now reachable directly from the Transactions "+" menu and the
            // zero-data empty state.
            .sheet(isPresented: $showingPasteMessage) {
                PasteMessageView {
                    Task { await viewModel.load(storeFilter: viewModel.filter) }
                }
            }
            // T5: advanced filter sheet (amount/type/category/date/confidence).
            .sheet(isPresented: $showingFilterSheet) {
                TransactionFilterSheet(filter: $listFilter, chips: $activeChips, accounts: accounts,
                                       categories: categories, amountCurrency: filterCurrency)
            }
            // T5: share the current selection as CSV.
            .sheet(item: $exportPayload) { payload in
                TransactionExportSheet(payload: payload)
            }
            // T5: confirm a batch delete of the selection.
            .confirmationDialog(
                String(localized: "Delete selected transactions?"),
                isPresented: $showingDeleteConfirm, titleVisibility: .visible
            ) {
                Button(String(localized: "Delete"), role: .destructive) { deleteSelected() }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: {
                Text("This moves them to Recently Deleted. You can undo right after.")
            }
            .onChange(of: initialTransactionID, initial: true) { _, id in
                if let id {
                    initialTransactionID = nil
                    navPath = [id]
                }
            }
            .task(id: storeFilter) {
                await viewModel.open(storeFilter)
            }
            .onDisappear { viewModel.cancelPaging() }
            .refreshable { _ = await viewModel.refresh() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.filter != storeFilter || (!viewModel.hasLoaded && !viewModel.isPaging) {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.loadFailed && viewModel.rows.isEmpty {
            loadFailedState
        } else if !storeFilter.isActive && viewModel.rows.isEmpty && !viewModel.hasMore
                    && !viewModel.isPaging && !viewModel.paused {
            ContentUnavailableView {
                Label("No transactions yet", systemImage: "list.bullet.rectangle")
            } description: {
                Text("Imported and manually added transactions appear here.")
            } actions: {
                if !accounts.isEmpty {
                    Button("Add manually") { showingManualEntry = true }
                    Button(String(localized: "list.empty.pasteMessage", defaultValue: "Paste a bank message")) {
                        showingPasteMessage = true
                    }
                }
            }
        } else {
            VStack(spacing: 0) {
                filterChipBar
                listBody
            }
        }
    }

    private var pagingControls: some View {
        VStack(spacing: ThemeTokens.spaceXS) {
            if viewModel.isPaging {
                ProgressView(String(localized: "list.paging.progress", defaultValue: "Checking transactions…"),
                             value: Double(viewModel.progress),
                             total: Double(TransactionListViewModel.pageSize * TransactionListViewModel.maxAutoPageAttempts))
                    .accessibilityIdentifier("transactions.progress")
                Button("Cancel") { viewModel.cancelPaging() }
                    .accessibilityIdentifier("transactions.cancel")
            } else if viewModel.loadFailed {
                Text(String(localized: "list.loadFailed.title", defaultValue: "Couldn't load transactions"))
                Button(String(localized: "list.loadFailed.retry", defaultValue: "Try Again")) {
                    Task { await viewModel.retry() }
                }
                .accessibilityIdentifier("transactions.retry")
            } else {
                Text(String(localized: "list.paging.partial", defaultValue: "More transactions remain to be checked."))
                Button(String(localized: "list.paging.continue", defaultValue: "Continue checking")) {
                    Task { await viewModel.retry() }
                }
                .accessibilityIdentifier("transactions.continue")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .multilineTextAlignment(.center)
        .padding(ThemeTokens.spaceMD)
    }

    /// J1-04 — retryable read-failure state, shown instead of the empty-ledger illustration when the most
    /// recent `load()` actually threw.
    private var loadFailedState: some View {
        ContentUnavailableView {
            Label(String(localized: "list.loadFailed.title", defaultValue: "Couldn't load transactions"), systemImage: "exclamationmark.triangle")
        } description: {
            Text(String(localized: "list.loadFailed.message", defaultValue: "Something went wrong reading your transactions."))
        } actions: {
            Button(String(localized: "list.loadFailed.retry", defaultValue: "Try Again")) {
                Task { await viewModel.retry() }
            }
            .accessibilityIdentifier("transactions.retry")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var listBody: some View {
        let rows = visibleRows
        if rows.isEmpty {
            if viewModel.isPaging || viewModel.paused || viewModel.hasMore {
                pagingControls.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                searchFilterEmptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            // T3: a UIKit-backed table (SelectableTransactionTable) so a row tap navigates in view mode while
            // Select mode gets the system finger-drag / two-finger multi-select gesture — both, which a SwiftUI
            // `List` can't give together here. The cells host the same SwiftUI `TransactionRowView`.
            SelectableTransactionTable(
                sections: viewModel.sections,
                selection: $selection,
                isEditing: isEditing,
                categoriesById: categoriesById,
                lastRowId: rows.last?.id,
                onTapRow: { navPath.append($0) },
                onQuickTag: { quickTagRowId = $0 },
                onDelete: { id in Task { await softDelete(rowId: id) } },
                onReachEnd: {
                    guard viewModel.hasMore, !viewModel.isPaging, !viewModel.paused, !viewModel.loadFailed,
                          viewModel.filter == storeFilter else { return }
                    Task {
                        guard viewModel.filter == storeFilter, !viewModel.paused, !viewModel.loadFailed else { return }
                        await viewModel.loadNextPage()
                    }
                }
            )
            .accessibilityIdentifier("transactions.table")
            if viewModel.isPaging || viewModel.paused || viewModel.loadFailed {
                pagingControls
            } else if storeFilter.isActive && viewModel.hasMore {
                // A refresh can keep the same last cell on screen. UIKit need not
                // send another willDisplay, so the explicit action stays reachable.
                Button(String(localized: "list.paging.continue", defaultValue: "Continue checking")) {
                    Task { await viewModel.loadNextPage() }
                }
                .frame(minHeight: 44)
                .accessibilityIdentifier("transactions.continue")
            }
        }
    }

    /// R3 — empty state shown when a search or filter excludes every row, even though the store itself has
    /// transactions (the truly-empty store is handled in `content`). Distinguishes the search case (echo the
    /// query) from the chip/advanced-filter case (reuses the existing "match this filter" copy).
    @ViewBuilder
    private var searchFilterEmptyState: some View {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespaces)
        if !trimmedQuery.isEmpty {
            ContentUnavailableView {
                Label("No results", systemImage: "magnifyingglass")
            } description: {
                Text("No transactions match «\(trimmedQuery)».")
            }
        } else {
            ContentUnavailableView {
                Label("No results", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("No transactions match this filter.")
            }
        }
    }

    private var hasFilters: Bool { !activeChips.isEmpty || listFilter.isActive }

    /// Only applied criteria occupy space above the ledger. Search owns its own clear button.
    @ViewBuilder private var filterChipBar: some View {
        if !isEditing && hasFilters {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: ThemeTokens.spaceSM) {
                    ForEach(TransactionListChip.quickChoices, id: \.self) { chip in
                        if activeChips.contains(chip) {
                            removalButton(String(localized: chip.titleKey)) { activeChips.remove(chip) }
                        }
                    }
                    ForEach(accounts) { account in
                        if activeChips.contains(.account(account.id)) {
                            removalButton(account.displayNameWithReference) { activeChips.remove(.account(account.id)) }
                        }
                    }
                    advancedFilterButtons
                }
                .padding(.horizontal, ThemeTokens.spaceMD)
            }
        }
    }

    @ViewBuilder private var advancedFilterButtons: some View {
        if let direction = listFilter.direction {
            removalButton(MoneyDirectionStatus(direction: direction).label) { listFilter.direction = nil }
        }
        if let id = listFilter.categoryId {
            removalButton(categoriesById[id]?.localizedName() ?? String(localized: "Category")) {
                listFilter.categoryId = nil
            }
        }
        if listFilter.minAmountMinor != nil || listFilter.maxAmountMinor != nil {
            removalButton(String(localized: "Amount")) {
                listFilter.minAmountMinor = nil
                listFilter.maxAmountMinor = nil
                listFilter.amountCurrency = nil
            }
        }
        if listFilter.startDate != nil || listFilter.endDate != nil {
            let today = TransactionListFilter.today()
            let isToday = listFilter.startDate == today.startDate && listFilter.endDate == today.endDate
            removalButton(isToday ? String(localized: "Today") : String(localized: "Date range")) {
                listFilter.startDate = nil
                listFilter.endDate = nil
            }
        }
        if let confidence = listFilter.maxConfidence {
            removalButton(confidence == .low
                ? String(localized: "list.filters.lowOnly", defaultValue: "Low confidence only")
                : String(localized: "Confidence")) { listFilter.maxConfidence = nil }
        }
    }

    private func removalButton(_ label: String, clear: @escaping () -> Void) -> some View {
        Button(action: clear) {
            HStack(spacing: ThemeTokens.spaceXS) {
                Text(label)
                Image(systemName: "xmark").accessibilityHidden(true)
            }
            .font(ThemeTokens.fontSubheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, ThemeTokens.spaceSM)
            .foregroundStyle(ThemeTokens.brand)
            .background(ThemeTokens.brand.opacity(0.12), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(String(localized: "Clear")), \(label)"))
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if !isEditing {
            ToolbarItem(placement: .topBarLeading) {
                Button { Task { await viewModel.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel(String(localized: "list.paging.refresh", defaultValue: "Refresh transactions"))
                .accessibilityIdentifier("transactions.refresh")
                .disabled(viewModel.isPaging)
            }
        }
        if isEditing || !visibleRows.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
                Button(isEditing ? "Done" : "Select") {
                    withMotion(reduceMotion: reduceMotion, .default) {
                        if isEditing {
                            editMode = .inactive
                            selection.removeAll()
                        } else {
                            editMode = .active
                        }
                    }
                }
            }
        }
        if !isEditing && (!visibleRows.isEmpty || storeFilter.isActive) {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingFilterSheet = true } label: {
                    Image(systemName: hasFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .accessibilityLabel("Filter transactions")
                .accessibilityAddTraits(hasFilters ? .isSelected : [])
            }
        }
        if !accounts.isEmpty && !isEditing {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showingManualEntry = true } label: {
                        Label(String(localized: "list.add.manual", defaultValue: "Enter manually"), systemImage: "square.and.pencil")
                    }
                    Button { showingPasteMessage = true } label: {
                        Label(String(localized: "list.add.pasteMessage", defaultValue: "Paste a bank message"), systemImage: "doc.on.clipboard")
                    }
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(ThemeTokens.brand)
                }
                .accessibilityLabel("Add transaction")
            }
        }
        // T3: batch actions live in the TOP bar — a NavigationStack's `.bottomBar` is hidden behind the
        // TabView's tab bar, so the bottom placement never showed. Select-All on the leading edge; the
        // Set Category / Export / Delete menu on the trailing edge (next to Done).
        if isEditing {
            ToolbarItem(placement: .topBarLeading) {
                Button(selection.count == visibleRows.count && !visibleRows.isEmpty ? "Deselect All" : "Select All",
                       action: toggleSelectAll)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Set Category") { showingBulkCategoryPicker = true }
                    Button("Export") { exportSelected() }
                    Button("Delete", role: .destructive) { showingDeleteConfirm = true }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .disabled(selection.isEmpty)
                .accessibilityLabel("Bulk actions")
            }
        }
    }

    private func toggleSelectAll() {
        // T5: "Select All" honors the active filter — it selects exactly the visible (filtered) rows.
        let visibleIds = Set(visibleRows.map(\.id))
        if selection == visibleIds {
            selection.removeAll()
        } else {
            selection = visibleIds
        }
    }

    /// T5 — the selected ids that are still visible under the active search/filter. Batch actions clamp to
    /// this so a row hidden after selection (e.g. the user narrowed the search) is never silently
    /// exported or deleted.
    private var actionableSelection: Set<UUID> {
        selection.intersection(Set(visibleRows.map(\.id)))
    }

    /// T5 — resolve the selected transactions and present them as shareable CSV. Fetches the full rows
    /// (the list holds lightweight `TransactionRow`s) and reuses the round-trippable CSV exporter.
    private func exportSelected() {
        let ids = actionableSelection
        guard !ids.isEmpty else { return }
        Task { @MainActor in
            // perf-7: resolve only the selected ids (retained window first, single fetch on a miss)
            // instead of loading the whole transaction table and filtering it client-side.
            var picked: [Transaction] = []
            for id in ids {
                if let tx = await viewModel.resolveTransaction(id: id) { picked.append(tx) }
            }
            guard !picked.isEmpty else { return }
            do {
                let csv = try CSVImporter().exportText(picked, format: .csv)
                exportPayload = ExportPayload(csv: csv, count: picked.count)
            } catch { presentFailure(error.localizedDescription) }
        }
    }

    /// J1-06 — true while the injected repository is the isolated decoy/duress scope. Detected structurally
    /// (rather than via a threaded flag another owner would need to wire) so the Recently-Deleted bin can
    /// never be skipped by omission: a decoy session must not write anything into the real, on-device
    /// `UserDefaults` bin that survives after the decoy is dismissed.
    private var isDecoyScope: Bool {
        repository is DecoyTransactionRepository
    }

    /// T5/J1-10 — soft-delete every selected transaction in one batched store write (via
    /// `TransactionListViewModel.delete(ids:)`), one Set-based row removal, and one Recently-Deleted bin
    /// write — instead of a per-row fetch+delete+save and a bin re-encode per row. Offers one Undo for the
    /// whole batch; a partial failure still surfaces (J1-04) instead of silently pretending every row went.
    private func deleteSelected() {
        let ids = actionableSelection
        guard !ids.isEmpty else { return }
        Task { @MainActor in
            let outcome = await viewModel.delete(ids: ids)
            if !isDecoyScope, !outcome.succeeded.isEmpty {
                deletedBin.add(outcome.succeeded)   // J1-10: one bin write for the whole batch.
            }
            selection.removeAll()
            editMode = .inactive
            if !outcome.succeeded.isEmpty {
                // J1-12: plural-aware toast — "Deleted %lld transactions" / "Deleted %lld, skipped %lld
                // transactions" via named stringsdict keys (reported at the end of this pass).
                let message = outcome.hasFailures
                    ? String(localized: "toast.deleted.skipped", defaultValue: "Deleted \(outcome.succeeded.count), skipped \(outcome.failedCount) transactions")
                    : String(localized: "toast.deleted.count", defaultValue: "Deleted \(outcome.succeeded.count) transactions")
                presentUndo(UndoAction(message: message, snapshot: outcome.succeeded, deleted: true))
            } else if outcome.failedCount > 0 {
                // J1-04: nothing in the batch actually deleted — a distinct failure toast, not a silent no-op.
                presentFailure(String(localized: "toast.deleteFailed", defaultValue: "Couldn't delete. Please try again."))
            }
        }
    }

    /// NF-003: binding that presents the quick-tag picker for the targeted uncategorized row.
    private var quickTagBinding: Binding<TransactionRow?> {
        Binding(
            get: { quickTagRowId.flatMap { id in viewModel.rows.first { $0.id == id } } },
            set: { if $0 == nil { quickTagRowId = nil } }
        )
    }

    /// Apply the picked category to every selected transaction, then leave selection mode. Shows an
    /// Undo toast capturing the pre-edit snapshot (NF-006). J1-04: a partial/total write failure surfaces
    /// as a distinct failure toast instead of the old try?-swallowed error silently applying nothing.
    private func applyBulkCategory(_ categoryId: UUID?) {
        // bug-28: clamp to rows still visible under the active search/filter (like export/delete), so a
        // selected row later hidden by search/filter isn't silently recategorized.
        let ids = actionableSelection
        Task { @MainActor in
            let outcome = await viewModel.recategorize(ids: ids, to: categoryId)
            selection.removeAll()
            editMode = .inactive
            if !outcome.succeeded.isEmpty {
                presentUndo(UndoAction(
                    message: String(localized: "Recategorized \(outcome.succeeded.count) transactions"),
                    snapshot: outcome.succeeded
                ))
            }
            if outcome.hasFailures {
                presentFailure(String(localized: "toast.recategorizeFailed", defaultValue: "Couldn't update \(outcome.failedCount) transaction(s). Please try again."))
            }
        }
    }

    /// NF-003: write one row's category in place via `recategorize`, with an Undo toast. J1-04: a write
    /// failure now surfaces as a failure toast instead of silently doing nothing.
    private func applyQuickTag(rowId: UUID, categoryId: UUID?) {
        Task { @MainActor in
            let outcome = await viewModel.recategorize(ids: [rowId], to: categoryId)
            quickTagRowId = nil
            if !outcome.succeeded.isEmpty {
                presentUndo(UndoAction(
                    message: String(localized: "Category updated"),
                    snapshot: outcome.succeeded
                ))
            } else if outcome.hasFailures {
                presentFailure(String(localized: "toast.categoryUpdateFailed", defaultValue: "Couldn't update the category. Please try again."))
            }
        }
    }

    /// NF-004: soft-delete a row to the on-device bin (never a hard erase), with an Undo toast. J1-04: a
    /// store write failure is a distinct thrown error now (not a try?-swallowed no-op), surfaced as a
    /// failure toast; the row is left in place since it was never actually removed. J1-06: skip writing
    /// into the on-device bin entirely while a decoy scope is active.
    private func softDelete(rowId: UUID) async {
        do {
            guard let removed = try await viewModel.delete(id: rowId) else { return }
            if !isDecoyScope { deletedBin.add(removed) }
            presentUndo(UndoAction(
                message: String(localized: "Deleted 1 transaction"),
                snapshot: [removed], deleted: true
            ))
        } catch {
            presentFailure(String(localized: "toast.deleteFailed", defaultValue: "Couldn't delete. Please try again."))
        }
    }

    /// NF-006: restore the snapshot (re-inserting deleted rows / reverting edits), purge the bin entry
    /// for any restored delete, and hide the toast. J1-04: a restore that partially fails surfaces a
    /// failure toast instead of silently pretending the whole undo succeeded.
    private func performUndo(_ action: UndoAction) async {
        let failedCount = await viewModel.restore(snapshot: action.snapshot, deleted: action.deleted)
        for tx in action.snapshot { deletedBin.remove(id: tx.id) }
        if failedCount > 0 {
            presentFailure(String(localized: "toast.undoFailed", defaultValue: "Couldn't undo \(failedCount) of \(action.snapshot.count). Please try again."))
        }
        // UI1-32: only clear the toast if it's still the one that was tapped, mirroring the timer path's
        // guard. A stale tap on a superseded toast (e.g. it lingered a frame during a transition) then
        // can't dismiss the *current* toast, whose own delete would otherwise stand un-undone.
        if undo?.id == action.id {
            withMotion(reduceMotion: reduceMotion, .default) { undo = nil }
            undoDismissTask?.cancel()
        }
    }

    private func presentUndo(_ action: UndoAction) {
        undoDismissTask?.cancel()
        withMotion(reduceMotion: reduceMotion, .default) { undo = action }
        undoDismissTask = Task {
            try? await Task.sleep(nanoseconds: 5 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { withMotion(reduceMotion: reduceMotion, .default) { if undo?.id == action.id { undo = nil } } }
        }
    }

    /// J1-04 — a distinct, non-undoable failure toast for a mutation the store actually rejected (as
    /// opposed to the Undo toast, which only ever shows after a *successful* write). Auto-dismisses like
    /// the Undo toast; a fresh failure replaces whatever failure toast was already showing.
    private func presentFailure(_ message: String) {
        failureDismissTask?.cancel()
        withMotion(reduceMotion: reduceMotion, .default) { failureToast = message }
        failureDismissTask = Task {
            try? await Task.sleep(nanoseconds: 4 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { withMotion(reduceMotion: reduceMotion, .default) { failureToast = nil } }
        }
    }

    /// Resolves a tapped row's id to its transaction and shows the detail/edit screen. J1-08: on save,
    /// refreshes only the affected row (`refreshRow(id:)`) instead of `load()` collapsing the whole list
    /// back to page 1 and losing scroll position + every page loaded past it. A vanished transaction
    /// degrades to a gentle unavailable state.
    @ViewBuilder
    private func detailDestination(for id: UUID) -> some View {
        if let transaction = viewModel.transaction(id: id) {
            TransactionDetailView(
                transaction: transaction,
                repository: repository,
                accounts: accounts,
                categories: categories,
                parseFeedback: parseFeedback,
                onSaved: { edited in Task { await viewModel.refreshRow(id: edited.id) } }
            )
        } else {
            // PE-063: a row whose page is no longer retained resolves via a single fetch on tap.
            AsyncTransactionDetail(id: id, viewModel: viewModel, repository: repository, accounts: accounts, categories: categories, parseFeedback: parseFeedback)
        }
    }
}

/// PE-063: resolves a tapped row to its full transaction with a single `fetch(id:)` when the retained
/// window doesn't hold it (paging dropped it). Keeps the list from retaining every fetched entity.
private struct AsyncTransactionDetail: View {
    let id: UUID
    let viewModel: TransactionListViewModel
    let repository: any TransactionRepository
    let accounts: [Account]
    let categories: [Category]
    let parseFeedback: ParseFeedbackService

    @State private var resolved: Transaction?
    @State private var didResolve = false

    var body: some View {
        Group {
            if let resolved {
                TransactionDetailView(
                    transaction: resolved,
                    repository: repository,
                    accounts: accounts,
                    categories: categories,
                    parseFeedback: parseFeedback,
                    onSaved: { edited in Task { await viewModel.refreshRow(id: edited.id) } }
                )
            } else if didResolve {
                ContentUnavailableView(
                    "Transaction unavailable",
                    systemImage: "questionmark.circle",
                    description: Text("This transaction is no longer available.")
                )
            } else {
                ProgressView()
            }
        }
        .task {
            resolved = await viewModel.resolveTransaction(id: id)
            didResolve = true
        }
    }
}

/// A single readable row: merchant on top, bank · date beneath, signed amount trailing.
/// Internal (not private) so the review queue reuses the exact same row presentation.
///
/// PE-007: conforms to `Equatable` keyed on the precomputed `row` (plus the small bits of display
/// state that change its body) so an unchanged cell skips body re-evaluation when a parent re-renders
/// (selection toggle, paging, scope change). `TransactionRow` is already `Equatable`+`Sendable`.
struct TransactionRowView: View, Equatable {
    let row: TransactionRow
    let category: Category?
    let showsDate: Bool
    let onQuickTag: (() -> Void)?

    static func == (lhs: TransactionRowView, rhs: TransactionRowView) -> Bool {
        lhs.row == rhs.row && lhs.category == rhs.category && lhs.showsDate == rhs.showsDate
            && (lhs.onQuickTag == nil) == (rhs.onQuickTag == nil)
    }

    @ScaledMetric(relativeTo: .body) private var minimumTextWidth: CGFloat = 122

    init(row: TransactionRow, category: Category? = nil, showsDate: Bool = true, onQuickTag: (() -> Void)? = nil) {
        self.row = row
        self.category = category
        self.showsDate = showsDate
        self.onQuickTag = onQuickTag
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                categorySymbol
                descriptionLines
                    .frame(minWidth: minimumTextWidth, idealWidth: minimumTextWidth,
                           maxWidth: .infinity, alignment: .leading)
                amount.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                HStack(spacing: 12) {
                    categorySymbol
                    descriptionLines
                }
                amount.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .listRowDensity()
        .contentShape(Rectangle())
    }

    private var isTransfer: Bool {
        row.isTransfer || row.direction == .transfer || category?.direction == .transfer
    }

    @ViewBuilder private var categorySymbol: some View {
        if category == nil && isTransfer {
            MuscatIcon(systemName: "arrow.left.arrow.right", tone: .neutral)
                .accessibilityHidden(true)
        } else {
            MuscatIcon(category: category)
                .accessibilityHidden(true)
        }
    }

    private var descriptionLines: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            Text(row.merchant)
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(ThemeTokens.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            let context = subtitle
            HStack(spacing: ThemeTokens.spaceSM) {
                Text(context)
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .accessibilityLabel(showsDate ? context : "\(context), \(row.dateText)")
                if category == nil, let onQuickTag {
                    Button(action: onQuickTag) {
                        Label(String(localized: "Tag"), systemImage: "tag")
                            .font(ThemeTokens.fontSubheadline.weight(.medium))
                            .labelStyle(.titleAndIcon)
                            .foregroundStyle(ThemeTokens.brand)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add category")
                }
            }
            ConfidenceBadge(level: row.confidenceLevel, inList: true)
            StatusPill(status: row.status)
        }
    }

    private var subtitle: String {
        // Only a cash account has a nil bank. Unresolved accounts already carry localized Unknown.
        var parts = [String]()
        if let category { parts.append(category.localizedName()) }
        let transfer = String(localized: "Transfer")
        if isTransfer && parts.first != transfer { parts.append(transfer) }
        parts.append(row.bankName ?? String(localized: "Cash"))
        if showsDate { parts.append(row.dateText) }
        return parts.joined(separator: " · ")
    }

    private var amount: some View {
        TransactionAmountLabel(row, isTransfer: isTransfer)
    }
}

/// The confirmation and the ledger must agree about unverified attempts, transfers and signs.
/// Keep only display values here. A pasted alert can contain private raw text.
struct TransactionAmountLabel: View {
    let amount: Money?
    let direction: MoneyDirectionStatus?

    init(_ row: TransactionRow, isTransfer: Bool) {
        amount = row.hasUnconfirmedAttemptAmount ? nil : row.amount
        let transfer = isTransfer || row.isTransfer || row.categoryId.map(ReportingService.canonicalTransfers.contains) == true
        direction = row.status.affectsBalance
            ? (transfer ? .neutral : MoneyDirectionStatus(direction: row.direction)) : nil
    }

    init(_ transaction: Transaction) {
        amount = transaction.hasUnconfirmedAttemptAmount ? nil : transaction.amount
        direction = transaction.status.affectsBalance
            ? (ReportingService.isTransfer(transaction, []) ? .neutral : MoneyDirectionStatus(direction: transaction.direction))
            : nil
    }

    var body: some View {
        if let amount {
            let value = amount.displayString(showCode: true)
            let sign = direction == .gain ? "+" : (direction == .loss ? "−" : "")
            CurrencyAmount(amount, prefix: sign, symbolHeight: 14 * ThemeTokens.amountSymbolScale)
                .font(ThemeTokens.amountFont(base: ThemeTokens.fontBodyMedium, stepped: ThemeTokens.fontTitle3))
                .foregroundStyle(direction?.tint ?? ThemeTokens.textSecondary)
                .monospacedDigit()
                .accessibilityLabel(direction.map { "\($0.label), \(value)" } ?? value)
        } else {
            Text(String(localized: "integrity.amountUnknown", defaultValue: "Attempt amount unknown"))
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Previews

// MARK: - T5 filter & export sheets

/// T5 — CSV payload for the export share sheet.
struct ExportPayload: Identifiable {
    let id = UUID()
    let csv: String
    let count: Int
}

/// T5 — shares the selected transactions as CSV (offline; the user picks the destination).
private struct TransactionExportSheet: View {
    let payload: ExportPayload
    @Environment(\.dismiss) private var dismiss

    /// The export glyph scales with Dynamic Type rather than staying a fixed 40pt.
    @ScaledMetric(relativeTo: .largeTitle) private var exportIconSize: CGFloat = 40

    var body: some View {
        NavigationStack {
            VStack(spacing: ThemeTokens.spaceLG) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: exportIconSize))
                    .foregroundStyle(ThemeTokens.brand)
                    .accessibilityHidden(true)
                Text("Selected transactions ready to export")
                    .font(ThemeTokens.fontBodyMedium)
                    .multilineTextAlignment(.center)
                ShareLink("Share CSV", item: payload.csv)
                    .buttonStyle(.borderedProminent)
            }
            .padding(ThemeTokens.spaceLG)
            .navigationTitle("Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium])
    }
}

/// T5 — advanced filter editor. Edits a working copy seeded from the binding, writes back on Apply.
/// J1-07: `internal` (not `private`) so `minor(_:_:)`'s Money-based parsing is directly unit-testable.
struct TransactionFilterSheet: View {
    @Binding var filter: TransactionListFilter
    @Binding var chips: Set<TransactionListChip>
    let accounts: [Account]
    @State private var draftChips = Set<TransactionListChip>()
    let categories: [Category]
    let amountCurrency: Currency
    @Environment(\.dismiss) private var dismiss

    @State private var direction: TransactionDirection?
    @State private var categoryId: UUID?
    @State private var minText = ""
    @State private var maxText = ""
    @State private var maxConfidence: ConfidenceLevel?
    @State private var useStart = false
    @State private var useEnd = false
    @State private var startDate = Date()
    @State private var endDate = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section(String(localized: "list.filters.quick", defaultValue: "Quick filters")) {
                    ForEach(TransactionListChip.quickChoices, id: \.self) { chip in
                        Toggle(String(localized: chip.titleKey), isOn: isOn(chip))
                    }
                }
                if !accounts.isEmpty {
                    Section("Accounts") {
                        ForEach(accounts) { account in
                            Toggle(account.displayNameWithReference, isOn: isOn(.account(account.id)))
                        }
                    }
                }
                Section("Advanced") {
                    Picker("Type", selection: $direction) {
                        Text("Any").tag(TransactionDirection?.none)
                        Text("Expense").tag(TransactionDirection?.some(.debit))
                        Text("Income").tag(TransactionDirection?.some(.credit))
                        Text("Transfer").tag(TransactionDirection?.some(.transfer))
                    }
                }
                Section("Amount (\(amountCurrency.code))") {
                    TextField("Min", text: $minText).keyboardType(.decimalPad)
                        .numericFieldAlignment()
                    TextField("Max", text: $maxText).keyboardType(.decimalPad)
                        .numericFieldAlignment()
                }
                Section("Category") {
                    Picker("Category", selection: $categoryId) {
                        Text("Any").tag(Optional<UUID>.none)
                        ForEach(categories, id: \.id) { category in
                            Text(category.localizedName()).tag(Optional(category.id))
                        }
                    }
                }
                Section("Date range") {
                    Toggle("From", isOn: $useStart)
                    if useStart { DatePicker("Start", selection: $startDate, displayedComponents: .date) }
                    Toggle("To", isOn: $useEnd)
                    if useEnd { DatePicker("End", selection: $endDate, displayedComponents: .date) }
                }
                Section("Confidence") {
                    Picker("Confidence", selection: $maxConfidence) {
                        Text("Any").tag(ConfidenceLevel?.none)
                        Text(String(localized: "list.filters.lowOnly", defaultValue: "Low confidence only")).tag(ConfidenceLevel?.some(.low))
                    }
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Clear", action: clearAll) }
                ToolbarItem(placement: .confirmationAction) { Button("Apply", action: apply) }
            }
            .keyboardDismissToolbar()
            .onAppear(perform: seedFromFilter)
        }
    }

    private func isOn(_ chip: TransactionListChip) -> Binding<Bool> {
        Binding(
            get: { draftChips.contains(chip) },
            set: { enabled in
                if enabled { draftChips.insert(chip) } else { draftChips.remove(chip) }
            }
        )
    }

    private func seedFromFilter() {
        draftChips = chips
        direction = filter.direction
        // UI1-09: if the saved category was since deleted it maps to no Picker tag, leaving the picker in a
        // blank/undefined state the user can't reset to "Any". Drop a stale id so the selection is always a
        // present tag ("Any" ↔ nil).
        categoryId = filter.categoryId.flatMap { id in categories.contains(where: { $0.id == id }) ? id : nil }
        minText = filter.minAmountMinor.map { Self.decimalString($0, amountCurrency) } ?? ""
        maxText = filter.maxAmountMinor.map { Self.decimalString($0, amountCurrency) } ?? ""
        maxConfidence = filter.maxConfidence
        if let s = filter.startDate { useStart = true; startDate = s }
        if let e = filter.endDate { useEnd = true; endDate = e }
    }

    private func apply() {
        var f = TransactionListFilter()
        f.direction = direction
        f.categoryId = categoryId
        f.minAmountMinor = Self.minor(minText, amountCurrency)
        f.maxAmountMinor = Self.minor(maxText, amountCurrency)
        f.amountCurrency = (f.minAmountMinor != nil || f.maxAmountMinor != nil) ? amountCurrency : nil
        f.maxConfidence = maxConfidence
        let cal = Calendar.current
        // Applying a quick filter must not reinterpret Home's Muscat day on a travelling phone.
        if useStart {
            f.startDate = startDate == filter.startDate ? startDate : cal.startOfDay(for: startDate)
        }
        if useEnd {
            // UI1-28: include the final millisecond of the chosen end day.
            f.endDate = endDate == filter.endDate ? endDate
                : cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: endDate))?.addingTimeInterval(-0.001)
        }
        chips = draftChips
        filter = f
        dismiss()
    }

    private func clearAll() {
        chips.removeAll()
        filter = TransactionListFilter()
        dismiss()
    }

    /// 10^scale as a Decimal (e.g. OMR scale 3 → 1000), for major↔minor conversion without Double error.
    private static func scaleFactor(_ currency: Currency) -> Decimal {
        Decimal(sign: .plus, exponent: currency.minorUnitScale, significand: 1)
    }

    /// Parse a user-entered major-unit amount into minor units for this currency (e.g. "1.5" OMR → 1500).
    /// J1-07/MA-09: routed through `Money(decimalString:currency:)` instead of a hand-rolled
    /// `Decimal(string:)` call — it already folds Arabic-Indic/Persian digits, normalizes the Arabic
    /// decimal separator (٫) and strips Arabic/ASCII thousands separators (٬ / `,`), AND rejects trailing
    /// garbage / too many fractional digits / a bare sign or leading dot instead of silently truncating or
    /// misreading it (bug-29 only folded digits; a plain `Decimal(string:)` still mis-parsed "1,500" as
    /// 1.5 in some locales and accepted malformed strings `Decimal(string:)` tolerates).
    static func minor(_ text: String, _ currency: Currency) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let money = try? Money(decimalString: trimmed, currency: currency) else { return nil }
        return money.amountMinor
    }

    private static func decimalString(_ minor: Int64, _ currency: Currency) -> String {
        let dec = Decimal(Int(minor)) / scaleFactor(currency)
        return NSDecimalNumber(decimal: dec).stringValue
    }
}

@MainActor private func sampleListViewModel() -> TransactionListViewModel {
    TransactionListViewModel(
        accounts: SampleData.accounts,
        fetchTransactions: { SampleData.transactions },
        transferCategoryIds: Set(SampleData.categories.filter { $0.direction == .transfer }.map(\.id))
    )
}

#Preview("Light") {
    let env = AppEnvironment.preview()
    return TransactionListView(viewModel: sampleListViewModel(), repository: env.repository, accounts: SampleData.accounts, categories: SampleData.categories)
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    let env = AppEnvironment.preview()
    return TransactionListView(viewModel: sampleListViewModel(), repository: env.repository, accounts: SampleData.accounts, categories: SampleData.categories)
        .preferredColorScheme(.dark)
}
