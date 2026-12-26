import Foundation
import SwiftData

/// A device reset invalidates the whole mirror, never individual server rows. The binding lives
/// separately so losing just the cursor cannot reassign a ledger to another signed-in user.
public final class SyncRecovery: @unchecked Sendable {
    static let shared = SyncRecovery(url: SyncFileLocations.applicationSupportFile(SyncFileLocations.recoveryFileName))
    private struct State: Codable {
        var generation = UUID()
        var owner: UUID?
        var resetAt: Date?
        var suspended = false
    }

    private let url: URL?
    private let lock = NSLock()
    private var memory = State()
    private var resetting = false
    private var mutations = 0

    init(url: URL?) { self.url = url }

    // All state I/O happens under the same lock. A protected, unreadable or malformed marker
    // is an error, never permission to start over with a new identity.
    private func read() throws -> State {
        guard let url else { return memory }
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile {
            let initial = State()
            try write(initial)
            return initial
        }
    }

    private func write(_ state: State) throws {
        guard var file = url else { memory = state; return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }

    var isSuspended: Bool {
        lock.withLock { (try? read().suspended) ?? true }
    }

    func generation() throws -> UUID { try lock.withLock { try read().generation } }

    func begin(owner: UUID?) throws -> (generation: UUID, resetAt: Date?) {
        try lock.withLock {
            var state = try read()
            guard !state.suspended, !resetting else { throw SyncError.recoverySuspended }
            if let bound = state.owner, bound != owner { throw SyncError.identityChanged }
            if state.owner == nil, let owner {
                state.owner = owner
                try write(state)
            }
            return (state.generation, state.resetAt)
        }
    }

    func validate(_ generation: UUID, acquire: Bool = false) throws {
        try Task.checkCancellation()
        try lock.withLock {
            let state = try read()
            guard !resetting, !state.suspended, state.generation == generation else {
                throw SyncError.recoverySuspended
            }
            if acquire { mutations += 1 }
        }
    }

    func release() { lock.withLock { mutations -= 1 } }

    private func invalidate() throws {
        var state = try read()
        state.generation = UUID()
        state.suspended = true
        state.resetAt = Date()
        try write(state)
    }

    private func purgeMirror() throws {
        guard let url, url.lastPathComponent == SyncFileLocations.recoveryFileName else { return }
        for name in [SyncFileLocations.syncStateFileName, SyncFileLocations.recoverableDeletionsFileName] {
            do { try FileManager.default.removeItem(at: url.deletingLastPathComponent().appendingPathComponent(name)) }
            catch CocoaError.fileNoSuchFile { continue }
        }
    }

    /// Cold start only. A running store needs the draining variant below.
    func suspend() throws {
        try lock.withLock {
            guard !resetting, mutations == 0 else { throw SyncError.recoverySuspended }
            try invalidate()
            try purgeMirror()
        }
    }

    func withReset<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try lock.withLock {
            guard !resetting else { throw SyncError.recoverySuspended }
            try invalidate()
            resetting = true
        }
        defer { lock.withLock { resetting = false } }
        // No network request owns a lease. Only drain local critical sections, before taking
        // the restore gate, so neither the UI nor the restore writer can deadlock with sync.
        while lock.withLock({ mutations != 0 }) { try await Task.sleep(nanoseconds: 1_000_000) }
        try purgeMirror()
        return try await work()
    }

    func resume() throws {
        try lock.withLock {
            guard !resetting, mutations == 0 else { throw SyncError.recoverySuspended }
            var state = try read()
            guard state.suspended else { return }
            try purgeMirror()
            state.suspended = false
            try write(state)
        }
    }
}

/// Stored in the same ModelContext.save as an individual or batch removal. No ledger content.
/// A later delete of the same ID has a different revision, so an old ACK cannot consume it.
@Model
final class SyncDeletionIntent {
    @Attribute(.unique) var id: UUID
    var revision: UUID
    var generation: UUID?

    init(id: UUID, generation: UUID?) {
        self.id = id
        revision = UUID()
        self.generation = generation
    }

    static func record(_ ids: [UUID], in context: ModelContext) throws {
        guard !DurabilityWriteGate.restoreWriter, SyncAttempt.current == nil,
              context.container.schema.entitiesByName["SyncDeletionIntent"] != nil else { return }
        let persistent = context.container.configurations.contains { !$0.isStoredInMemoryOnly }
        let generation = persistent ? try SyncRecovery.shared.generation() : nil
        for id in Set(ids) { context.insert(SyncDeletionIntent(id: id, generation: generation)) }
    }

    static func clear(in context: ModelContext) throws {
        guard context.container.schema.entitiesByName["SyncDeletionIntent"] != nil else { return }
        try context.delete(model: SyncDeletionIntent.self)
    }
}

/// A token is captured before the first await and follows the request through retries.
struct SyncAttempt: Sendable {
    @TaskLocal static var current: SyncAttempt?
    let recovery: SyncRecovery
    let generation: UUID
    let resetAt: Date?
    let rights: LegacyServiceRights?
    let isCurrent: @MainActor @Sendable () -> Bool

