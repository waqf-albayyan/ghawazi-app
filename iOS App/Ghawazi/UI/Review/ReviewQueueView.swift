// Surfaces low-confidence items as low-friction review prompts rather than a scary subsystem.
import SwiftUI

// MARK: - NF-012 support: recently-skipped-as-duplicate provider

/// One re-import that `DuplicateDetector`/`IngestionService` silently dropped as a duplicate but the
/// user may want to keep (a genuinely-distinct second identical charge). NF-012 surfaces these in a
/// recoverable strip with a "keep it" action instead of losing them with no trace.
///
/// This is an additive, *display-only* model: the queue renders whatever a provider hands it. The
/// actual capture of dropped duplicates and the reinstatement write live in `IngestionService` /
/// `DuplicateDetector` (reported as a cross-file need); when no provider is injected the strip never
/// appears, so existing call sites are unaffected.
struct SkippedDuplicate: Identifiable, Equatable, Sendable {
    let id: UUID
    /// Human-readable summary for the strip row, e.g. "OMR 4.500 · LULU · 3 Jun".
    let summary: String

    init(id: UUID = UUID(), summary: String) {
        self.id = id
        self.summary = summary
    }
}

enum ReinstatementResult: Equatable {
    case saved(UUID), failed, cancelled, unresolved, missing, busy
}

/// Source of the "recently skipped as duplicate" list plus the reinstate action (NF-012). Kept as a
/// protocol so the view depends only on this surface; the concrete implementation (capturing drops and
/// re-ingesting on reinstate) is wired in the ingestion layer. `@MainActor` because it drives UI state.
@MainActor
protocol SkippedDuplicateProviding: AnyObject {
    /// Currently recoverable drops, newest first. Empty hides the strip.
    var recentlySkipped: [SkippedDuplicate] { get }
    /// "This is a separate charge → keep it": re-ingest the dropped item and remove it from the strip.
    func reinstate(_ skipped: SkippedDuplicate) async -> ReinstatementResult
    /// Dismiss a drop without keeping it (it really was a duplicate).
    func dismiss(_ skipped: SkippedDuplicate)
}

// MARK: - LP-5 support: staged partial parses (design decision A)

/// Source of the staged-partial list plus the completion/dismiss actions. A staged `PendingParse` is a
/// message L4 (`SalvageLayer`) recovered an amount OR a direction from, but not both — `IngestionService`
/// stages it (`PendingParseStore`) rather than forcing it into a `Transaction`. Kept as a protocol (mirrors
/// `SkippedDuplicateProviding` immediately above) so the view depends only on this surface; the concrete
/// implementation is wired wherever `IngestionService`/`PendingParseStore` are composed.
@MainActor
protocol PendingParseProviding: AnyObject {
    /// Currently staged partials, newest first. Empty hides the section.
    var staged: [PendingParse] { get }
    /// Supply the missing amount and/or direction and promote through the NORMAL ingestion path
    /// (`IngestionService.completeStaged`) — so dedup, account mapping, and balance reconciliation all
    /// fire correctly at promotion time, never a special-cased insert. Returns `true` on success.
    func complete(_ pending: PendingParse, amount: Money?, direction: TransactionDirection?) async -> Bool
    /// Discard a staged partial without completing it (it turned out to be noise, not a transaction).
    func dismiss(_ pending: PendingParse)
}

/// Loads the items that still need a glance and lets the user resolve each in one tap.
///
/// **Where the queue comes from.** The pending set is simply the stored transactions still at
/// `Confidence.reviewQueueLevel` (`.low`) — exactly what `IngestionService` flags as `.storedForReview`.
/// We derive it from the transaction store (`maxConfidenceLevel: Confidence.reviewQueueLevel`) rather
/// than a separate `ReviewItem` table because the transaction is the source of truth and no `ReviewItem`
/// persistence exists; an item leaves the queue precisely when its confidence is no longer low.
///
/// **Resolving an item** (both paths "update the transaction" and drop it from the queue):
/// - **Confirm** — accept the parse as-is. The transaction is marked reviewed and re-saved.
/// - **Correct** — edit it in `TransactionDetailView`; on save, `resolveAfterEdit` marks it reviewed.
/// - **Skip** — snooze it for this session (NF-011); it re-surfaces on the next load/refresh.
/// - **Correct-all-to-category** — selection mode confirms a batch *and* recategorizes it (NF-011).
///
/// "Reviewed" maps to **high** confidence: the user has personally vouched for the row, so its badge
/// disappears (high = accept quietly) and the low-confidence query no longer returns it. Editing on
/// its own deliberately does *not* promote confidence (`TransactionEditDraft` preserves it); the
/// promotion is this queue's explicit decision, kept out of the generic editor.
@MainActor
final class ReviewQueueViewModel: ObservableObject {

    @Published private(set) var rows: [TransactionRow] = []
    @Published private(set) var hasLoaded = false
    /// PE-064: how many low-confidence rows exist beyond what's currently shown (paged-in). `0` when
    /// the whole backlog fits in the current window; drives the "Load more" affordance.
    @Published private(set) var remainingCount = 0
    @Published private(set) var pendingCount = 0
    @Published private(set) var isConfirming = false
    /// LP-5 — staged partial parses (design decision A): read from `pendingParseProvider` on every
    /// `load()`, newest first. The review queue shows these BEFORE the low-confidence transaction rows
    /// (spec: "The review queue must read TWO sources: staged partials first, then low-confidence
    /// Transactions").
    @Published private(set) var staged: [PendingParse] = []

