// SEC-100: bounded on-device recovery window before a local delete becomes irreversible.
//
// A local delete is otherwise a hard `delete(id:)` on the repository with no undo: the row is gone the
// instant SyncService applies a server tombstone (pull) or originates a local delete (push). This store
// STAGES the deleted domain row — with the instant it was tombstoned — for a bounded window, so a user
// can restore an accidental delete before it is purged for good. `stage → (restore | expire) → purge`.
//
// DESIGN
//  • Offline-first / local-only: no network, no crypto. The staged rows are the same `Codable` domain
//    `Account`/`Transaction` values the sync baseline already persists (never `rawMessage`, which the
//    baseline never carries either — it is reconstructed by `toTransaction()` without a raw source).
//  • Bounded twice: by TIME (`window`, so a stale tombstone eventually purges) and by COUNT
//    (`maxRowsPerKind`, so a large bulk delete can't grow the file without limit); the newest-by-
//    `deletedAt` entries are always the ones kept.
//  • Protocol + actor, mirroring `SyncStateStore` in `SyncService.swift`, so SyncService can `await` it
//    and tests can substitute an in-memory variant. Injected as optional (default `nil`) into
//    SyncService, exactly like `egressLedger` — a `nil` store keeps the prior delete path byte-for-byte.
import Foundation

/// A single staged deletion: the full domain row plus the instant it was tombstoned on this device.
public struct StagedDeletion<Row: Codable & Sendable>: Codable, Sendable {
    public let row: Row
    public let deletedAt: Date
    public init(row: Row, deletedAt: Date) {
        self.row = row
        self.deletedAt = deletedAt
    }
}

/// The staged set of recoverable deletions, persisted as one JSON blob (both kinds together, so a
/// cascade — an account plus its transactions — is written and read atomically).
public struct RecoverableDeletions: Codable, Sendable {
    public var accounts: [StagedDeletion<Account>]
    public var transactions: [StagedDeletion<Transaction>]

    public init(
        accounts: [StagedDeletion<Account>] = [],
        transactions: [StagedDeletion<Transaction>] = []
    ) {
        self.accounts = accounts
        self.transactions = transactions
    }

    public var isEmpty: Bool { accounts.isEmpty && transactions.isEmpty }
    public static let empty = RecoverableDeletions()
}

/// Stage-then-purge store for locally deleted rows. All time is passed in (`at:` / `asOf:`) rather than
/// read from the wall clock inside the store, so the window logic is deterministic and unit-testable.
public protocol RecoverableDeletionStore: Sendable {
    /// Stage `accounts`/`transactions` as tombstoned at `at`, so they can be restored within the window.
    /// Re-staging an id already present replaces it with the newer tombstone (a re-delete resets its
    /// window). No-op for an empty stage request.
    func stage(accounts: [Account], transactions: [Transaction], at: Date) async

    /// The rows still inside the recovery window as of `asOf` (expired entries are excluded but not yet
    /// purged from disk — call `purgeExpired` for that). Newest deletion first.
    func recoverable(asOf: Date) async -> RecoverableDeletions

    /// Irreversibly drop every staged row whose window has elapsed as of `asOf`. This is the point of
    /// no return the recovery window defers to.
    func purgeExpired(asOf: Date) async

    /// Drop the given ids from the staged set (e.g. after a successful restore, so a recovered row is not
    /// offered for recovery again). Ids not present are ignored.
    func discard(accountIds: Set<UUID>, transactionIds: Set<UUID>) async
}

/// Shared window/bounding math, so every store implementation agrees on what "still recoverable" means.
public enum RecoverableDeletionPolicy {
    /// How long a deleted row stays recoverable. 30 days matches the familiar "recently deleted" trash
    /// convention and is comfortably longer than any realistic notice-and-undo gap.
    public static let defaultWindow: TimeInterval = 30 * 24 * 60 * 60

    /// Hard cap on staged rows per kind, so a large bulk delete can't grow the persisted file without
    /// bound. When exceeded, the newest-by-`deletedAt` entries are kept.
    public static let maxRowsPerKind = 2000

    /// A tombstone staged at `deletedAt` is still recoverable at `asOf` when it has not yet aged past
    /// `window`. A future-dated tombstone (clock skew) stays recoverable — failing safe toward keeping a
    /// row rather than purging it early.
    public static func isRecoverable(deletedAt: Date, asOf: Date, window: TimeInterval) -> Bool {
        deletedAt > asOf.addingTimeInterval(-window)
    }
}