    func check(upload: Bool = false) async throws {
        if let rights {
            guard await isCurrent() else { throw SyncError.identityChanged }
            guard rights.remoteDownload, !upload || rights.canUpload(at: Date()) else { throw SyncError.notEntitled }
        }
        try recovery.validate(generation)
    }
}

extension TransactionStore {
    func deletionRevisions(in generation: UUID, ids: Set<UUID>? = nil) throws -> [UUID: UUID] {
        guard modelContainer.schema.entitiesByName["SyncDeletionIntent"] != nil else { return [:] }
        let context = ModelContext(modelContainer)
        var descriptor = FetchDescriptor<SyncDeletionIntent>()
        if let ids {
            guard !ids.isEmpty else { return [:] }
            descriptor.predicate = #Predicate<SyncDeletionIntent> { ids.contains($0.id) }
        }
        let rows = try context.fetch(descriptor)
        let persistent = modelContainer.configurations.contains { !$0.isStoredInMemoryOnly }
        return Dictionary(uniqueKeysWithValues: rows.filter { !persistent || $0.generation == generation }
            .map { ($0.id, $0.revision) })
    }

    func acknowledgeDeletions(_ revisions: [UUID: UUID]) throws {
        guard !revisions.isEmpty else { return }
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        for row in try context.fetch(FetchDescriptor<SyncDeletionIntent>()) where revisions[row.id] == row.revision {
            context.delete(row)
        }
        if let scope = SyncAttempt.current { try scope.recovery.validate(scope.generation) }
        try context.save()
    }
}

/// Read the page's IDs only. Re-read under the writer lease before applying any change, so
/// edits between conflict resolution and save invalidate the entire page and keep its cursor.
struct SyncPageChanges: Sendable {
    var accounts: [UUID: Account] = [:]
    var transactions: [UUID: Transaction] = [:]
    var deletedTransactions: Set<UUID> = []
}

extension AccountStore {
    func syncAccounts(ids: Set<UUID>) throws -> [Account] {
        let context = ModelContext(modelContainer)
        return try Self.syncRows(ids, in: context).map(\.domainModel)
    }

    static func syncRows(_ ids: Set<UUID>, in context: ModelContext) throws -> [AccountDTO] {
        var rows: [AccountDTO] = []
        let keys = Array(ids)
        for start in stride(from: 0, to: keys.count, by: 500) {
            let batch = Set(keys[start..<min(start + 500, keys.count)])
            let predicate = #Predicate<AccountDTO> { batch.contains($0.id) && $0.removedAt == nil }
            rows += try context.fetch(FetchDescriptor(predicate: predicate))
        }
        return rows
    }
}

extension TransactionStore {
    func applySyncPage(_ changes: SyncPageChanges, accounts: [UUID: Account],
                       transactions: [UUID: Transaction], accountIDs: Set<UUID>,
                       transactionIDs: Set<UUID>) throws {
        guard let scope = SyncAttempt.current else { throw SyncError.notEntitled }
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        let accountRows = try AccountStore.syncRows(accountIDs, in: context)
        let byAccount = Dictionary(uniqueKeysWithValues: accountRows.map { ($0.id, $0) })
        let predicate = #Predicate<TransactionDTO> { transactionIDs.contains($0.id) }
        var rows: [TransactionDTO] = []
        if !transactionIDs.isEmpty { rows = try context.fetch(FetchDescriptor(predicate: predicate)) }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        guard byAccount.mapValues(\.domainModel) == accounts,
              byID.count == transactions.count,
              rows.allSatisfy({ row in
                  guard let before = transactions[row.id] else { return false }
                  return Self.matchesPersistedSnapshot(row.domainModel, before)
              }) else { throw SyncError.busy }

        let changed = Set(changes.accounts.keys)
        if !changed.isEmpty {
            let removed = #Predicate<AccountDTO> { $0.removedAt != nil && changed.contains($0.id) }
            guard try context.fetchCount(FetchDescriptor(predicate: removed)) == 0 else { throw SyncError.busy }
        }
        for (id, account) in changes.accounts {
            if let row = byAccount[id] {
                if row.domainModel.currency != account.currency {
                    let linked = #Predicate<TransactionDTO> { $0.accountId == id }
                    guard try context.fetchCount(FetchDescriptor(predicate: linked)) == 0 else {
                        throw AccountStoreError.linkedAccount
                    }
                }
                row.update(from: account)
            } else { context.insert(AccountDTO(account: account)) }
        }
        for (id, transaction) in changes.transactions {
            guard accounts[transaction.accountId] != nil || changes.accounts[transaction.accountId] != nil else {
                throw TransactionStoreError.removedAccount
            }
            if let row = byID[id] {
                let provenance = row.fieldProvenanceData
                row.update(from: transaction)
                row.fieldProvenanceData = provenance
            } else { context.insert(TransactionDTO(transaction: transaction)) }
        }
        for id in changes.deletedTransactions {
            if let row = byID[id] { context.delete(row) }
        }
        try scope.recovery.validate(scope.generation)
        if context.hasChanges {
            try context.save()
            Self.bumpEpoch()
        }
    }
}
