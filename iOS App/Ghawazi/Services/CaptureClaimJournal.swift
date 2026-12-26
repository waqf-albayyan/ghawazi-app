import Foundation
import SwiftData

/// The index contains digests and local row IDs only. Its entries are *hints*: even a
/// durable reservation cannot suppress a retry without a corresponding transaction.
/// Writers hold the same cross-process lease as restore and account removal throughout
/// the reservation, SwiftData save and acknowledgement. Never await inside this lease.
enum CaptureClaimJournal {
    enum Boundary: CaseIterable, Sendable { case beforeClaim, claimed, inserted, emitted, acknowledged }
    @TaskLocal static var interruptAt: Boundary?
    @TaskLocal static var recoveryID: UUID?

    struct Input {
        let transaction: Transaction
        let key: String
        let signature: String?
        let content: String?
        let source: ImportSource
        let legacyHit: Bool
        let explicit: Bool
    }

    struct CommitResult {
        var inserted: Set<UUID> = []
        // Input ID to previously committed row, only for exact source or Keep ID.
        // A fuzzy cross-source match never proves a staged operation completed.
        var previous: [UUID: Transaction] = [:]
    }

    private struct Entry: Codable {
        let id: UUID
        let key: String
        let signature: String?
        let content: String?
        let source: ImportSource

        func matches(_ input: Input) -> Bool {
            key == input.key || (signature != nil && signature == input.signature)
                || (source != input.source && content != nil && content == input.content)
        }
    }

    private struct Index: Codable {
        var generation: UUID?
        var confirmed: [Entry] = []
        var pending: [Entry] = []
    }

    // In-memory containers have no file URL of their own. Never share entries between
    // tests or a demo and the real ledger. Access only under DurabilityWriteGate.
    private final class Memory: @unchecked Sendable {
        let indexes = NSMapTable<ModelContainer, NSData>.weakToStrongObjects()
    }
    private static let memory = Memory()

    private static func journalURL(_ container: ModelContainer) -> URL? {
        container.configurations.first(where: { !$0.isStoredInMemoryOnly })?.url
            .appendingPathExtension("capture-claims")
    }

    /// Capture identity before parser/OCR review awaits. The existing mutation
    /// state changes identity on a full ledger replacement, not on normal writes.
    static func generation(for repository: any TransactionRepository) async throws -> UUID? {
        guard let store = repository as? TransactionStore, journalURL(store.modelContainer) != nil else { return nil }
        let token = await store.checkpointIdentity()
        guard token.epoch >= 0 else { throw TransactionStoreError.stalePosting }
        return token.storeUUID
    }

    static func validate(_ generation: UUID?) throws {
        guard let generation else { return }
        let data = try Data(contentsOf: TransactionStore.mutationStateFileURL)
        guard try JSONDecoder().decode(StoreMutationState.self, from: data).storeUUID == generation else {
            throw TransactionStoreError.stalePosting
        }
    }

    /// Called by the clear owner under its existing write lease, without
    /// recursively acquiring the gate.
    static func clear(in container: ModelContainer) throws {
        if let url = journalURL(container) {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile {}
        } else {
            memory.indexes.removeObject(forKey: container)
        }
    }

    private static func load(_ container: ModelContainer, url: URL?) throws -> Index {
        let data: Data
        if let url {
            do { data = try Data(contentsOf: url) }
            catch CocoaError.fileReadNoSuchFile { return Index() }
        } else if let bytes = memory.indexes.object(forKey: container) {
            data = bytes as Data
        } else { return Index() }
        return try JSONDecoder().decode(Index.self, from: data)
    }

    private static func save(_ index: Index, container: ModelContainer, url: URL?) throws {
        let data = try JSONEncoder().encode(index)
        if var url {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try url.setResourceValues(attributes)
        } else {
            memory.indexes.setObject(data as NSData, forKey: container)
        }
    }

    private static func checkpoint(_ boundary: Boundary) throws {
        if interruptAt == boundary { throw CancellationError() }
    }

