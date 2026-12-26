import SwiftData
import Foundation

enum AccountStoreError: Error, Equatable {
    case notFound(UUID)
    case staleReview
    case invalidDestination
    case linkedAccount
    case unavailable
}

enum AccountRemovalDestination: Hashable, Sendable {
    case account(Account)
    case unassigned
}

/// Only explicit local removals appear here. A missing row after a reset or restore
/// cannot generate a deletion intent. Sync owns per-identity delivery acknowledgments.
struct AccountRemovalIntent: Identifiable, Equatable, Sendable {
    let id: UUID
    let removedAt: Date
    let movedTo: UUID?
}

enum AccountRemovalStep: CaseIterable, Sendable {
    case readAccounts, readRows, readLinks, move, delete, save
}

/// Read companions without the normal "missing or failed → empty" convenience loaders.
/// Deleting here cannot atomically rewrite another store, so require unlinking there first.
enum AccountCompanions {
    static func file<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: url)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func values<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        switch DefaultsJSON.read(type, forKey: key) {
        case .missing: return nil
        case .value(let value, _): return value
        case .failed(let error): throw error
        }
    }

    static func snapshots() throws -> [BalanceSnapshot] {
        let ledger = try file(BalanceLedger.self, at: BalanceLedgerStore.defaultFileURL)
            ?? values(BalanceLedger.self, key: BalanceLedgerStore.legacyStorageKey)
        return ledger?.snapshots() ?? []
    }

    static func checkReferences(to id: UUID) throws {
        let goals = try values([Goal].self, key: GoalStore.storageKey) ?? []
        let liabilities = try values([Liability].self, key: LiabilityStore.storageKey) ?? []
        let items = try values([RecurringItem].self, key: RecurringStore.storageKey) ?? []
        let key = UserDefaultsAccountMappingStore.defaultStorageKey
        let mappings: [String: String]
        if let saved = try file([String: String].self, at: FileProtectedAccountMappingStore.defaultFileURL) {
            mappings = saved
        } else if let legacy = UserDefaults.standard.object(forKey: key) {
            guard let valid = legacy as? [String: String] else { throw AccountStoreError.unavailable }
            mappings = valid
        } else {
            mappings = [:]
        }
        guard mappings.values.allSatisfy({ UUID(uuidString: $0) != nil }) else {
            throw AccountStoreError.unavailable
        }
        guard !goals.contains(where: { $0.boundAccountID == id }),
              !liabilities.contains(where: { $0.accountId == id }),
              !items.contains(where: { $0.accountId == id }),
              !mappings.values.contains(where: { UUID(uuidString: $0) == id }) else {
            throw AccountStoreError.linkedAccount
        }
    }
}