    private let repository: any TransactionRepository
    private let accounts: [Account]
    /// LP-5 — optional; `nil` (the default) hides the staged-partial section entirely, matching the
    /// existing `skippedDuplicates` optional-provider pattern below.
    private let pendingParseProvider: (any PendingParseProviding)?
    /// Optional metrics sink (v0.12.3): records a *correction* when the user actually changes a
    /// low-confidence item, so the pilot can see how often the parser was wrong. Counts-only, opt-in;
    /// `nil` in previews/tests = no recording. (Closes the Stage-11 carry-forward to wire corrections.)
    private let telemetry: Telemetry?
    /// FIX-4: feeds one merchant→category correction into the self-feeding learning loop from
    /// `correctAll`. A closure (not a direct `LearnedRuleStore.record` call) so tests can inject an
    /// isolated `UserDefaults` suite or a spy instead of writing into the real on-device store; the app
    /// default wires the production path.
    private let recordLearnedCorrection: (String, UUID) -> Void
    /// Task 49 — user merchant-alias merges, loaded ONCE for this view model's lifetime (not per row/per
    /// `correctAll` call) and used to key the "distinct merchant" dedup so it matches `RuleLearner`'s own
    /// alias-resolved fold key exactly (see the FIX-4 comment in `correctAll`).
    private let resolver: MerchantAliasResolver
    /// Pending transactions keyed by id, so a row resolves to its full entity for confirm/detail.
    private var loadedById: [UUID: Transaction] = [:]

    /// PE-064: review the backlog a page at a time instead of materializing every low-confidence row in
    /// one non-lazy section. The confidence query path bypasses `fetchLimit` and filters in memory, so
    /// we fetch a bounded window (`pageSize` + 1 to detect "more") and grow it on demand.
    private let pageSize: Int
    /// How many rows we currently intend to show; grows by `pageSize` on "Load more".
    private var windowSize: Int

    /// NF-011: ids the user chose to "skip for now". They're filtered out of the visible queue but
    /// remain low-confidence in the store, so a fresh app session (new VM) re-surfaces them — a *snooze*,
    /// not a resolution. Kept in-memory by design (no extra persistence, offline-first).
    private var snoozedIds: Set<UUID> = []

    init(repository: any TransactionRepository, accounts: [Account], telemetry: Telemetry? = nil, pageSize: Int = 50,
         pendingParseProvider: (any PendingParseProviding)? = nil,
         recordLearnedCorrection: @escaping (String, UUID) -> Void = { LearnedRuleStore.record(merchant: $0, categoryId: $1) },
         resolver: MerchantAliasResolver = MerchantAliasStore.loadResolver()) {
        self.repository = repository
        self.accounts = accounts
        self.telemetry = telemetry
        self.recordLearnedCorrection = recordLearnedCorrection
        self.pageSize = max(1, pageSize)
        self.windowSize = max(1, pageSize)
        self.pendingParseProvider = pendingParseProvider
        self.resolver = resolver
    }

    /// JI-25 — true when the most recent `load()` actually threw. Distinct from a genuinely-empty
    /// backlog, so the view can show a retryable error state instead of the misleading "All caught up".
    @Published private(set) var loadFailed = false

    private var loadID = UUID()