    static func row(_ id: UUID, in context: ModelContext) throws -> Transaction? {
        var query = FetchDescriptor<TransactionDTO>(predicate: #Predicate<TransactionDTO> { $0.id == id })
        query.fetchLimit = 1
        return try context.fetch(query).first?.domainModel
    }

    private static func acknowledge(_ index: inout Index, in context: ModelContext) throws {
        for entry in index.pending {
            guard let stored = try row(entry.id, in: context) else { continue }
            index.confirmed.append(entry)
            // An interruption after emit must not publish the same event twice.
            if stored.status.affectsBalance, TransactionLandedEventStore.isEnabled(),
               !TransactionLandedEventStore.load().contains(where: { $0.transactionId == stored.id }) {
                TransactionLandedEventStore.emit(transaction: stored, at: stored.createdAt)
            }
        }
        index.pending.removeAll()
        index.confirmed = Array(index.confirmed.suffix(DuplicateLedger.defaultMaxEntries))
    }

    /// Legacy ledgers recorded keys without outcome IDs. Require matching evidence.
    /// Purged text is never reconstructed or restored. A same-amount guess alone
    /// cannot identify a transaction.
    private static func legacyMatch(_ input: Input, in context: ModelContext) throws -> Bool {
        guard input.legacyHit else { return false }
        let tx = input.transaction
        let amount = tx.amount.amountMinor
        let filter = #Predicate<TransactionDTO> { $0.amountMinor == amount }
        return try context.fetch(FetchDescriptor(predicate: filter)).contains { dto in
            let previous = dto.domainModel
            guard previous.status.affectsBalance, previous.amount == tx.amount,
                  previous.direction == tx.direction else { return false }
            if let raw = previous.rawMessage, DuplicateDetector.digest(raw) == input.key { return true }
            if let prior = previous.merchantName, let current = tx.merchantName,
               DuplicateDetector.digest(prior) != DuplicateDetector.digest(current) { return false }
            return input.signature != nil && previous.accountId == tx.accountId
                && abs(previous.date.timeIntervalSince(tx.date)) < 1
        }
    }

    static func commit(_ inputs: [Input], in container: ModelContainer, generation: UUID?) throws -> CommitResult {
        var result = CommitResult()
        guard !inputs.isEmpty else { return result }
        let lease = try DurabilityWriteGate.beginWrite(in: container)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try validate(generation)
        let url = journalURL(container)
        var index = try load(container, url: url)
        if index.generation != generation {
            // Restored rows may still match confirmed IDs, but replaying a
            // former ledger's automation events would be incorrect.
            index.confirmed.append(contentsOf: index.pending)
            index.pending.removeAll()
            index.generation = generation
        }
        if !index.pending.isEmpty {
            try acknowledge(&index, in: context)
            try save(index, container: container, url: url)
        }
        var toInsert: [Transaction] = []
        for input in inputs {
            let tx = input.transaction
            if input.explicit {
                if let saved = try row(tx.id, in: context) {
                    guard saved.accountId == tx.accountId, saved.amount == tx.amount,
                          saved.direction == tx.direction else { throw TransactionStoreError.stalePosting }
                    result.previous[tx.id] = saved
                    continue
                }
            } else {
                if index.pending.contains(where: { $0.matches(input) }) { continue }
                if try index.confirmed.reversed().contains(where: { entry in
                    guard entry.matches(input) else { return false }
                    guard let stored = try row(entry.id, in: context) else { return false }
                    if entry.key == input.key { result.previous[tx.id] = stored }
                    return true
                }) { continue }
                if try legacyMatch(input, in: context) { continue }
                if try ReceiptDecisionService.hasPriorReceipt(for: tx, in: context) { continue }
            }
            if container.schema.entitiesByName["AccountDTO"] != nil {
                let id = tx.accountId
                let filter = #Predicate<AccountDTO> { $0.id == id }
                if let account = try context.fetch(FetchDescriptor(predicate: filter)).first {
                    guard account.removedAt == nil, !account.isArchived else { throw TransactionStoreError.removedAccount }
                    guard account.domainModel.currency == tx.amount.currency || tx.confidence.level == .low else {
                        throw TransactionStoreError.stalePosting
                    }
                } else if id != IngestionComposition.unassignedAccountId || (tx.amount.currency != .omr && tx.confidence.level != .low) {
                    throw TransactionStoreError.stalePosting
                }
            }
            index.pending.append(Entry(id: tx.id, key: input.key, signature: input.signature,
                                       content: input.content, source: input.source))
            result.inserted.insert(tx.id)
            toInsert.append(tx)
        }
        guard !toInsert.isEmpty else { return result }
        try Task.checkCancellation()
        if inputs.contains(where: { $0.explicit }), !DriftCaptureStore.isConsented() {
            throw CancellationError()
        }
        try checkpoint(.beforeClaim)
        try save(index, container: container, url: url)
        try checkpoint(.claimed)
        let retain = DriftCaptureStore.isConsented()
        for var tx in toInsert {
            if !retain { tx.rawMessage = nil }
            context.insert(TransactionDTO(transaction: tx))
        }
        try Task.checkCancellation()
        try context.save()
        TransactionStore.bumpEpoch()
        try checkpoint(.inserted)
        try acknowledge(&index, in: context)
        try checkpoint(.emitted)
        try save(index, container: container, url: url)
        try checkpoint(.acknowledged)
        return result
    }
}