@ModelActor
actor AccountStore: AccountRepository {
    func insert(_ account: Account) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        let id = account.id
        let removed = #Predicate<AccountDTO> { $0.id == id && $0.removedAt != nil }
        if let marker = try context.fetch(FetchDescriptor(predicate: removed)).first {
            guard DurabilityWriteGate.restoreWriter else { throw AccountStoreError.staleReview }
            marker.update(from: account)
            marker.removedAt = nil
            marker.movedTo = nil
            try context.save()
            return
        }
        context.insert(AccountDTO(account: account))
        try context.save()
    }

    func update(_ account: Account) async throws {
        try change(account, expected: nil)
    }

    func change(_ account: Account, expected: Account?) throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        guard let dto = try fetchDTO(id: account.id, in: context) else {
            throw AccountStoreError.notFound(account.id)
        }
        if let expected, dto.domainModel != expected { throw AccountStoreError.staleReview }
        if account.currency != dto.domainModel.currency, try hasRows(account.id, in: context) {
            throw AccountStoreError.linkedAccount
        }
        dto.update(from: account)
        try context.save()
    }

    /// Repository deletion is for an empty account only. A remote tombstone cannot
    /// implicitly authorize deleting or moving local movements.
    func delete(id: UUID) async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        guard let dto = try fetchDTO(id: id, in: context) else { throw AccountStoreError.notFound(id) }
        guard try !hasRows(id, in: context) else { throw AccountStoreError.linkedAccount }
        context.delete(dto)
        try context.save()
    }

    private func hasRows(_ id: UUID, in context: ModelContext) throws -> Bool {
        guard modelContainer.schema.entitiesByName["TransactionDTO"] != nil else { return false }
        let predicate = #Predicate<TransactionDTO> { $0.accountId == id }
        return try context.fetchCount(FetchDescriptor(predicate: predicate)) != 0
    }

    /// Read both tables under one lease. No suspension between reads or while committing.
    func ledgerSnapshot() throws -> (accounts: [Account], rows: [Transaction]) {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        let accounts = try list(in: context, includeArchived: true)
        let rows = try context.fetch(FetchDescriptor<TransactionDTO>()).map(\.domainModel)
        return (accounts, rows)
    }

    /// The exact reviewed values are the revision tokens. A changed destination, a new
    /// movement, or even a purged raw source invalidates the confirmation.
    @discardableResult
    func removeAccount(
        _ source: Account, destination: AccountRemovalDestination, expectedRows: [Transaction],
        check: @Sendable (AccountRemovalStep) throws -> Void = { _ in }
    ) throws -> Set<UUID> {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }

        try check(.readAccounts)
        let id = source.id
        let inbox = IngestionComposition.unassignedAccountId
        guard source.isArchived, id != inbox,
              let dto = try fetchDTO(id: id, in: context), dto.domainModel == source else {
            throw AccountStoreError.staleReview
        }
        let target: Account
        switch destination {
        case .account(let expected):
            guard expected.id != id, expected.id != inbox, !expected.isArchived,
                  expected.currency == source.currency,
                  try fetchDTO(id: expected.id, in: context)?.domainModel == expected else {
                throw AccountStoreError.invalidDestination
            }
            target = expected
        case .unassigned:
            if expectedRows.isEmpty {
                target = Account(id: inbox, name: "", type: .cash, currency: source.currency)
            } else if let existing = try fetchDTO(id: inbox, in: context)?.domainModel {
                guard !existing.isArchived else { throw AccountStoreError.invalidDestination }
                target = existing
            } else {
                target = Account(id: inbox, name: String(localized: "account.inbox.name", defaultValue: "Inbox"),
                                 type: .cash, currency: .omr)
                context.insert(AccountDTO(account: target))
            }
        }

        try check(.readRows)
        let predicate = #Predicate<TransactionDTO> { $0.accountId == id }
        let rows = try context.fetch(FetchDescriptor(predicate: predicate))
        let expected = Dictionary(expectedRows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard rows.count == expected.count, expected.count == expectedRows.count,
              rows.allSatisfy({ row in
                  guard let snapshot = expected[row.id] else { return false }
                  return TransactionStore.matchesPersistedSnapshot(row.domainModel, snapshot)
              }) else { throw AccountStoreError.staleReview }

        try check(.readLinks)
        let disk = modelContainer.configurations.contains { !$0.isStoredInMemoryOnly }
        let anchors = disk ? try AccountCompanions.snapshots() : []
        if disk { try AccountCompanions.checkReferences(to: id) }
        guard source.openingBalance == nil, !anchors.contains(where: { $0.accountId == id }) else {
            throw AccountStoreError.linkedAccount
        }
        let anchor = BalanceService.latestAnchor(for: target, snapshots: anchors)
        guard expectedRows.allSatisfy({ row in
            row.amount.currency == target.currency
                && (!row.status.affectsBalance || (anchor?.includesMovement(on: row.date) ?? true))
        }) else { throw AccountStoreError.invalidDestination }

        // Check inbound as well as outbound links. A move may never collapse a pair
        // onto one account, put a linked leg in the inbox, or strand a one-way link.
        let linked = #Predicate<TransactionDTO> { $0.linkedTransferId != nil }
        let legs = try context.fetch(FetchDescriptor(predicate: linked))
        let byID = Dictionary(uniqueKeysWithValues: legs.map { ($0.id, $0) })
        for leg in legs {
            guard let peer = leg.linkedTransferId, expected[leg.id] != nil || expected[peer] != nil else { continue }
            guard let other = byID[peer], other.linkedTransferId == leg.id,
                  target.id != inbox, leg.accountId != other.accountId,
                  leg.accountId != target.id, other.accountId != target.id else {
                throw AccountStoreError.linkedAccount
            }
        }

        for row in rows { row.accountId = target.id }
        try check(.move)
        // A redacted marker, committed WITH the moves, rejects a delayed ingest even
        // after relaunch. No balances, names, references or bank data survive here.
        dto.markRemoved(destination: rows.isEmpty ? nil : target.id)
        try check(.delete)
        try Task.checkCancellation()
        try check(.save)
        try context.save()
        TransactionStore.bumpEpoch()
        return Set(expected.keys)
    }

    func removalIntents() throws -> [AccountRemovalIntent] {
        let context = ModelContext(modelContainer)
        let removed = #Predicate<AccountDTO> { $0.removedAt != nil }
        return try context.fetch(FetchDescriptor(predicate: removed)).compactMap { account in
            guard let date = account.removedAt else { return nil }
            return AccountRemovalIntent(id: account.id, removedAt: date, movedTo: account.movedTo)
        }
    }

    func deleteAll() async throws {
        let lease = try DurabilityWriteGate.beginWrite(in: modelContainer)
        defer { DurabilityWriteGate.endWrite(lease) }
        let context = ModelContext(modelContainer)
        try context.delete(model: AccountDTO.self)
        try context.save()
    }

    func fetch(id: UUID) async throws -> Account? {
        try fetchDTO(id: id, in: ModelContext(modelContainer)).map(\.domainModel)
    }

    func fetchAll(includeArchived: Bool) async throws -> [Account] {
        try list(in: ModelContext(modelContainer), includeArchived: includeArchived)
    }

    private func list(in context: ModelContext, includeArchived: Bool) throws -> [Account] {
        let predicate = #Predicate<AccountDTO> { $0.removedAt == nil && (includeArchived || !$0.isArchived) }
        let descriptor = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\.name), SortDescriptor(\.id)])
        return try context.fetch(descriptor).map(\.domainModel)
    }

    private func fetchDTO(id: UUID, in context: ModelContext) throws -> AccountDTO? {
        var descriptor = FetchDescriptor<AccountDTO>(predicate: #Predicate { $0.id == id && $0.removedAt == nil })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}
