// Concrete TransactionRepository backed by the local persistent store.
import SwiftData
import Foundation

enum TransactionStoreError: Error, Equatable {
    case notFound(UUID)
    case stalePair
    case stalePosting
    case removedAccount
}

/// SwiftData-backed implementation of `TransactionRepository`.
///
/// `@ModelActor` gives this actor its own `ModelContext` running on a dedicated serial executor,
/// keeping SwiftData operations off the main thread without any manual context management.
///
/// `fetch(query:)` builds a compound `#Predicate` + `SortDescriptor` + `fetchLimit` from the
/// populated `TransactionQuery` fields so SQLite filters, sorts, and bounds the result set
/// (PERF-02, PERF-11) — only the surviving rows are materialized and mapped to domain models.
/// The `date`/`accountId`/`categoryId` columns are indexed (SchemaV3, PERF-10) so range and
/// equality predicates are index-backed rather than full table scans.
@ModelActor
actor TransactionStore: TransactionRepository, ConditionalTransactionUpdating, VerifiedStatementImporting {

    // MARK: - Writes

    /// Called under the same write lease as the mutation. Also covers writers that
    /// resolved a sender before account removal but obtained the lease afterwards.
    private func validateAccounts(_ ids: Set<UUID>, in context: ModelContext) throws {
        guard modelContainer.schema.entitiesByName["AccountDTO"] != nil else { return }
        let removed = #Predicate<AccountDTO> { $0.removedAt != nil }
        if try context.fetch(FetchDescriptor(predicate: removed)).contains(where: { ids.contains($0.id) }) {
            throw TransactionStoreError.removedAccount
        }
    }

    func insertManual(_ transaction: Transaction, expectedAccount: Account) throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        try validatePosting(transaction, expectedAccount: expectedAccount, in: context)
        guard try fetchDTO(id: transaction.id, in: context) == nil else { throw TransactionStoreError.stalePosting }
        context.insert(TransactionDTO(transaction: transaction))
        try context.save()
        Self.bumpEpoch()
    }

    func updatePosting(_ transaction: Transaction, replacing snapshot: Transaction, expectedAccount: Account) throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        try validatePosting(transaction, expectedAccount: expectedAccount, in: context)
        let expectedReceipt = snapshot.amount.currency == expectedAccount.currency ? snapshot.originalAmount : snapshot.amount
        if transaction.accountId != snapshot.accountId {
            guard snapshot.canReassign(to: expectedAccount), transaction.canReassign(to: expectedAccount),
                  transaction.reference == snapshot.reference, transaction.status == snapshot.status else {
                throw TransactionStoreError.stalePosting
            }
        }
        guard transaction.id == snapshot.id, transaction.accountId == expectedAccount.id,
              transaction.originalAmount == expectedReceipt,
              let row = try fetchDTO(id: snapshot.id, in: context),
              Self.matchesPersistedSnapshot(row.domainModel, snapshot) else {
            throw TransactionStoreError.stalePosting
        }
        row.update(from: transaction)
        try context.save()
        Self.bumpEpoch()
    }

    /// Only an explicit undo can clear the receipt triple. Compare again inside the
    /// lease so undo cannot overwrite an intervening edit, purge or account move.
    func undoSettlement(_ posted: Transaction, restoring original: Transaction) throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        guard original.originalAmount == nil, original.amount == posted.originalAmount,
              original.accountId == posted.accountId, original.id == posted.id,
              let row = try fetchDTO(id: posted.id, in: context),
              Self.matchesPersistedSnapshot(row.domainModel, posted) else { throw TransactionStoreError.stalePosting }
        row.update(from: original)
        row.originalAmountMinor = nil
        row.originalCurrencyCode = nil
        row.originalCurrencyScale = nil
        try context.save()
        Self.bumpEpoch()
    }

    private func validatePosting(_ transaction: Transaction, expectedAccount: Account, in context: ModelContext) throws {
        let id = transaction.accountId
        let predicate = #Predicate<AccountDTO> { $0.id == id && $0.removedAt == nil }
        guard !expectedAccount.isArchived,
              try context.fetch(FetchDescriptor(predicate: predicate)).first?.domainModel == expectedAccount,
              transaction.amount.currency == expectedAccount.currency, transaction.amount.amountMinor > 0,
              transaction.originalAmount.map({ $0.amountMinor > 0 && $0.currency.code != expectedAccount.currency.code }) ?? true
        else { throw TransactionStoreError.stalePosting }
    }

    func insert(_ transaction: Transaction) async throws {
        try await insert([transaction])
    }

    func importStatement(_ selections: [StatementImportSelection], accountId: UUID,
                         inboxId: UUID) async throws -> StatementImportResult {
        try Task.checkCancellation()
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }

        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let accountPredicate = #Predicate<AccountDTO> { $0.id == accountId && $0.removedAt == nil }
        guard accountId != inboxId,
              let account = try context.fetch(FetchDescriptor(predicate: accountPredicate)).first?.domainModel,
              !account.isArchived, !account.isCash, account.currency == .omr else {
            throw TransactionStoreError.notFound(accountId)
        }
        // Read both scopes again under the write lease. Even an old, moved date can carry
        // an exact file reference, so never truncate the destination to the statement period.
        let relevant = #Predicate<TransactionDTO> { $0.accountId == accountId || $0.accountId == inboxId }
        let existing = try context.fetch(FetchDescriptor(predicate: relevant)).map(\.domainModel)
        let index = try StatementCandidateIndex(transactions: existing, accountId: accountId, inboxId: inboxId)
        var inserted = Set<String>()
        var pendingByBankReference: [String: [Transaction]] = [:]
        var outcomes: [StatementImportResult.Outcome] = []
        for selection in selections {
            try Task.checkCancellation()
            let row = selection.candidate
            guard row.canImport, row.amount.currency == account.currency, row.amount.amountMinor > 0,
                  let date = row.date, !selection.reference.isEmpty else {
                outcomes.append(.needsReview(.invalidRow))
                continue
            }
            let match = try index.review(row, reference: selection.reference)
            // A second printed row can have a different position but the same bank ID.
            // Repeated unreferenced charges remain independent, even for the same amount.
            let bankReference = StatementLedgerMatch.bankReference(in: row.rawLine)
            let pending = bankReference.flatMap { pendingByBankReference[$0] } ?? []
            let batchMatch = pending.isEmpty ? StatementLedgerMatch.none : StatementLedgerMatch.evaluate(
                row, rowReference: selection.reference, accountId: accountId, inboxId: inboxId, transactions: pending
            )
            if match == .recorded || batchMatch == .recorded || inserted.contains(selection.reference) {
                outcomes.append(.recorded)
                continue
            }
            let additions = pending.filter { batchMatch.possibleMatches.contains($0.id) }
            let possible = match.possibleMatches.union(additions.map(StatementMatchEvidence.init))
            guard possible == selection.reviewedMatches else {
                outcomes.append(.needsReview(.matchesChanged(possible)))
                continue
            }
            let transaction = Transaction(
                accountId: accountId, amount: row.amount, direction: row.direction,
                date: date, merchantName: row.merchant, confidence: .low,
                rawMessage: row.rawLine, reference: selection.reference
            )
            context.insert(TransactionDTO(transaction: transaction))
            inserted.insert(selection.reference)
            if let bankReference { pendingByBankReference[bankReference, default: []].append(transaction) }
            outcomes.append(.inserted)
        }
        try Task.checkCancellation()
        if !inserted.isEmpty {
            try context.save()
            Self.bumpEpoch()
        }
        return StatementImportResult(outcomes: outcomes)
    }

    /// Batch insert: inserts all DTOs then saves **once** — a single SQLite transaction / fsync
    /// for the whole batch instead of one per row (PERF-04). Used by CSV import and any other
    /// bulk-write path; far faster and atomic for the batch.
    func insert(_ transactions: [Transaction]) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        guard !transactions.isEmpty else { return }
        let context = ModelContext(modelContainer)
        try validateAccounts(Set(transactions.map(\.accountId)), in: context)
        // Bound the SQLite IN lists for large restores, including a fresh empty store.
        let existing: [TransactionDTO]
        if transactions.count > 500, try context.fetchCount(FetchDescriptor<TransactionDTO>()) == 0 {
            existing = []
        } else {
            existing = try fetchDTOs(ids: Set(transactions.map(\.id)), in: context)
        }
        let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for transaction in transactions {
            autoreleasepool {
                let dto = TransactionDTO(transaction: transaction)
                if let old = byID[dto.id] {
                    // DOM-22: a restored copy cannot resurrect purged source text.
                    if old.rawMessage == nil { dto.clearRawMessage() }
                    if transaction.originalAmount == nil {
                        dto.originalAmountMinor = old.originalAmountMinor
                        dto.originalCurrencyCode = old.originalCurrencyCode
                        dto.originalCurrencyScale = old.originalCurrencyScale
                    }
                }
                context.insert(dto)
            }
        }
        try context.save()
        Self.bumpEpoch()
    }

    func update(_ transaction: Transaction) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        try validateAccounts([transaction.accountId], in: context)
        guard let dto = try fetchDTO(id: transaction.id, in: context) else {
            throw TransactionStoreError.notFound(transaction.id)
        }
        dto.update(from: transaction)
        try context.save()
        Self.bumpEpoch()
    }

    func updatePair(_ first: Transaction, _ second: Transaction,
                    ifUnchangedFrom originalFirst: Transaction, and originalSecond: Transaction) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        guard first.id == originalFirst.id, second.id == originalSecond.id, first.id != second.id,
              let firstRow = try fetchDTO(id: first.id, in: context),
              let secondRow = try fetchDTO(id: second.id, in: context),
              Self.matchesPersistedSnapshot(firstRow.domainModel, originalFirst),
              Self.matchesPersistedSnapshot(secondRow.domainModel, originalSecond) else {
            throw TransactionStoreError.stalePair
        }
        let firstAccount = first.accountId
        let secondAccount = second.accountId
        let unassigned = IngestionComposition.unassignedAccountId
        guard firstAccount != secondAccount, firstAccount != unassigned, secondAccount != unassigned else {
            throw TransactionStoreError.stalePair
        }
        let activeAccounts = #Predicate<AccountDTO> {
            ($0.id == firstAccount || $0.id == secondAccount) && !$0.isArchived
        }
        guard try context.fetchCount(FetchDescriptor(predicate: activeAccounts)) == 2 else {
            throw TransactionStoreError.stalePair
        }
        firstRow.update(from: first)
        secondRow.update(from: second)
        try context.save()
        Self.bumpEpoch()
    }

    static func matchesPersistedSnapshot(_ current: Transaction, _ snapshot: Transaction) -> Bool {
        current == snapshot
            && current.tags == snapshot.tags
            && current.fieldProvenance == snapshot.fieldProvenance
            && current.isSampleData == snapshot.isSampleData
    }

    /// Batch update: fetches all affected rows in one `id IN (…)` descriptor, mutates them,
    /// and saves **once** (PERF-22). Missing ids are skipped (not an error) so a stale selection
    /// degrades gracefully. Returns the ids that were actually found and updated.
    @discardableResult
    func update(_ transactions: [Transaction]) async throws -> [UUID] {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        guard !transactions.isEmpty else { return [] }
        let byId = Dictionary(transactions.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let ids = Set(byId.keys)
        let context = ModelContext(modelContainer)
        try validateAccounts(Set(byId.values.map(\.accountId)), in: context)
        let existing = try fetchDTOs(ids: ids, in: context)
        for dto in existing {
            if let transaction = byId[dto.id] {
                dto.update(from: transaction)
            }
        }
        try context.save()
        Self.bumpEpoch()
        return existing.map(\.id)
    }

    /// Batch upsert: fetches existing ids once with an `id IN (…)` predicate, updates rows that
    /// already exist and inserts the rest, then saves **once** (PERF-26). Eliminates the per-row
    /// existence query + per-row `save()` of a clean-install restore / large sync apply.
    func upsert(_ transactions: [Transaction]) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        guard !transactions.isEmpty else { return }
        let byId = Dictionary(transactions.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let ids = Set(byId.keys)
        let context = ModelContext(modelContainer)
        try validateAccounts(Set(byId.values.map(\.accountId)), in: context)
        let existing = try fetchDTOs(ids: ids, in: context)
        var existingIds = Set<UUID>()
        for dto in existing {
            existingIds.insert(dto.id)
            if let transaction = byId[dto.id] {
                dto.update(from: transaction)
            }
        }
        for (id, transaction) in byId where !existingIds.contains(id) {
            autoreleasepool {  // PE-079: reclaim bridging temporaries across the bulk-restore batch.
                let dto = TransactionDTO(transaction: transaction)
                context.insert(dto)
            }
        }
        try context.save()
        Self.bumpEpoch()
    }

    func delete(id: UUID) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        guard let dto = try fetchDTO(id: id, in: context) else {
            throw TransactionStoreError.notFound(id)
        }
        try SyncDeletionIntent.record([id], in: context)
        context.delete(dto)
        try context.save()
        Self.bumpEpoch()
    }

    /// J1-10: batch delete — fetches the affected rows in one `id IN (…)` descriptor, deletes them, and
    /// saves **once**, mirroring `update(_:[Transaction])`'s single-fetch/single-save shape instead of a
    /// per-row fetch+delete+save (each its own fsync). Missing ids are skipped (not an error), matching
    /// the batch update's graceful-degradation contract. Returns the ids actually found and deleted.
    @discardableResult
    func delete(ids: [UUID]) async throws -> [UUID] {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        guard !ids.isEmpty else { return [] }
        let existing = try fetchDTOs(ids: Set(ids), in: context)
        try SyncDeletionIntent.record(existing.map(\.id), in: context)
        for dto in existing { context.delete(dto) }
        try context.save()
        Self.bumpEpoch()
        return existing.map(\.id)
    }

    /// Erase every transaction in one batch delete (SEC#30 right-to-erasure / account deletion). Used by
    /// the local-data wipe; a single SQLite delete + save rather than per-row.
    ///
    /// PF-H: also mints a FRESH `storeUUID` (`bumpEpoch(resetIdentity: true)`) — a full erasure starts a
    /// new "store lifetime", so a lingering stale checkpoint can never coincidentally re-validate against
    /// unrelated post-wipe data purely because the epoch counter happened to reach the same integer again.
    func deleteAll() async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        try SyncDeletionIntent.clear(in: context)
        try context.delete(model: TransactionDTO.self)
        try context.save()
        Self.bumpEpoch(resetIdentity: true)
        if !DurabilityWriteGate.restoreWriter {
            try CaptureClaimJournal.clear(in: modelContainer)
        }
    }

    /// Retention control: clear the raw source text but keep the transaction row.
    func deleteRawMessage(id: UUID) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        guard let dto = try fetchDTO(id: id, in: context) else {
            throw TransactionStoreError.notFound(id)
        }
        dto.clearRawMessage()
        try context.save()
    }

    // MARK: - Reads

    func fetch(id: UUID) async throws -> Transaction? {
        let context = ModelContext(modelContainer)
        return try fetchDTO(id: id, in: context).map(\.domainModel)
    }

    /// Fetch multiple transactions by id in a single `id IN (…)` query (PERF-24/PERF-25/PERF-26).
    /// Order is not guaranteed; callers that need a lookup should build a map from the result.
    func fetch(ids: [UUID]) async throws -> [Transaction] {
        let context = ModelContext(modelContainer)
        return try fetchDTOs(ids: Set(ids), in: context).map(\.domainModel)
    }

    func fetchAll() async throws -> [Transaction] {
        try await fetch(query: TransactionQuery())
    }

    func fetch(query: TransactionQuery) async throws -> [Transaction] {
        let context = ModelContext(modelContainer)
        var descriptor = FetchDescriptor<TransactionDTO>(
            predicate: Self.predicate(for: query),
            // Newest-first, tie-broken by createdAt then UUID — sorted by SQLite, backed by the date index
            // (PERF-11), so windowed screens read only the top rows rather than the whole store.
            sortBy: [
                SortDescriptor(\.date, order: .reverse),
                SortDescriptor(\.createdAt, order: .reverse),
                SortDescriptor(\.id, order: .reverse)
            ]
        )
        // Account/category/date **and** confidence-level membership are pushed into SQLite (PERF-02,
        // PERF-11): `predicate(for:)` splits the allowed confidence levels into equality cases so the
        // whole filter is index/SQL-backed rather than an `IN (…)` array clause that blows the iOS-17
        // predicate type-checker. NF-005's text/amount/direction (searchText/min/maxAmountMinor/
        // direction) still filter in memory — substring/`contains` over optional text columns is not
        // reliably expressible in `#Predicate` — so the SQL `fetchLimit` is only safe when *no*
        // in-memory filter is active; otherwise it could drop rows the in-memory pass would have kept.
        let needsInMemoryFilter = query.hasTextAmountDirectionFilter
        if let limit = query.limit, !needsInMemoryFilter {
            descriptor.fetchLimit = limit
        }
        var dtos = try context.fetch(descriptor)
        if needsInMemoryFilter {
            dtos = dtos.filter { query.matchesTextAmountDirection($0.domainModel) }
            if let limit = query.limit { dtos = Array(dtos.prefix(limit)) }
        }
        return dtos.map(\.domainModel)
    }

    /// PERF-31 / PERF-041/045/070/071 — projection-only read for analytic/dashboard/balance paths that
    /// consume **only** the columns in `TransactionDTO.analyticProperties`
    /// (id/account/amount/currency/scale/direction/date/category). Setting `descriptor.propertiesToFetch`
    /// faults the large `rawMessage` source text (and `note`) out of the bulk scan, so a whole-table
    /// analytic load stops decoding the biggest column for every row. Predicate, sort, and `fetchLimit`
    /// are identical to `fetch(query:)`, so the row set matches exactly — only the materialized columns
    /// differ.
    ///
    /// The projection deliberately omits `merchantName`/`note`/`rawMessage`/`location`/tags/reference, so
    /// it can NOT satisfy the NF-005 text/amount/direction in-memory filter (`matchesTextAmountDirection`
    /// reads those). When such a filter is active, fall back to a full (non-projected) fetch and apply the
    /// same in-memory pass as `fetch(query:)`, then map the surviving DTOs to their `analyticRow` — so the
    /// result stays correct, just without the projection's I/O saving in that rarer, search-active case.
    func fetchAnalyticRows(query: TransactionQuery) async throws -> [TransactionAnalyticRow] {
        let context = ModelContext(modelContainer)
        // Newest-first, tie-broken by createdAt then UUID — same order (and date index) as `fetch(query:)`.
        let sortBy = [
            SortDescriptor(\TransactionDTO.date, order: .reverse),
            SortDescriptor(\TransactionDTO.createdAt, order: .reverse),
            SortDescriptor(\TransactionDTO.id, order: .reverse)
        ]
        let needsInMemoryFilter = query.hasTextAmountDirectionFilter
        if needsInMemoryFilter {
            // The NF-005 filter reads columns the projection omits, so fetch full rows (no
            // `propertiesToFetch`), filter in memory, apply the limit, then project — mirroring
            // `fetch(query:)` exactly so the result set is identical.
            let descriptor = FetchDescriptor<TransactionDTO>(
                predicate: Self.predicate(for: query),
                sortBy: sortBy
            )
            var dtos = try context.fetch(descriptor)
            dtos = dtos.filter { query.matchesTextAmountDirection($0.domainModel) }
            if let limit = query.limit { dtos = Array(dtos.prefix(limit)) }
            return dtos.map(\.analyticRow)
        }
        var descriptor = FetchDescriptor<TransactionDTO>(
            predicate: Self.predicate(for: query),
            sortBy: sortBy
        )
        // Only fault in the analytic columns — `rawMessage`/`note` stay out of the scan (PERF-31).
        descriptor.propertiesToFetch = TransactionDTO.analyticProperties
        if let limit = query.limit { descriptor.fetchLimit = limit }
        return try context.fetch(descriptor).map(\.analyticRow)
    }

    /// PERF-069 / PERF-299 — count matching rows without hydrating them. When only the SQL-pushable
    /// predicates are set (account/category/date/confidence/uncategorized), `ModelContext.fetchCount`
    /// runs a `SELECT COUNT(*)` — no row materialization, no domain-model mapping. If an NF-005
    /// text/amount/direction filter is active (which `fetch(query:)` applies in memory), fall back to
    /// fetching and counting so the count matches `fetch(query:).count` exactly.
    func count(query: TransactionQuery) async throws -> Int {
        guard !query.hasTextAmountDirectionFilter else {
            return try await fetch(query: query).count
        }
        let descriptor = FetchDescriptor<TransactionDTO>(predicate: Self.predicate(for: query))
        let total = try modelContext.fetchCount(descriptor)
        // Honor an explicit `limit` so the count never exceeds the bounded result `fetch(query:)` returns.
        if let limit = query.limit { return min(total, limit) }
        return total
    }

    // MARK: - Private helpers

    /// Builds a `#Predicate` from the populated query fields so SQLite does the account/category/date
    /// **and confidence-level** filtering. Capture raw strings once to keep compound
    /// predicates small enough for the SwiftData macro to type-check with all three sort keys.
    private static func predicate(for query: TransactionQuery) -> Predicate<TransactionDTO>? {
        let from = query.from ?? Date(timeIntervalSinceReferenceDate: -.greatestFiniteMagnitude)
        let hasFrom = query.from != nil
        let to = query.to ?? Date(timeIntervalSinceReferenceDate: .greatestFiniteMagnitude)
        let hasTo = query.to != nil

        // Confidence-level membership → per-level flags. When no max is set all levels are allowed,
        // so the clause is a tautology and does not filter.
        let allowed = query.maxConfidenceLevel.map(confidenceLevels(upTo:)) ?? [.high, .medium, .low]
        let hasConfidence = query.maxConfidenceLevel != nil
        let rawLevels = allowed.map(\.rawValue)

        // perf-12 — "only uncategorized" (`categoryId == nil`) is a clean equality, so it's pushed into
        // SQL alongside the other predicates. It only applies when no explicit categoryId filter is set
        // (an explicit non-nil category already excludes uncategorized rows).
        let onlyUncategorized = query.onlyUncategorized

        // J1-01/J1-02 — keyset cursor: strictly older than `(cursorDate, cursorCreatedAt, cursorID)` in the same
        // `date desc, createdAt desc, id desc` order the store sorts by, so a page fetch never re-reads a row an
        // earlier page already delivered. Sentinel defaults are inert while `hasCursor` is false.
        let hasCursor = query.cursor != nil
        let cursorDate = query.cursor?.date ?? .distantPast
        let cursorCreatedAt = query.cursor?.createdAt ?? .distantPast
        let cursorID = query.cursor?.id ?? UUID() // inert when hasCursor is false

        switch (query.accountId, query.categoryId) {
        case let (account?, category?):
            return #Predicate<TransactionDTO> { dto in
                dto.accountId == account
                && dto.categoryId == category
                && dto.date >= from
                && dto.date <= to
                && (!hasConfidence || rawLevels.contains(dto.confidenceLevelRaw))
                && (!hasCursor
                    || dto.date < cursorDate
                    || (dto.date == cursorDate && (dto.createdAt < cursorCreatedAt
                        || (dto.createdAt == cursorCreatedAt && dto.id < cursorID))))
            }
        case let (account?, nil):
            return #Predicate<TransactionDTO> { dto in
                dto.accountId == account
                && (!onlyUncategorized || dto.categoryId == nil)
                && dto.date >= from
                && dto.date <= to
                && (!hasConfidence || rawLevels.contains(dto.confidenceLevelRaw))
                && (!hasCursor
                    || dto.date < cursorDate
                    || (dto.date == cursorDate && (dto.createdAt < cursorCreatedAt
                        || (dto.createdAt == cursorCreatedAt && dto.id < cursorID))))
            }
        case let (nil, category?):
            return #Predicate<TransactionDTO> { dto in
                dto.categoryId == category
                && dto.date >= from
                && dto.date <= to
                && (!hasConfidence || rawLevels.contains(dto.confidenceLevelRaw))
                && (!hasCursor
                    || dto.date < cursorDate
                    || (dto.date == cursorDate && (dto.createdAt < cursorCreatedAt
                        || (dto.createdAt == cursorCreatedAt && dto.id < cursorID))))
            }
        case (nil, nil):
            // No account/category filter. When there is also no date window, confidence bound,
            // uncategorized flag, or cursor, return nil so SwiftData fetches the whole (sorted) table.
            guard hasFrom || hasTo || hasConfidence || onlyUncategorized || hasCursor else { return nil }
            return #Predicate<TransactionDTO> { dto in
                (!onlyUncategorized || dto.categoryId == nil)
                && dto.date >= from
                && dto.date <= to
                && (!hasConfidence || rawLevels.contains(dto.confidenceLevelRaw))
                && (!hasCursor
                    || dto.date < cursorDate
                    || (dto.date == cursorDate && (dto.createdAt < cursorCreatedAt
                        || (dto.createdAt == cursorCreatedAt && dto.id < cursorID))))
            }
        }
    }

    private func fetchDTO(id: UUID, in context: ModelContext) throws -> TransactionDTO? {
        var descriptor = FetchDescriptor<TransactionDTO>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    /// Fetch matching IDs in bounded batches to respect SQLite parameter limits.
    private func fetchDTOs(ids: Set<UUID>, in context: ModelContext) throws -> [TransactionDTO] {
        guard !ids.isEmpty else { return [] }
        if ids.count > 500 {
            let all = Array(ids)
            var result: [TransactionDTO] = []
            for start in stride(from: 0, to: all.count, by: 500) {
                let batch = Set(all[start..<min(start + 500, all.count)])
                result += try fetchDTOs(ids: batch, in: context)
            }
            return result
        }
        let descriptor = FetchDescriptor<TransactionDTO>(
            predicate: #Predicate { ids.contains($0.id) }
        )
        return try context.fetch(descriptor)
    }

    private static func confidenceLevels(upTo max: ConfidenceLevel) -> Set<ConfidenceLevel> {
        switch max {
        case .high:   return [.high, .medium, .low]
        case .medium: return [.medium, .low]
        case .low:    return [.low]
        }
    }

    // MARK: - PF-H — checkpoint identity/epoch (invalidation for BalanceService's running-total cache)

    /// PF-H — read-only: the store's identity + current mutation counter, minting a fresh identity on
    /// first call if none exists yet. Never mutates the counter itself.
    func checkpointIdentity() async -> (storeUUID: UUID, epoch: Int64) {
        // Serialize with other store actors and extensions. If a restore owns the
        // container, return an uncachable identity rather than validating a prior epoch.
        let lease: Int32?
        do { lease = try DurabilityWriteGate.beginWrite(in: modelContainer) }
        catch { return (UUID(), -1) }
        defer { DurabilityWriteGate.endWrite(lease) }
        let state = Self.loadOrCreateMutationState()
        return (state.storeUUID, state.epoch)
    }

    /// Bump the mutation counter after a write commits (PF-H design: written only AFTER the store
    /// mutation, on this actor — never before, never speculatively). `resetIdentity` additionally mints a
    /// FRESH `storeUUID` — used only by `deleteAll()` (SEC#30 right-to-erasure): erasing every transaction
    /// starts a new "store lifetime", so a stale checkpoint can never coincidentally re-validate against
    /// the wrong data purely because the epoch counter happened to reach the same integer again.
    static func bumpEpoch(resetIdentity: Bool = false) {
        var state = resetIdentity ? StoreMutationState(storeUUID: UUID(), epoch: 0) : loadOrCreateMutationState()
        if state.epoch == .max { state = StoreMutationState(storeUUID: UUID(), epoch: 0) }
        state.epoch += 1
        saveMutationState(state)
    }

    private static func loadOrCreateMutationState() -> StoreMutationState {
        let url = Self.mutationStateFileURL
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(StoreMutationState.self, from: data) {
            return decoded
        }
        let fresh = StoreMutationState(storeUUID: UUID(), epoch: 0)
        saveMutationState(fresh)
        return fresh
    }

    private static func saveMutationState(_ state: StoreMutationState) {
        let url = Self.mutationStateFileURL
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        } catch {
            // The ledger commit already succeeded. Do not leave a former epoch's
            // derived balance eligible for reuse if the sidecar could not advance.
            BalanceCheckpointStore.clear()
        }
    }
}

