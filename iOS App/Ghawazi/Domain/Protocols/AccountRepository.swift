// Storage-agnostic contract for reading/writing accounts (keeps the domain free of Apple APIs).
import Foundation

/// Storage-agnostic CRUD contract for `Account`.
///
/// Mirrors `TransactionRepository`: the concrete implementation lives in the `Data` layer
/// (SwiftData, or an in-memory double for tests) while the domain and UI layers depend only on
/// this protocol. All operations are `async throws` so any backend can satisfy it.
///
/// Accounts are few (a handful per user) and long-lived, so there is no query struct — listing is
/// the only read shape, with `includeArchived` controlling whether closed accounts are returned.
public protocol AccountRepository: Sendable {
    // MARK: Writes
    func insert(_ account: Account) async throws
    func update(_ account: Account) async throws
    /// Hard-delete an account row. Prefer archiving (`isArchived`) for accounts that have history;
    /// delete is for accounts created in error. Throws if no account with `id` exists.
    func delete(id: UUID) async throws
    /// Erase every account (account deletion / right-to-erasure, SEC#30).
    func deleteAll() async throws

    // MARK: Reads
    func fetch(id: UUID) async throws -> Account?
    /// All accounts. Archived accounts are excluded unless `includeArchived` is true.
    func fetchAll(includeArchived: Bool) async throws -> [Account]
}

public extension AccountRepository {
    /// Convenience: active accounts only (the common case for pickers and balances).
    func fetchAll() async throws -> [Account] {
        try await fetchAll(includeArchived: false)
    }

    /// Default erase-all: delete each account (best-effort). The SwiftData store overrides this with a
    /// single batch delete; this default keeps lightweight fakes conforming without boilerplate.
    func deleteAll() async throws {
        for account in try await fetchAll(includeArchived: true) { try? await delete(id: account.id) }
    }
}
