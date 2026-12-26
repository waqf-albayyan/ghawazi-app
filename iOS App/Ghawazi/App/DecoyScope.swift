// SH-014 — isolated DECOY scope for the duress/coercion path.
//
// When the lock screen evaluates the DURESS PIN (`DuressPINService.evaluate(_:) == .duress`), the shell
// must NOT open the genuine app. Instead it switches every data screen onto this self-contained, in-memory
// read scope seeded ONLY from `SampleData` — never the live SwiftData store and never the sync/backup
// path. The decoy is therefore offline-first by construction (it has no backend wiring at all) and
// deterministic (the same redacted sample data every time), so an observer under coercion sees a plausible
// but fake finance app.
//
// THREAT MODEL NOTES
//  • Read-only-by-intent: writes are accepted in memory so the UI never errors, but they are discarded
//    when the decoy is dismissed and can never reach disk, the Keychain, or the network.
//  • No bridge to `AppEnvironment`'s live repositories exists here, so a coding mistake cannot accidentally
//    surface real transactions/accounts in the decoy.
//  • Stealth/hidden-account forcing for the decoy is applied by the host shell (`RootTabView`) when it
//    renders this scope; this type only owns the isolated data.
//
// This lives entirely in the App layer and is additive: it introduces no new public API on any other type.
import Foundation

// MARK: - In-memory decoy repositories

/// An in-memory `TransactionRepository` backing the decoy scope. Holds a fixed snapshot of
/// `SampleData.transactions`; mutations stay in memory and are dropped with the scope. `@unchecked
/// Sendable`: the only mutable state is guarded by an `NSLock`.
final class DecoyTransactionRepository: TransactionRepository, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Transaction]

    init(_ seed: [Transaction] = SampleData.transactions) { self.items = seed }

    // Writes — accepted in memory only (never persisted), so the decoy UI never throws on an edit.
    func insert(_ transaction: Transaction) async throws {
        lock.lock(); defer { lock.unlock() }
        items.removeAll { $0.id == transaction.id }
        items.append(transaction)
    }
    func update(_ transaction: Transaction) async throws {
        lock.lock(); defer { lock.unlock() }
        if let i = items.firstIndex(where: { $0.id == transaction.id }) { items[i] = transaction }
    }
    func delete(id: UUID) async throws {
        lock.lock(); defer { lock.unlock() }
        items.removeAll { $0.id == id }
    }
    func deleteRawMessage(id: UUID) async throws { /* decoy rows carry no retained raw text */ }

    // Reads
    func fetch(id: UUID) async throws -> Transaction? {
        lock.lock(); defer { lock.unlock() }
        return items.first { $0.id == id }
    }
    func fetchAll() async throws -> [Transaction] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
    func fetch(query: TransactionQuery) async throws -> [Transaction] {
        lock.lock(); let snapshot = items; lock.unlock()
        // Mirror `TransactionStore`'s "at or below" semantics for `maxConfidenceLevel` (no `Comparable`
        // on `ConfidenceLevel`, so resolve the allowed set explicitly).
        let allowedLevels: Set<ConfidenceLevel>? = query.maxConfidenceLevel.map { max in
            switch max {
            case .high:   return [.high, .medium, .low]
            case .medium: return [.medium, .low]
            case .low:    return [.low]
            }
        }
        var result = snapshot.filter { tx in
            (query.accountId.map { tx.accountId == $0 } ?? true)
            && (query.categoryId.map { tx.categoryId == $0 } ?? true)
            && (query.from.map { tx.date >= $0 } ?? true)
            && (query.to.map { tx.date <= $0 } ?? true)
            && (allowedLevels.map { $0.contains(tx.confidence.level) } ?? true)
            // perf-12 — mirror the store's `categoryId == nil` predicate + NF-005 text/amount/direction
            // (incl. merchantNameExact) in-memory pass so the decoy scope filters identically.
            && (!query.onlyUncategorized || tx.categoryId == nil)
            && query.matchesTextAmountDirection(tx)
            // J1-01/J1-02 — honor the keyset cursor so the (sample-data) decoy scope pages the same way
            // the real store does, instead of always re-returning the first window.
            && (query.cursor.map { cursor in
                tx.date < cursor.date || (tx.date == cursor.date && tx.createdAt < cursor.createdAt)
            } ?? true)
        }
        // Sort order must match the live store (date desc, createdAt desc) for the cursor cut above to
        // be meaningful and for paging to behave identically in the decoy scope.
        result.sort { ($0.date, $0.createdAt) > ($1.date, $1.createdAt) }
        if let limit = query.limit { result = Array(result.prefix(limit)) }
        return result
    }
}

/// An in-memory `AccountRepository` backing the decoy scope. Seeded from `SampleData.accounts`.
final class DecoyAccountRepository: AccountRepository, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Account]

    init(_ seed: [Account] = SampleData.accounts) { self.items = seed }

    func insert(_ account: Account) async throws {
        lock.lock(); defer { lock.unlock() }
        items.removeAll { $0.id == account.id }
        items.append(account)
    }
    func update(_ account: Account) async throws {
        lock.lock(); defer { lock.unlock() }
        if let i = items.firstIndex(where: { $0.id == account.id }) { items[i] = account }
    }
    func delete(id: UUID) async throws {
        lock.lock(); defer { lock.unlock() }
        items.removeAll { $0.id == id }
    }
    func fetch(id: UUID) async throws -> Account? {
        lock.lock(); defer { lock.unlock() }
        return items.first { $0.id == id }
    }
    func fetchAll(includeArchived: Bool) async throws -> [Account] {
        lock.lock(); defer { lock.unlock() }
        return includeArchived ? items : items.filter { !$0.isArchived }
    }
}

// MARK: - Decoy scope holder

/// A self-contained pair of isolated repositories for the decoy. Created fresh each time the duress path
/// is entered, so its in-memory edits never carry across sessions and never touch the live container.
struct DecoyScope {
    let transactionRepository: any TransactionRepository
    let accountRepository: any AccountRepository

    /// Build a fresh decoy scope from the deterministic `SampleData` set.
    static func make() -> DecoyScope {
        DecoyScope(
            transactionRepository: DecoyTransactionRepository(),
            accountRepository: DecoyAccountRepository()
        )
    }
}