    func load() async {
        let request = UUID()
        loadID = request
        // PE-064: bound the fetch. We ask for one more than the window so we can tell whether a backlog
        // remains without counting the entire low-confidence set. Snoozed rows are excluded from the
        // visible window but still fetched (they're low-confidence) — they reappear in a new session.
        let fetchCount = windowSize + snoozedIds.count + 1
        do {
            let total = try await repository.count(query: TransactionQuery(maxConfidenceLevel: Confidence.reviewQueueLevel))
            let snoozedPending: Int
            if snoozedIds.isEmpty {
                snoozedPending = 0
            } else if let store = repository as? TransactionStore {
                snoozedPending = try await store.fetch(ids: Array(snoozedIds))
                    .filter { $0.confidence.level == Confidence.reviewQueueLevel }.count
            } else {
                let low = try await repository.fetch(query: TransactionQuery(maxConfidenceLevel: Confidence.reviewQueueLevel))
                snoozedPending = low.filter { snoozedIds.contains($0.id) }.count
            }
            let fetched = try await repository.fetch(
                query: TransactionQuery(maxConfidenceLevel: Confidence.reviewQueueLevel, limit: fetchCount)
            )
            guard request == loadID else { return }
            // `makeRows` orders newest-first; apply the snooze filter on the ordered rows so paging stays
            // stable, then clamp to the window. Anything past the window is the "load more" remainder.
            let allRows = TransactionListViewModel.makeRows(transactions: fetched, accounts: accounts)
            let visibleRows = allRows.filter { !snoozedIds.contains($0.id) }
            let windowed = Array(visibleRows.prefix(windowSize))

            loadedById = Dictionary(
                fetched.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            rows = windowed
            pendingCount = max(0, total - snoozedPending)
            remainingCount = max(0, pendingCount - windowed.count)
            // LP-5 — staged partials, newest first (the provider already returns them that way). A
            // read failure here is best-effort (mirrors every other optional-provider surface in this
            // view model) rather than failing the whole queue load.
            staged = pendingParseProvider?.staged ?? []
            hasLoaded = true
            loadFailed = false
        } catch {
            guard request == loadID else { return }
            hasLoaded = true
            loadFailed = true
        }
    }

    /// LP-5 — complete a staged partial with the user-supplied amount/direction, promoting it through
    /// the normal ingestion path (`IngestionService.completeStaged`). Reloads either way so the staged
    /// list (and, on success, the low-confidence rows) reflect the outcome.
    @discardableResult
    func completeStaged(_ pending: PendingParse, amount: Money?, direction: TransactionDirection?) async -> Bool {
        guard let pendingParseProvider else { return false }
        let ok = await pendingParseProvider.complete(pending, amount: amount, direction: direction)
        await load()
        return ok
    }

    /// LP-5 — discard a staged partial without completing it. Updates the list in place (no store write
    /// to await) so the row vanishes immediately, mirroring `skip(id:)`'s snappy local update.
    func dismissStaged(_ pending: PendingParse) {
        pendingParseProvider?.dismiss(pending)
        staged.removeAll { $0.id == pending.id }
    }

    /// PE-064: grow the visible window by one page and reload. Cheap and idempotent — when the backlog is
    /// already fully shown this just re-fetches the same set.
    func loadMore() async {
        windowSize += pageSize
        await load()
    }

    /// The full transaction behind a row, for pushing the detail editor (the "correct" path).
    func transaction(id: UUID) -> Transaction? { loadedById[id] }

    func needsSettlementDecision(_ transaction: Transaction) -> Bool {
        transaction.status == .declined && transaction.fieldProvenance?["status"]?.source == "possibleDecline"
    }

    func needsBookedAmount(_ transaction: Transaction) -> Bool {
        accounts.first(where: { $0.id == transaction.accountId }).map { $0.currency != transaction.amount.currency } ?? false
    }

    private func canConfirm(_ transaction: Transaction) -> Bool {
        !needsSettlementDecision(transaction) && !needsBookedAmount(transaction)
    }

    /// An ambiguous attempt is non-posting until an explicit, individual decision.
    /// A category correction or bulk confirmation cannot turn it into a payment.
    func resolveSettlement(id: UUID, posted: Bool) async -> Bool {
        guard let original = loadedById[id], needsSettlementDecision(original),
              let account = accounts.first(where: { $0.id == original.accountId }),
              !needsBookedAmount(original), !account.isArchived else { return false }
        var updated = Self.reviewed(original)
        updated.status = posted ? .posted : .declined
        updated.fieldProvenance?["status"] = FieldProvenanceEntry(source: FieldProvenanceEntry.userSource, score: 1)
        do {
            if let store = repository as? TransactionStore {
                try await store.updatePosting(updated, replacing: original, expectedAccount: account)
            } else {
                guard try await repository.fetch(id: id) == original else { return false }
                try await repository.update(updated)
            }
            await load()
            return true
        } catch {
            await load()
            return false
        }
    }

    /// Accept the parse as-is. Marks the transaction reviewed and reloads, clearing it from the queue.
    /// JI-22: returns whether the write actually succeeded so the view can surface a failure toast; a
    /// failed write leaves the transaction low-confidence in the store, so it naturally stays in the
    /// queue on the `load()` this still performs (no separate "keep item" bookkeeping needed).
    @discardableResult
    func confirm(id: UUID) async -> Bool {
        guard let transaction = loadedById[id], canConfirm(transaction) else { return false }
        return await markReviewed(transaction)
    }

    /// Confirm every pending item at once (v0.12.3 — cut review burden when a backlog piles up). Each
    /// is accepted as-is; the queue reloads empty when every write succeeds. A no-op when nothing is
    /// pending. JI-22: returns how many targeted rows failed to write, so the view can show a failure
    /// toast — a failed row stays low-confidence in the store and therefore stays in the queue.
    ///
    /// Fetches the *full* low-confidence set (no limit) rather than iterating `loadedById`, which only
    /// holds the current window (`windowSize` + 1). Otherwise a backlog larger than one page would
    /// silently leave items in the queue after "Confirm All".
    @discardableResult
    func confirmAll() async -> Int {
        guard !isConfirming else { return 0 }
        isConfirming = true
        defer { isConfirming = false }
        let fetched: [Transaction]
        do { fetched = try await repository.fetch(query: TransactionQuery(maxConfidenceLevel: Confidence.reviewQueueLevel)) }
        catch { return max(1, pendingCount) }
        let pending = fetched
        // UI1-03: never resolve an item the user explicitly SNOOZED ("Skip for now") this session — they
        // chose to defer it, so a bulk "Confirm All" must leave it low-confidence to re-surface later.
        .filter { !snoozedIds.contains($0.id) && canConfirm($0) }
        guard !pending.isEmpty else { return 0 }
        let reviewed = pending.map(Self.reviewed)
        // PERF-002: one batched write when the store supports it (id IN (…) + single save), instead of
        // N sequential per-row updates. The snoozed-item exclusion above is preserved unchanged.
        var failedCount = 0
        if let batch = repository as? any BatchUpdatingTransactionRepository {
            let written = (try? await batch.update(reviewed)) ?? []
            failedCount = reviewed.count - written.count
        } else {
            for transaction in reviewed {
                do {
                    try await repository.update(transaction)
                } catch {
                    failedCount += 1
                }
            }
        }
        await load()
        return failedCount
    }

    /// NF-011: "Skip for now" — snooze a single item so it drops from the visible queue without being
    /// resolved. It stays low-confidence in the store and re-surfaces in a future session. Updates the
    /// window in place (no store write) so the row vanishes immediately.
    func skip(id: UUID) {
        loadID = UUID()
        if snoozedIds.insert(id).inserted { pendingCount = max(0, pendingCount - 1) }
        rows.removeAll { $0.id == id }
    }

    /// NF-011: bulk "Correct all to category X" — confirm a selected batch *and* assign `categoryId` to
    /// every row in it. Items the parser was unsure about often share an obvious category; this turns a
    /// row-by-row correction into one action. Reviewing implies user-vouched, so each is also promoted to
    /// high confidence (it leaves the queue). Records a correction per genuinely-changed row (opt-in).
    /// JI-22: returns how many targeted rows failed to write (surfaced by the view as a failure toast); a
    /// failed row is left low-confidence in the store and so naturally stays in the queue.
    ///
    /// FIX-4: also feeds `LearnedRuleStore` — this bulk action is one of the highest-signal correction
    /// events in the app (a user just told us N transactions belong to category X) and previously never
    /// reached the self-feeding learning loop at all, only `TransactionDetailView`/`ManualEntryView` did.
    @discardableResult
    func correctAll(ids: Set<UUID>, toCategory categoryId: UUID) async -> Int {
        guard !ids.isEmpty else { return 0 }
        var toWrite: [Transaction] = []
        var originalsById: [UUID: Transaction] = [:]
        for id in ids {
            guard let original = loadedById[id], canConfirm(original) else { continue }
            var updated = original
            updated.categoryId = categoryId
            let reviewed = Self.reviewed(updated)
            // Category assignment (and/or the implicit confirm) is a real correction when it changes the row.
            if reviewed != original {
                telemetry?.recordCorrection(originalConfidence: original.confidence.level)
            }
            originalsById[id] = original
            toWrite.append(reviewed)
        }
        guard !toWrite.isEmpty else { return 0 }
        // PERF-002: batch the writes when supported, matching confirmAll.
        var failedCount = 0
        var written: [Transaction] = []
        if let batch = repository as? any BatchUpdatingTransactionRepository {
            let writtenIds = Set((try? await batch.update(toWrite)) ?? [])
            written = toWrite.filter { writtenIds.contains($0.id) }
            failedCount = toWrite.count - written.count
        } else {
            for reviewed in toWrite {
                do {
                    try await repository.update(reviewed)
                    written.append(reviewed)
                } catch {
                    failedCount += 1
                }
            }
        }
        // FIX-4: record ONE learning event per DISTINCT merchant actually corrected AND successfully
        // written — mirroring `TransactionDetailView.applyCategoryLearning`'s post-write,
        // category-actually-changed, merchant-present gate. Counting per merchant rather than per
        // transaction is deliberate: N rows from the SAME merchant corrected in one bulk tap are ONE
        // human decision, not N. Recording N times would let a single noisy bulk action alone reach (or
        // blow past) `RuleLearner`'s 2-correction promotion threshold, mis-promoting a rule the user only
        // ever confirmed once — the same reason a single detail-view edit only records once.
        //
        // "Distinct merchant" is keyed by `RuleLearner`'s OWN fold (`MerchantNormalizer.fold(normalize(_:))`),
        // not raw string equality — two rows spelled "Souq" and "SOUQ" fold to the same internal tally key
        // inside `RuleLearner.recordCorrection`, so deduping on the raw string would still call `record`
        // twice for what is, to the learner, one merchant — reopening the exact over-promotion this fix
        // closes.
        let normalizer = MerchantNormalizer()
        var seenMerchantKeys: Set<String> = []
        var correctedMerchants: [String] = []   // one representative raw name per distinct fold key
        for reviewed in written {
            guard let original = originalsById[reviewed.id], original.categoryId != categoryId,
                  let merchant = original.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !merchant.isEmpty else { continue }
            let key = MerchantNormalizer.fold(normalizer.normalize(merchant, applying: resolver))
            guard !key.isEmpty, seenMerchantKeys.insert(key).inserted else { continue }
            correctedMerchants.append(merchant)
        }
        for merchant in correctedMerchants {
            recordLearnedCorrection(merchant, categoryId)
        }
        await load()
        return failedCount
    }

    /// Called after the detail editor saves a correction: persist the reviewed (no-longer-low) state
    /// so the corrected item also leaves the queue, keeping the user's edits. JI-22: returns whether the
    /// write succeeded so the view can surface a failure toast instead of silently no-op'ing.
    @discardableResult
    func resolveAfterEdit(_ edited: Transaction) async -> Bool {
        // Only a real change counts as a correction (opening + saving unchanged is an acceptance).
        if let original = loadedById[edited.id], original != edited {
            telemetry?.recordCorrection(originalConfidence: original.confidence.level)
        }
        guard canConfirm(edited) else {
            await load()
            return true
        }
        return await markReviewed(edited)
    }

    @discardableResult
    private func markReviewed(_ transaction: Transaction) async -> Bool {
        do {
            try await repository.update(Self.reviewed(transaction))
            await load()
            return true
        } catch {
            await load()   // still refresh remainingCount/etc.; the failed row stays low-confidence.
            return false
        }
    }

    /// A reviewed transaction is user-vouched: confidence resolves to high. Pure, for testability;
    /// already-high transactions are returned unchanged.
    nonisolated static func reviewed(_ transaction: Transaction) -> Transaction {
        guard transaction.confidence.level != .high else { return transaction }
        var copy = transaction
        copy.confidence = .high
        return copy
    }
}

/// A calm queue of items the parser was unsure about. Tapping a row opens the editor to correct it;
/// a trailing swipe confirms it as-is. Either way the item clears once resolved.
struct ReviewQueueView: View {
    @StateObject private var viewModel: ReviewQueueViewModel
    private let repository: any TransactionRepository
    private let accounts: [Account]
    private let categories: [Category]
    private let categoriesById: [UUID: Category]
    /// NF-012: optional source of duplicates silently dropped on re-import; nil = no strip (default).
    private let skippedDuplicates: (any SkippedDuplicateProviding)?
    /// LP-5: optional source of staged partial parses; nil hides the staged section entirely (default,
    /// mirrors `skippedDuplicates` immediately above).
    private let pendingParseProvider: (any PendingParseProviding)?
    /// LP-5 — spec §5: a staged partial missing `.institution` links out to the EXISTING account-mapping
    /// picker rather than a second surface. Optional; nil hides the link (previews / no live mapper).
    private let accountMapper: AccountMapper?
    /// J1-05 — threaded into the detail editor's `ReportWrongParseButton`, mirroring
    /// `TransactionListView`'s explicit-dependency pattern (not read from an environment object).
    private let parseFeedback: ParseFeedbackService