/// PF-I — declares the analytic-projection conformance already implemented above (`fetchAnalyticRows`),
/// so callers can cast `env.repository as? any AnalyticProjectingTransactionRepository` and take the
/// lightweight PERF-31 path instead of a full `fetchAll()`. Mirrors how `BatchUpdatingTransactionRepository`
/// / `BatchDeletingTransactionRepository` conformance is declared elsewhere.
extension TransactionStore: AnalyticProjectingTransactionRepository {}

/// PF-H — declares the checkpoint-identity conformance (`checkpointIdentity()` above) so
/// `BalanceService.checkpointedAccountBalances` can cast `repository as? any BalanceCheckpointIdentitySource`
/// and take the fast, transaction-fetch-free path. Mirrors the `AnalyticProjectingTransactionRepository`
/// opt-in pattern immediately above.
extension TransactionStore: BalanceCheckpointIdentitySource {}

/// PF-H — the store's stable identity plus a monotonic counter bumped on every balance-affecting mutation.
/// Persisted OUTSIDE the SwiftData container (a tiny sibling JSON file) so it survives lightweight
/// migrations untouched, yet lives alongside the real database — deliberately NOT excluded from backup,
/// so a genuine device restore brings the SAME identity back together with the SAME (restored)
/// transactions, keeping the two self-consistent. (The `BalanceCheckpoint` cache itself IS backup-excluded
/// — see `BalanceCheckpointStore` — so a restore always finds it simply absent, which is already a safe
/// "recompute" state; the identity here exists to catch the rarer in-app "the store itself was
/// wiped/replaced while an old checkpoint lingered" case — see `deleteAll()`.)
struct StoreMutationState: Codable, Equatable, Sendable {
    var storeUUID: UUID
    var epoch: Int64
}

extension TransactionStore {
    /// Test-only override (`@testable`) so parallel/successive test runs never share the real on-device
    /// file. `nil` (the shipping default) resolves to the real Application Support location.
    nonisolated(unsafe) static var mutationStateFileURLOverride: URL?

    nonisolated static var mutationStateFileURL: URL {
        if let override = mutationStateFileURLOverride { return override }
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("store-mutation-state.json")
    }
}
