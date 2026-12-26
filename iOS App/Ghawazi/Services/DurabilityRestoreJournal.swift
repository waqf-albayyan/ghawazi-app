// ISS-08 — encrypted, protected recovery state for a local multi-store restore.
import Foundation
import CryptoKit

/// One process-wide coordinator must be shared by every production registry. Call recovery with
/// freshly loaded stores before exposing consumers, and pause all other writers during restore.
/// This actor serializes restore calls; it cannot serialize an unrelated ingestion process by itself.
public actor DurabilityRestoreCoordinator {
    public static let shared = DurabilityRestoreCoordinator(directory: defaultDirectory)

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Ghawazi/RestoreSafety", isDirectory: true)
    }

    private static let markerName = "pending"
    static var pendingMarkerExists: Bool {
        FileManager.default.fileExists(atPath: defaultDirectory.appendingPathComponent(markerName).path)
    }

    private var marker: URL { directory.appendingPathComponent(Self.markerName) }
    nonisolated var isProduction: Bool { directory == Self.defaultDirectory }
    private let directory: URL
    private let onSectionApplied: (@Sendable (DurabilityDomainID) async -> Void)?
    private var busy = false
    private var journalURL: URL { directory.appendingPathComponent("restore-journal.enc") }
    private var keyURL: URL { directory.appendingPathComponent("restore-journal.key") }

    /// A DEBUG acceptance harness may inject a checkpoint that suspends after a section write, then
    /// terminate the app. Recovery never invokes this callback, so relaunch can finish safely.
    public init(
        directory: URL,
        onSectionApplied: (@Sendable (DurabilityDomainID) async -> Void)? = nil
    ) {
        self.directory = directory
        self.onSectionApplied = onSectionApplied
    }

    func restore(_ incoming: DurabilityArchive, using registry: DurabilityDomainRegistry,
                 revision: [String]? = nil, scope: DurabilityArchivePurpose? = nil) async throws {
        guard !busy else { throw DurabilityArchiveError.restoreInProgress }
        busy = true
        defer { busy = false }
        let previous = try readRecord()
        guard previous == nil || previous?.phase == .verified else {
            throw DurabilityArchiveError.restoreRecoveryRequired
        }
        let rollback = try await registry.verifiedSource(forRestore: true)
        if let revision, rollback.sections.map(\.sha256) != revision {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        // A complete target also carries retained side domains for scoped restores. Recovery always
        // replays a complete state, never an incomplete snapshot that could leave partial side writes.
        let incomingByID = Dictionary(uniqueKeysWithValues: incoming.sections.map { ($0.id, $0) })
        let target = DurabilityArchive(
            createdAt: incoming.createdAt, purpose: .recoverySnapshot,
            sections: rollback.sections.map { incomingByID[$0.id] ?? $0 }
        )
        _ = try await registry.validateArchive(DurabilityArchiveCoder.encode(target))
        if try await registry.matchesCurrentState(target) { return }
        try Task.checkCancellation()
        try stagePrepared(rollback: rollback, target: target, scope: scope ?? incoming.purpose,
                          quarantineRepair: isProduction && PersistenceController.needsRecoveryRestore())
        do {
            try await registry.applyValidatedArchive(target, onSectionApplied: onSectionApplied)
            guard try await registry.matchesCurrentState(target) else {
                throw DurabilityArchiveError.restoreVerificationFailed
            }
            // Retain BOTH snapshots until a fresh-store verification barrier completes. In-memory
            // equality above does not guarantee UserDefaults persistence has reached disk.
            try markCommitted()
        } catch {
            let applyError = error
            // A commit-marker write can succeed on disk and fail during protection/readback. Never
            // roll financial state back while a durable committed marker still promises the target.
            // If the marker is unreadable, leave state untouched and block for journal recovery.
            guard let durable = try readRecord() else {
                throw DurabilityArchiveError.restoreJournalUnavailable
            }
            if durable.phase == .committed { throw applyError }
            do {
                try await registry.applyValidatedArchive(rollback)
                guard try await registry.matchesCurrentState(rollback) else {
                    throw DurabilityArchiveError.restoreVerificationFailed
                }
            } catch {
                // Leave the prepared journal intact. A future launch must retry recovery before UI.
                if case DurabilityArchiveError.applyFailed(let domain) = error {
                    throw DurabilityArchiveError.rollbackFailed(domain)
                }
                throw error
            }
            // The rollback may also still be in memory. Keep its prepared record and require the
            // same fresh-store recovery barrier rather than prematurely claiming disk recovery.
            throw applyError
        }
    }

    /// Startup/fresh-reload barrier. Do not call with the pre-restore in-memory side-store instances.
    /// A committed journal becomes a minimal verified marker only after this barrier, so it can never
    /// overwrite legitimate edits made after recovery completes. No financial payload is logged.
    @discardableResult
    public func recover(using registry: DurabilityDomainRegistry) async throws -> DurabilityRecoveryOutcome {
        guard !busy else { throw DurabilityArchiveError.restoreInProgress }
        busy = true
        defer { busy = false }
        guard let record = try readRecord(), record.phase != .verified else {
            // A crash between marker and prepared journal precedes all writes. A crash after
            // verification also leaves only a stale marker. An unreadable journal throws above.
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
            return .none
        }
        guard let rollback = record.rollback, let target = record.target else {
            throw DurabilityArchiveError.restoreJournalUnavailable
        }
        _ = try await registry.validate(DurabilityArchiveCoder.encode(rollback),
                                        beforeQuarantineRepair: record.quarantineRepair == true)
        _ = try await registry.validateArchive(DurabilityArchiveCoder.encode(target))
        let expected = record.phase == .committed ? target : rollback
        if isProduction, try await Self.repairInterruptedSharing(
            rollback: rollback, target: target, committed: record.phase == .committed
        ) {
            return .requiresFreshVerification
        }
        if (try? await registry.matchesCurrentState(expected)) != true {
            try await registry.applyValidatedArchive(expected)
            guard try await registry.matchesCurrentState(expected) else {
                throw DurabilityArchiveError.restoreVerificationFailed
            }
            // Replay changed memory and may still be awaiting side-store persistence. Keep the full
            // journal and require another fresh-load barrier; do not enable consumers on this result.
            return .requiresFreshVerification
        }
        guard try await registry.matchesCurrentState(expected) else {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        // A new UserDefaults-backed object can still observe the process cache. Require the
        // production registry's independent disk-domain verifier before erasing either snapshot.
        guard try await registry.matchesPersistedState(expected) else {
            return .requiresFreshVerification
        }
        // Keep a minimal latest-operation marker; never remove the journal on an unsuccessful path.
        try persist(RestoreJournalRecord(operationID: record.operationID, phase: .verified))
        return .verified
    }

    // Internal staging seams permit synthetic restart tests without killing a simulator or embedding
    // private data. Production calls these only after registry preflight and while holding this actor.
    func stagePrepared(rollback: DurabilityArchive, target: DurabilityArchive,
                       scope: DurabilityArchivePurpose? = nil, quarantineRepair: Bool = false) throws {
        try persist(RestoreJournalRecord(
            operationID: UUID(), phase: .prepared, rollback: rollback, target: target,
            scope: scope, quarantineRepair: quarantineRepair
        ))
    }

    func markCommitted() throws {
        guard var record = try readRecord(), record.phase == .prepared else {
            throw DurabilityArchiveError.restoreJournalUnavailable
        }
        record.phase = .committed
        try persist(record)
    }

    func hasPendingRecovery() throws -> Bool {
        if FileManager.default.fileExists(atPath: marker.path) { return true }
        guard let record = try readRecord() else { return false }
        return record.phase != .verified
    }

    func phase() throws -> RestoreJournalPhase? { try readRecord()?.phase }

    private func persist(_ record: RestoreJournalRecord) throws {
        do {
            try prepareDirectory()
            let key = try loadKey(createIfMissing: true)
            let plaintext = try JSONEncoder().encode(record)
            let box = try AES.GCM.seal(plaintext, using: key)
            guard let encrypted = box.combined else { throw DurabilityArchiveError.restoreJournalUnavailable }
            guard encrypted.count <= 2 * ImportSizeGuard.maxDecodedBytes + 1_048_576 else {
                throw DurabilityArchiveError.restoreJournalUnavailable
            }
            if record.phase == .prepared {
                try Data(record.operationID.uuidString.utf8).write(to: marker, options: [.atomic, .completeFileProtection])
            }
            try encrypted.write(to: journalURL, options: [.atomic, .completeFileProtection])
            try protect(journalURL)
            // Authentication + semantic readback catches incomplete/unreadable persistence before
            // the first financial write. Errors are intentionally collapsed without payload details.
            guard try readRecord() == record else { throw DurabilityArchiveError.restoreJournalUnavailable }
            if record.phase == .verified, FileManager.default.fileExists(atPath: marker.path) {
                try FileManager.default.removeItem(at: marker)
            }
        } catch { throw DurabilityArchiveError.restoreJournalUnavailable }
    }

    private func readRecord() throws -> RestoreJournalRecord? {
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return nil }
        do {
            let size = (try FileManager.default.attributesOfItem(atPath: journalURL.path)[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0, size <= 2 * ImportSizeGuard.maxDecodedBytes + 1_048_576 else {
                throw DurabilityArchiveError.restoreJournalUnavailable
            }
            let data = try Data(contentsOf: journalURL)
            let key = try loadKey(createIfMissing: false)
            let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
            let record = try JSONDecoder().decode(RestoreJournalRecord.self, from: plaintext)
            guard record.version == 1,
                  record.phase == .verified || (record.rollback != nil && record.target != nil) else {
                throw DurabilityArchiveError.restoreJournalUnavailable
            }
            return record
        } catch { throw DurabilityArchiveError.restoreJournalUnavailable }
    }

    private func loadKey(createIfMissing: Bool) throws -> SymmetricKey {
        if FileManager.default.fileExists(atPath: keyURL.path) {
            let size = (try FileManager.default.attributesOfItem(atPath: keyURL.path)[.size] as? NSNumber)?.intValue
            guard size == 32 else { throw DurabilityArchiveError.restoreJournalUnavailable }
            let data = try Data(contentsOf: keyURL)
            guard data.count == 32 else { throw DurabilityArchiveError.restoreJournalUnavailable }
            return SymmetricKey(data: data)
        }
        // Losing a key for an existing journal must fail closed, never mint an unreadable replacement.
        guard createIfMissing, !FileManager.default.fileExists(atPath: journalURL.path) else {
            throw DurabilityArchiveError.restoreJournalUnavailable
        }
        let key = SymmetricKey(size: .bits256)
        let bytes = key.withUnsafeBytes { Data($0) }
        try bytes.write(to: keyURL, options: [.atomic, .completeFileProtection])
        try protect(keyURL)
        return key
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func protect(_ location: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: location.path)
        var url = location
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}

enum RestoreJournalPhase: String, Codable, Sendable { case prepared, committed, verified }

public enum DurabilityRecoveryOutcome: Equatable, Sendable {
    case none
    case verified
    /// Reload persisted stores and recover again before allowing any consumers or writers.
    case requiresFreshVerification
}

struct RestoreJournalRecord: Codable, Equatable, Sendable {
    let version: Int
    let operationID: UUID
    var phase: RestoreJournalPhase
    var rollback: DurabilityArchive? = nil
    var target: DurabilityArchive? = nil
    // Source and result revisions are the ordered section digests in rollback and target.
    let scope: DurabilityArchivePurpose?
    let quarantineRepair: Bool?

    init(
        operationID: UUID, phase: RestoreJournalPhase,
        rollback: DurabilityArchive? = nil, target: DurabilityArchive? = nil,
        scope: DurabilityArchivePurpose? = nil, quarantineRepair: Bool? = nil
    ) {
        self.version = 1
        self.operationID = operationID
        self.phase = phase
        self.rollback = rollback
        self.target = target
        self.scope = scope
        self.quarantineRepair = quarantineRepair
    }
}

extension DurabilityRestoreCoordinator {
    /// Sharing preferences can straddle a crash between household and entry writes. The normal
    /// store refuses that inconsistent pair. Only a verified journal may repair it, and only if
    /// every current array still equals one of the two authenticated revisions.
    @MainActor
    static func repairInterruptedSharing(rollback: DurabilityArchive, target: DurabilityArchive,
                                         committed: Bool, defaults: UserDefaults = .standard) throws -> Bool {
        guard SharingStore(defaults: defaults).failure != nil else { return false }
        func sharing(_ archive: DurabilityArchive) throws -> SharingDurabilityValue {
            guard let section = archive.sections.first(where: { $0.id == .sharing }) else {
                throw DurabilityArchiveError.restoreVerificationFailed
            }
            return try DurabilityPayloadCoder.decode(SharingDurabilityValue.self, from: section.payload).value
        }
        let before = try sharing(rollback)
        let after = try sharing(target)
        var pending: [(String, Data?, Data)] = []
        func stage<Item: Codable & Identifiable>(_ key: String, _ old: [Item], _ new: [Item]) throws where Item.ID == UUID {
            let saved: Data?
            let current: [Item]
            switch DefaultsJSON.read([Item].self, forKey: key, in: defaults) {
            case .failed(let failure): throw failure
            case .missing: saved = nil; current = []
            case let .value(items, bytes):
                try SharingCompatibility.check(bytes, decoded: items)
                saved = bytes
                current = items.sorted { $0.id.uuidString < $1.id.uuidString }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let actual = try encoder.encode(current)
            let previous = try encoder.encode(old)
            let next = try encoder.encode(new)
            guard actual == previous || actual == next else { throw DurabilityArchiveError.restoreVerificationFailed }
            let desired = committed ? next : previous
            if actual != desired { pending.append((key, saved, desired)) }
        }
        try stage(SharingStore.splitsKey, before.splits, after.splits)
        try stage(SharingStore.subAccountsKey, before.subAccounts, after.subAccounts)
        try stage(SharingStore.jointGoalsKey, before.jointGoals, after.jointGoals)
        try stage(SharingStore.householdsKey, before.households, after.households)
        try stage(SharingStore.householdEntriesKey, before.householdEntries, after.householdEntries)
        guard !pending.isEmpty else { throw DurabilityArchiveError.restoreVerificationFailed }
        for (key, original, desired) in pending {
            try DefaultsJSON.write(desired, replacing: original, forKey: key, in: defaults)
        }
        guard SharingStore(defaults: defaults).failure == nil else { throw DurabilityArchiveError.restoreVerificationFailed }
        return true
    }
}