    /// NF-011 selection mode: when on, rows show checkboxes and a "Correct all to…" bar appears.
    @State private var isSelecting = false
    @State private var selection: Set<UUID> = []
    @State private var showCategoryPicker = false
    /// LP-5 — the staged partial currently open in the completion sheet.
    @State private var selectedStaged: PendingParse?
    /// EASE-020: dismissible one-time contextual tip. Shares dismissal state via UserDefaults with the
    /// Help center's "reset tips" control, so a fresh instance here is correct.
    @ObservedObject private var seenTips = SeenTipsStore.shared
    /// JI-22: a distinct, non-undoable failure toast for a write the store actually rejected.
    @State private var failureToast: String?
    @State private var failureDismissTask: Task<Void, Never>?

    init(
        repository: any TransactionRepository,
        accounts: [Account],
        categories: [Category] = [],
        telemetry: Telemetry? = nil,
        skippedDuplicates: (any SkippedDuplicateProviding)? = nil,
        pendingParseProvider: (any PendingParseProviding)? = nil,
        accountMapper: AccountMapper? = nil,
        parseFeedback: ParseFeedbackService = ParseFeedbackService(telemetry: Telemetry())
    ) {
        _viewModel = StateObject(wrappedValue: ReviewQueueViewModel(
            repository: repository, accounts: accounts, telemetry: telemetry, pendingParseProvider: pendingParseProvider
        ))
        self.repository = repository
        self.accounts = accounts
        self.categories = categories
        self.categoriesById = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.skippedDuplicates = skippedDuplicates
        self.pendingParseProvider = pendingParseProvider
        self.accountMapper = accountMapper
        self.parseFeedback = parseFeedback
    }