/// Actor-backed JSON-file store for real device persistence (mirrors `FileSyncStateStore`).
public actor FileRecoverableDeletionStore: RecoverableDeletionStore {
    public let url: URL
    private let window: TimeInterval

    public init(url: URL, window: TimeInterval = RecoverableDeletionPolicy.defaultWindow) {
        self.url = url
        self.window = window
    }

    public func stage(accounts: [Account], transactions: [Transaction], at: Date) async {
        guard !accounts.isEmpty || !transactions.isEmpty else { return }
        var current = load()
        merge(&current.accounts, staging: accounts.map { StagedDeletion(row: $0, deletedAt: at) }, id: { $0.id })
        // Strip any raw source before persisting a transaction tombstone — the recovery copy, like the
        // sync baseline, must never carry `rawMessage` to disk outside the file-protected primary store.
        let stripped = transactions.map { tx -> Transaction in var t = tx; t.rawMessage = nil; return t }
        merge(&current.transactions, staging: stripped.map { StagedDeletion(row: $0, deletedAt: at) }, id: { $0.id })
        current.accounts = bounded(current.accounts)
        current.transactions = bounded(current.transactions)
        save(current)
    }

    public func recoverable(asOf: Date) async -> RecoverableDeletions {
        let all = load()
        let accounts = all.accounts
            .filter { RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
            .sorted { $0.deletedAt > $1.deletedAt }
        let transactions = all.transactions
            .filter { RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
            .sorted { $0.deletedAt > $1.deletedAt }
        return RecoverableDeletions(accounts: accounts, transactions: transactions)
    }

    public func purgeExpired(asOf: Date) async {
        var current = load()
        current.accounts.removeAll { !RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
        current.transactions.removeAll { !RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
        save(current)
    }

    public func discard(accountIds: Set<UUID>, transactionIds: Set<UUID>) async {
        guard !accountIds.isEmpty || !transactionIds.isEmpty else { return }
        var current = load()
        current.accounts.removeAll { accountIds.contains($0.row.id) }
        current.transactions.removeAll { transactionIds.contains($0.row.id) }
        save(current)
    }

    // MARK: - Bounding / merge helpers

    /// Replace-or-insert each staged row by id, so re-deleting a row resets its window instead of
    /// leaving two entries for the same id.
    private func merge<Row>(
        _ existing: inout [StagedDeletion<Row>],
        staging: [StagedDeletion<Row>],
        id: (Row) -> UUID
    ) {
        for entry in staging {
            let entryId = id(entry.row)
            existing.removeAll { id($0.row) == entryId }
            existing.append(entry)
        }
    }

    /// Keep only the `maxRowsPerKind` newest tombstones so the file can't grow without bound.
    private func bounded<Row>(_ rows: [StagedDeletion<Row>]) -> [StagedDeletion<Row>] {
        guard rows.count > RecoverableDeletionPolicy.maxRowsPerKind else { return rows }
        return Array(rows.sorted { $0.deletedAt > $1.deletedAt }.prefix(RecoverableDeletionPolicy.maxRowsPerKind))
    }

    // MARK: - Persistence

    private func load() -> RecoverableDeletions {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(RecoverableDeletions.self, from: data) else { return .empty }
        return decoded
    }

    private func save(_ deletions: RecoverableDeletions) {
        guard let data = try? JSONEncoder().encode(deletions) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // SH-006 posture (see FileSyncStateStore): these staged rows are real ledger data, so write with
        // complete file protection and exclude the file from device/iCloud backups. Best-effort — a
        // failure here must not surface as a failed delete.
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }
}

/// In-memory store for tests/previews. Same semantics as the file store, no persistence.
public actor InMemoryRecoverableDeletionStore: RecoverableDeletionStore {
    private var state: RecoverableDeletions
    private let window: TimeInterval

    public init(
        _ initial: RecoverableDeletions = .empty,
        window: TimeInterval = RecoverableDeletionPolicy.defaultWindow
    ) {
        self.state = initial
        self.window = window
    }

    public func stage(accounts: [Account], transactions: [Transaction], at: Date) {
        guard !accounts.isEmpty || !transactions.isEmpty else { return }
        for account in accounts {
            state.accounts.removeAll { $0.row.id == account.id }
            state.accounts.append(StagedDeletion(row: account, deletedAt: at))
        }
        for tx in transactions {
            var stripped = tx; stripped.rawMessage = nil
            state.transactions.removeAll { $0.row.id == tx.id }
            state.transactions.append(StagedDeletion(row: stripped, deletedAt: at))
        }
    }

    public func recoverable(asOf: Date) -> RecoverableDeletions {
        RecoverableDeletions(
            accounts: state.accounts
                .filter { RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
                .sorted { $0.deletedAt > $1.deletedAt },
            transactions: state.transactions
                .filter { RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
                .sorted { $0.deletedAt > $1.deletedAt }
        )
    }

    public func purgeExpired(asOf: Date) {
        state.accounts.removeAll { !RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
        state.transactions.removeAll { !RecoverableDeletionPolicy.isRecoverable(deletedAt: $0.deletedAt, asOf: asOf, window: window) }
    }

    public func discard(accountIds: Set<UUID>, transactionIds: Set<UUID>) {
        state.accounts.removeAll { accountIds.contains($0.row.id) }
        state.transactions.removeAll { transactionIds.contains($0.row.id) }
    }
}
