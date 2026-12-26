// Serialize local restore against repository writers; restore task-local writes remain authorized.
import Darwin
import Foundation
import SwiftData

enum DurabilityWriteGate {
    @TaskLocal static var restoreWriter = false
    @TaskLocal private static var leasedStore: URL?
    private static let state = State()
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        let writer = NSLock()
        var restoring = false
        var writers = 0
        var persistentURL: URL?
    }

    static func registerPersistentStore(_ url: URL) {
        state.lock.lock()
        state.persistentURL = url
        state.lock.unlock()
    }

    private static func persistentURL() -> URL? {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.persistentURL
    }

    private static func lockStore(_ store: URL) throws -> Int32 {
        let url = store.appendingPathExtension("ledger-lock")
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_CREAT | O_CLOEXEC | O_RDWR, mode_t(0o600)) } ?? -1
        }
        guard fd >= 0 else { throw writeLockError() }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            let error = writeLockError()
            close(fd)
            throw error
        }
        return fd
    }

    /// Callers hold the lease across synchronous ModelContext access. The process lock
    /// serializes in-memory and independent model actors. The sidecar also serializes a second
    /// app process sharing the persistent store, without touching the SQLite file.
    static func beginWrite(in container: ModelContainer) throws -> Int32? {
        try registerWriter()
        state.writer.lock()
        do {
            guard let config = container.configurations.first(where: { !$0.isStoredInMemoryOnly }) else {
                return nil
            }
            // The outer restore owns this descriptor across all section writes, including
            // fresh-store verification. Other processes fail fast instead of entering between rows.
            if restoreWriter, config.url == leasedStore { return nil }
            let fd = try lockStore(config.url)
            if config.url == persistentURL(), !restoreWriter,
               DurabilityRestoreCoordinator.pendingMarkerExists {
                close(fd)
                throw DurabilityArchiveError.restoreRecoveryRequired
            }
            return fd
        } catch {
            endWrite(nil)
            throw error
        }
    }

    static func endWrite(_ fileDescriptor: Int32?) {
        if let fileDescriptor { close(fileDescriptor) }
        state.writer.unlock()
        state.lock.lock()
        state.writers -= 1
        state.lock.unlock()
    }

    private static func registerWriter() throws {
        state.lock.lock(); defer { state.lock.unlock() }
        guard !state.restoring || restoreWriter else { throw DurabilityArchiveError.restoreInProgress }
        state.writers += 1
    }

    private static func writeLockError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func claimRestore() throws {
        state.lock.lock(); defer { state.lock.unlock() }
        guard !state.restoring else { throw DurabilityArchiveError.restoreInProgress }
        state.restoring = true
    }
    private static func releaseRestore() {
        state.lock.lock(); defer { state.lock.unlock() }
        state.restoring = false
    }
    private static var hasWriters: Bool {
        state.lock.lock(); defer { state.lock.unlock() }
        return state.writers > 0
    }
    static func withRestore<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try claimRestore()
        defer { releaseRestore() }
        while hasWriters { try await Task.sleep(nanoseconds: 1_000_000) }
        let store = persistentURL()
        let fd = try store.map { try lockStore($0) }
        defer { if let fd { close(fd) } }
        return try await $leasedStore.withValue(store) {
            try await $restoreWriter.withValue(true) { try await work() }
        }
    }
}