    @State private var keeping: Set<UUID> = []
    @State private var dismissed: Set<UUID> = []
    @State private var showBulkConfirmation = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                content
                if let failureToast {
                    FailureToast(message: failureToast)
                        .padding(.bottom, ThemeTokens.spaceMD)
                }
            }
                .navigationTitle("Review")
                .navigationDestination(for: UUID.self) { id in
                    detailDestination(for: id)
                }
                .toolbar { toolbarContent }
                .confirmationDialog(
                    Text("Correct selected to category", comment: "Title of the bulk-recategorize chooser (NF-011)."),
                    isPresented: $showCategoryPicker,
                    titleVisibility: .visible
                ) {
                    ForEach(categories) { category in
                        Button(category.localizedName()) {
                            let ids = selection
                            Task {
                                let failedCount = await viewModel.correctAll(ids: ids, toCategory: category.id)
                                await MainActor.run {
                                    exitSelection()
                                    if failedCount > 0 {
                                        presentFailure(String(
                                            localized: "reviewQueue.correctAllFailed",
                                            defaultValue: "Couldn't update \(failedCount) transaction(s). Please try again."
                                        ))
                                    }
                                }
                            }
                        }
                    }
                    Button(role: .cancel) {} label: { Text("Cancel") }
                }
                .task { await viewModel.load() }
                .refreshable { await viewModel.load() }
                .sheet(item: $selectedStaged) { pending in
                    StagedPartialCompletionView(
                        pending: pending,
                        accounts: accounts,
                        accountMapper: accountMapper,
                        onComplete: { amount, direction in
                            await viewModel.completeStaged(pending, amount: amount, direction: direction)
                        },
                        onDiscard: {
                            viewModel.dismissStaged(pending)
                        }
                    )
                }
        }
    }

    /// JI-22 — a failure toast for a write the queue's confirm/confirmAll/correctAll actually rejected.
    /// Mirrors `TransactionListView.presentFailure`; kept local since this view doesn't share that file's
    /// `@State`.
    private func presentFailure(_ message: String) {
        failureDismissTask?.cancel()
        failureToast = message
        failureDismissTask = Task {
            try? await Task.sleep(nanoseconds: 4 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { failureToast = nil }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if !viewModel.rows.isEmpty {
            ToolbarItem(placement: .topBarLeading) {
                // NF-011: enter/leave selection mode for "correct all to category".
                Button(isSelecting ? "Done" : "Select") {
                    if isSelecting { exitSelection() } else { isSelecting = true }
                }
            }
            if !isSelecting {
                // Batch-confirm to keep review load light when several items pile up (v0.12.3).
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Confirm All") { showBulkConfirmation = true }
                        .disabled(viewModel.isConfirming)
                        .confirmationDialog(
                            String(localized: "reviewQueue.confirmEligibleTitle", defaultValue: "Confirm all eligible transactions?"),
                            isPresented: $showBulkConfirmation, titleVisibility: .visible
                        ) {
                            Button("Confirm All") {
                                Task {
                                    let failedCount = await viewModel.confirmAll()
                                    if failedCount > 0 {
                                        presentFailure(String(localized: "reviewQueue.confirmAllFailed", defaultValue: "Couldn't confirm \(failedCount) transaction(s). Please try again."))
                                    }
                                }
                            }
                        } message: {
                            Text(String(localized: "reviewQueue.confirmEligible", defaultValue: "This accepts eligible transactions on every page. Incomplete messages, possible declines and missing statement amounts stay in Review."))
                        }

                }
            }
        }
    }

    /// "1 transaction" / "N transactions" for the queue header count (localized plural).
    /// UI1-27: count the whole low-confidence backlog (loaded window + paged-out remainder), not just the
    /// currently-shown window, so the headline doesn't understate the real number left to review.
    private var reviewCountText: String {
        let total = viewModel.pendingCount
        return String(localized: "\(total) transactions")
    }

    @ViewBuilder
    private var content: some View {
        if !viewModel.hasLoaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.loadFailed {
            // JI-25: a genuine read failure gets its own retryable state — distinct from "All caught up"
            // — instead of quietly implying there is nothing left to review.
            loadFailedState
        } else if viewModel.rows.isEmpty && viewModel.staged.isEmpty {
            // LP-5: a staged partial with nothing else pending still needs its own section, so the
            // "all caught up" state only shows when BOTH sources are empty.
            emptyState
        } else {
            queueList
        }
    }

    /// JI-25 — retryable read-failure state, shown instead of "All caught up" when the most recent
    /// `load()` actually threw.
    private var loadFailedState: some View {
        ContentUnavailableView {
            Label(String(localized: "reviewQueue.loadFailed.title", defaultValue: "Couldn't load the review queue"), systemImage: "exclamationmark.triangle")
        } description: {
            Text(String(localized: "reviewQueue.loadFailed.message", defaultValue: "Something went wrong reading transactions that need review."))
        } actions: {
            Button(String(localized: "list.loadFailed.retry", defaultValue: "Try Again")) {
                Task { await viewModel.load() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var emptyState: some View {
        // The "all caught up" state still shows the recoverable-duplicates strip when there is one
        // (NF-012): a genuinely-distinct charge can be lost even with an empty review queue.
        if let provider = skippedDuplicates, provider.recentlySkipped.contains(where: { !dismissed.contains($0.id) }) {
            List { skippedDuplicatesSection(provider) }
            .muscatPage()
                .listStyle(.plain)
        } else {
            ContentUnavailableView {
                Label("All caught up", systemImage: "checkmark.circle")
            } description: {
                Text("Nothing needs review right now.")
            }
        }
    }

    private var queueList: some View {
        List {
            // EASE-020: one-time explainer for the review queue (dismissible; renders nothing once seen).
            ContextualTipView(tip: ContextualTips.reviewQueue, store: seenTips)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            if let provider = skippedDuplicates, provider.recentlySkipped.contains(where: { !dismissed.contains($0.id) }) {
                skippedDuplicatesSection(provider)
            }
            // LP-5 (spec: "staged partials first, then low-confidence Transactions").
            if !viewModel.staged.isEmpty {
                stagedSection
            }
            Section {
                ForEach(viewModel.rows) { row in
                    reviewRow(row)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                // PE-064: page in the rest of a long backlog on demand instead of all at once.
                if viewModel.remainingCount > 0 {
                    Button {
                        Task { await viewModel.loadMore() }
                    } label: {
                        Text("Load \(viewModel.remainingCount) more", comment: "Pages in the remaining low-confidence review backlog (PE-064).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                }
            } header: {
                Text("\(reviewCountText) imported with low confidence. Confirm to accept, or tap to correct.", comment: "Review queue header; first arg is a localized transaction count like “3 transactions”.")
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .textCase(nil)
            }
        }
        .muscatPage()
        .listStyle(.plain)
        .safeAreaInset(edge: .bottom) { selectionBar }
    }

    private func reviewEntry(_ row: TransactionRow) -> some View {
        let category = row.categoryId.flatMap { categoriesById[$0] }
        return VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            TransactionRowView(row: row, category: category)
            if let transaction = viewModel.transaction(id: row.id),
               !viewModel.needsSettlementDecision(transaction), !viewModel.needsBookedAmount(transaction),
               let hint = ReviewReason.weakestProvenanceHint(transaction) {
                Text(hint)
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
    }

    @ViewBuilder
    private func reviewRow(_ row: TransactionRow) -> some View {
        if let transaction = viewModel.transaction(id: row.id),
           viewModel.needsSettlementDecision(transaction) || viewModel.needsBookedAmount(transaction) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                NavigationLink(value: row.id) { reviewEntry(row) }
                if viewModel.needsBookedAmount(transaction) {
                    Text(String(localized: "posting.needsReview", defaultValue: "Not included in balances. Check the account and statement amount."))
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.warningText)
                } else {
                    Text(String(localized: "review.reason.declineConfirmation"))
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.warningText)
                    Button(String(localized: "reviewQueue.didSettle", defaultValue: "It went through")) {
                        resolveSettlement(row.id, posted: true)
                    }
                    .frame(minHeight: 44)
                    Button(String(localized: "reviewQueue.didNotSettle", defaultValue: "It was declined")) {
                        resolveSettlement(row.id, posted: false)
                    }
                    .frame(minHeight: 44)
                }
            }
            .buttonStyle(.borderless)
            .disabled(isSelecting || deciding.contains(row.id))
        } else if isSelecting {
            // NF-011 selection mode: tap toggles membership; no navigation.
            Button {
                if selection.contains(row.id) { selection.remove(row.id) } else { selection.insert(row.id) }
            } label: {
                HStack {
                    Image(systemName: selection.contains(row.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selection.contains(row.id) ? ThemeTokens.brand : ThemeTokens.textSecondary)
                        // Selection is shown only by the checkmark shape/colour; carry it to
                        // VoiceOver via the row's selected trait instead.
                        .accessibilityHidden(true)
                    reviewEntry(row)
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection.contains(row.id) ? .isSelected : [])
        } else {
            NavigationLink(value: row.id) {
                reviewEntry(row)
            }
            // NF-011: leading "Skip for now" snoozes; trailing "Confirm" accepts as-is.
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button {
                    viewModel.skip(id: row.id)
                } label: {
                    Label("Skip", systemImage: "clock.arrow.circlepath")
                }
                .tint(ThemeTokens.semanticWarning)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button {
                    Task {
                        let ok = await viewModel.confirm(id: row.id)
                        if !ok {
                            presentFailure(String(localized: "reviewQueue.confirmFailed", defaultValue: "Couldn't confirm. Please try again."))
                        }
                    }
                } label: {
                    Label("Confirm", systemImage: "checkmark")
                }
                .tint(ThemeTokens.brand)
            }
        }
    }

    @State private var deciding: Set<UUID> = []

    private func resolveSettlement(_ id: UUID, posted: Bool) {
        guard deciding.insert(id).inserted else { return }
        Task {
            defer { deciding.remove(id) }
            if !(await viewModel.resolveSettlement(id: id, posted: posted)) {
                presentFailure(String(localized: "reviewQueue.confirmFailed", defaultValue: "Couldn't confirm. Please try again."))
            }
        }
    }

    // MARK: - LP-5: staged partial parses (design decision A)

    /// A message L4 (`SalvageLayer`) recovered an amount OR a direction from, but not both — one tap
    /// away from becoming a real transaction. Shown BEFORE the low-confidence rows (spec: "staged
    /// partials first").
    @ViewBuilder
    private var stagedSection: some View {
        Section {
            ForEach(viewModel.staged) { pending in
                stagedRow(pending)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        } header: {
            Text("\(viewModel.staged.count) need a detail to finish saving.",
                 comment: "Header for the staged-partial-parse section (LP-5); arg is the count.")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
                .textCase(nil)
        }
    }

    @ViewBuilder
    private func stagedRow(_ pending: PendingParse) -> some View {
        Button {
            selectedStaged = pending
        } label: {
            HStack(spacing: 12) {
                MuscatIcon(systemName: "doc.text.magnifyingglass", tone: .honey).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(Self.stagedSummary(pending))
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(ThemeTokens.textPrimary)
                        .lineLimit(1)
                    if let missingLabel = ReviewReason.focusLabel(missingFields: pending.missingFields) {
                        Text(missingLabel)
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
                Spacer()
                Image(systemName: "chevron.forward")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textTertiary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                viewModel.dismissStaged(pending)
            } label: {
                Label("Discard", systemImage: "trash")
            }
        }
    }

    /// A short one-line summary of whatever a staged partial DID recover — the amount and/or merchant
    /// when present, else the raw text itself (already visible to the user who forwarded it).
    private static func stagedSummary(_ pending: PendingParse) -> String {
        var parts: [String] = []
        if let amount = pending.parseResult.amount.value {
            parts.append(amount.displayString(showCode: true))
        }
        if let merchant = pending.parseResult.merchant.value?.trimmingCharacters(in: .whitespacesAndNewlines),
           !merchant.isEmpty {
            parts.append(merchant)
        }
        if parts.isEmpty {
            return pending.parseResult.rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return parts.joined(separator: " · ")
    }

    /// NF-011: bottom action bar shown in selection mode — "Correct N to category…".
    @ViewBuilder
    private var selectionBar: some View {
        if isSelecting && !selection.isEmpty {
            Button {
                showCategoryPicker = true
            } label: {
                Text("Correct \(selection.count) to category…", comment: "Bulk-recategorize action (NF-011); arg is the selected count.")
                    .font(ThemeTokens.fontBody)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(ThemeTokens.brand)
            .disabled(categories.isEmpty)
            .padding(.horizontal)
            .padding(.bottom, 8)
            .background(.bar)
        }
    }

    /// NF-012: recoverable "recently skipped as duplicate" strip with a per-row "keep it" / dismiss.
    @ViewBuilder
    private func skippedDuplicatesSection(_ provider: any SkippedDuplicateProviding) -> some View {
        Section {
            ForEach(provider.recentlySkipped.filter { !dismissed.contains($0.id) }) { skipped in
                HStack(spacing: 12) {
                    MuscatIcon(systemName: "doc.on.doc", tone: .iris).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Text("Skipped as duplicate", comment: "Label for a re-import that was auto-dropped (NF-012).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        Text(skipped.summary)
                            .font(ThemeTokens.fontBody)
                    }
                    Spacer()
                    Button {
                        guard keeping.insert(skipped.id).inserted else { return }
                        Task {
                            defer { keeping.remove(skipped.id) }
                            switch await provider.reinstate(skipped) {
                            case .saved, .missing:
                                dismissed.insert(skipped.id)
                                await viewModel.load()
                            case .failed, .unresolved:
                                presentFailure(String(localized: "reviewQueue.keepFailed",
                                    defaultValue: "Couldn’t save this as a separate transaction. Check the message and try again."))
                            case .cancelled, .busy:
                                break
                            }
                        }
                    } label: {
                        if keeping.contains(skipped.id) {
                            ProgressView()
                        } else {
                            Text("Keep it", comment: "Reinstate a wrongly-dropped duplicate as a separate charge (NF-012).")
                        }
                    }
                    .disabled(keeping.contains(skipped.id))
                    .buttonStyle(.bordered)
                    .tint(ThemeTokens.brand)
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        guard !keeping.contains(skipped.id) else { return }
                        provider.dismiss(skipped)
                        dismissed.insert(skipped.id)
                    } label: {
                        Label("Dismiss", systemImage: "xmark")
                    }
                    .disabled(keeping.contains(skipped.id))
                }
            }
        } header: {
            Text("Recently skipped", comment: "Header for the recoverable duplicates strip (NF-012).")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
                .textCase(nil)
        }
    }

    private func exitSelection() {
        isSelecting = false
        selection.removeAll()
    }

    /// The "correct" path: edit in the shared detail screen. On save the item is marked reviewed and
    /// the queue reloads without it. A vanished transaction degrades to a gentle unavailable state.
    @ViewBuilder
    private func detailDestination(for id: UUID) -> some View {
        if let transaction = viewModel.transaction(id: id) {
            TransactionDetailView(
                transaction: transaction,
                repository: repository,
                accounts: accounts,
                categories: categories,
                parseFeedback: parseFeedback,
                onSaved: { edited in
                    Task {
                        let ok = await viewModel.resolveAfterEdit(edited)
                        if !ok {
                            presentFailure(String(localized: "reviewQueue.resolveFailed", defaultValue: "Couldn't save this correction. Please try again."))
                        }
                    }
                }
            )
        } else {
            ContentUnavailableView(
                "Transaction unavailable",
                systemImage: "questionmark.circle",
                description: Text("This transaction is no longer available.")
            )
        }
    }
}

// MARK: - LP-5: staged-partial completion sheet (design decision A)

/// Collects whichever of amount/direction a staged partial is missing — never both (§4, L4's contract
/// guarantees the parse carried at least one) — and hands it back to `onComplete`, which promotes the
/// item through the NORMAL ingestion path. When the partial ALSO lacks `.institution`, a secondary link
/// opens the EXISTING account-mapping picker (spec §5: reuse it, don't build a second surface) rather
/// than trying to resolve a bank inline.
private struct StagedPartialCompletionView: View {
    let pending: PendingParse
    let accounts: [Account]
    let accountMapper: AccountMapper?
    let onComplete: (Money?, TransactionDirection?) async -> Bool
    let onDiscard: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var amountText = ""
    @State private var direction: TransactionDirection = .debit
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var showAccountMapping = false

    private var isProviderReceipt: Bool {
        SettlementEvidence.providerReceipt(pending.parseResult.rawMessage, source: pending.source) != nil
    }

    private var needsAmount: Bool { pending.missingFields.contains(.amount) }
    private var needsDirection: Bool { pending.missingFields.contains(.direction) }
    private var needsInstitution: Bool { pending.missingFields.contains(.institution) }

    /// The currency to interpret a typed amount in: whatever the parse DID recover a `Money` value for
    /// (amount, else balance), else OMR — the launch-market default every deterministic extractor falls
    /// back to when no currency token is present.
    private var currency: Currency {
        pending.parseResult.amount.value?.currency ?? pending.parseResult.balance.value?.currency ?? .omr
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let knownAmount = pending.parseResult.amount.value {
                        LabeledContent("Amount") {
                            CurrencyAmount(knownAmount, symbolHeight: 16 * ThemeTokens.amountSymbolScale)
                                .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle3, stepped: ThemeTokens.fontTitle2))
                        }
                    }
                    if let knownDirection = pending.parseResult.direction.value {
                        LabeledContent(String(localized: "Direction"), value: Self.directionLabel(knownDirection))
                    }
                    if needsAmount {
                        TransactionAmountLine {
                            TextField(String(localized: "Amount"), text: $amountText)
                                .transactionAmountStyle()
                                .keyboardType(.decimalPad)
                                .numericFieldAlignment()
                                .moneyEntryAccessibility(amountText, currency: currency)
                            Text(currency.code)
                                .font(ThemeTokens.fontSubheadline)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                    if needsDirection && !isProviderReceipt {
                        TransactionTypePicker(direction: $direction, title: "Direction")
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                } header: {
                    if isProviderReceipt {
                        Text(String(localized: "reviewQueue.staged.providerReceipt"))
                    } else {
                        Text("We couldn't tell everything about this message. Fill in what's missing to save it.")
                    }
                }

                if needsInstitution, !isProviderReceipt, accountMapper != nil {
                    Section {
                        Button {
                            showAccountMapping = true
                        } label: {
                            Label(String(localized: "Map Senders"), systemImage: "building.columns")
                        }
                    }
                }

                Section {
                    Text(pending.parseResult.rawMessage)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } header: {
                    Text("Original message")
                }

                Section {
                    Button(role: .destructive) {
                        guard !isSaving else { return }
                        onDiscard()
                        dismiss()
                    } label: {
                        Text("Discard")
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .interactiveDismissDisabled(isSaving)
            .navigationTitle(String(localized: "reviewQueue.staged.sheet.title", defaultValue: "Complete transaction"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !isProviderReceipt {
                        Button("Save") { Task { await save() } }
                            .disabled(isSaving)
                    }
                }
            }
            .sheet(isPresented: $showAccountMapping) {
                if let accountMapper {
                    AccountMappingView(mapper: accountMapper, accounts: accounts)
                }
            }
        }
    }

    private func save() async {
        guard !isSaving else { return }
        var amount: Money?
        if needsAmount {
            guard case let .success(parsed) = MoneyEntry.parse(amountText, currency: currency) else {
                errorMessage = String(localized: "Enter a valid amount.")
                return
            }
            amount = parsed
        }
        isSaving = true
        errorMessage = nil
        let ok = await onComplete(amount, needsDirection ? direction : nil)
        isSaving = false
        if ok {
            dismiss()
        } else {
            errorMessage = String(localized: "Couldn't save. Please try again.")
        }
    }

    private static func directionLabel(_ direction: TransactionDirection) -> String {
        switch direction {
        case .debit:    return String(localized: "Expense")
        case .credit:   return String(localized: "Income")
        case .transfer: return String(localized: "Transfer")
        }
    }
}

// MARK: - Previews

/// Seeds an in-memory store with the sample data (which includes one low-confidence transaction) and
/// only shows the queue once seeding finishes, so the preview renders deterministically.
private struct ReviewQueuePreviewHost: View {
    let environment: AppEnvironment
    @State private var seeded = false

    var body: some View {
        Group {
            if seeded {
                ReviewQueueView(repository: environment.repository, accounts: SampleData.accounts, categories: SampleData.categories)
            } else {
                ProgressView()
            }
        }
        .task {
            try? await SampleData.seed(into: environment.repository)
            seeded = true
        }
    }
}

#Preview("Light") {
    ReviewQueuePreviewHost(environment: AppEnvironment.preview())
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    ReviewQueuePreviewHost(environment: AppEnvironment.preview())
        .preferredColorScheme(.dark)
}
