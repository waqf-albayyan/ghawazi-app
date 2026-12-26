// On-device privacy preferences (Tasks 104 + 106): hidden accounts and per-category privacy locks.
//
// Both are simple on-device sets of UUIDs. As of SEC-225 they are persisted in a file-protected,
// backup-excluded JSON file in the app container (mirroring DriftCapture's at-rest posture) rather than
// plaintext, backed-up `UserDefaults`. A one-time migration moves any legacy `UserDefaults` set into the
// protected file and PURGES the old unprotected copy so the fix is real and not merely additive.
//
//  • HiddenAccountStore (104): accounts the user marks "sensitive". Hidden accounts (and their
//    transactions) are filtered out of the default Home/list/report surfaces until the user explicitly
//    reveals them — a privacy convenience, NOT a security boundary (that's AppLockService / DuressPIN).
//  • CategoryPrivacyLockStore (106): categories whose transactions require a fresh biometric/passcode
//    unlock to view (e.g. "Health", "Personal"). The set is the policy; the actual unlock prompt is
//    driven by AppLockService at the call site.
//
// Membership is read by nonisolated statics too, so the background ingestion / row-building paths can
// honor the same filters without a live instance (mirrors FeatureFlags.persisted* accessors).
//
// The `defaults` parameter is retained purely for injection: with the standard domain persistence routes
// to the protected file (and the legacy `UserDefaults` set is migrated + purged); with an injected suite
// (tests) the set stays in that suite so per-suite isolation and the `persisted*(defaults:)` round-trip
// contract are preserved.
import Foundation

// MARK: - Protected on-device set storage (SEC-225)

/// File-protected, backup-excluded persistence for a small set of UUIDs, replacing plaintext
/// `UserDefaults`. Uses `.completeFileProtectionUnlessOpen` (matching the SwiftData store / DriftCapture)
/// so background paths on a locked device can still write. Reads/writes are keyed only by the file path,
/// so the same location is honored with and without a live instance.
enum ProtectedUUIDSetStore {

    /// `…/Application Support/Ghawazi/<name>` in the app container — the home for app-managed, user-
    /// invisible data (excluded from backup below), consistent with DriftCapture.
    static func fileURL(named name: String) -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent(name)
    }

    /// Load the set from the protected file, migrating any legacy `UserDefaults` copy first.
    static func load(fileURL: URL, legacyKey: String, legacyDefaults: UserDefaults) -> Set<UUID> {
        migrateLegacyIfNeeded(fileURL: fileURL, legacyKey: legacyKey, defaults: legacyDefaults)
        return snapshot(fileURL: fileURL).ids
    }

    /// Only the Home shortcut needs a positive signal that the persisted
    /// visibility rules were readable. An absent file is a new installation.
    static func snapshot(fileURL: URL) -> (ids: Set<UUID>, canPreview: Bool) {
        do {
            let data = try Data(contentsOf: fileURL)
            let raw = try JSONDecoder().decode([String].self, from: data)
            let parsed = raw.compactMap(UUID.init(uuidString:))
            return (Set(parsed), parsed.count == raw.count)
        } catch CocoaError.fileReadNoSuchFile {
            return ([], true)
        } catch {
            return ([], false)
        }
    }

    /// Write the set: create the directory, write atomically with file protection that still permits the
    /// locked-device write path, and exclude the file from iCloud/iTunes backup.
    static func save(_ ids: Set<UUID>, fileURL: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(ids.map(\.uuidString)) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// One-time move of any legacy `UserDefaults` set into the protected file, then PURGE the unprotected,
    /// backed-up copy so the at-rest fix is real. Does not clobber a newer protected file.
    static func migrateLegacyIfNeeded(fileURL: URL, legacyKey: String, defaults: UserDefaults) {
        guard let legacy = defaults.stringArray(forKey: legacyKey) else { return }
        if (try? Data(contentsOf: fileURL)) == nil {
            save(Set(legacy.compactMap(UUID.init(uuidString:))), fileURL: fileURL)
        }
        defaults.removeObject(forKey: legacyKey)
    }

    /// Best-effort exclusion of the store file from device/iCloud backups.
    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

// MARK: - Hidden accounts (Task 104)

/// Tracks accounts the user has marked sensitive/hidden. Persisted as a set of UUID strings in a
/// file-protected, backup-excluded store (SEC-225).
public final class HiddenAccountStore: ObservableObject, @unchecked Sendable {

    /// Legacy (≤ pre-SEC-225) plaintext `UserDefaults` key. Retained only so the one-time migration can
    /// find and purge it; the protected file below is now the source of truth.
    nonisolated public static let storageKey = "ghawazi.privacy.hiddenAccounts"

    /// Protected-file name for the hidden-account set.
    nonisolated public static let fileName = "privacy-hidden-accounts.json"

    private let defaults: UserDefaults
    /// Nil when persisting to the injected `UserDefaults` suite (tests); otherwise the protected file.
    private let fileURL: URL?
    private let lock = NSLock()

    /// Published so SwiftUI surfaces re-render when the hidden set changes.
    let canPreview: Bool
    @Published public private(set) var hiddenIds: Set<UUID>

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.fileURL = Self.fileURL(for: defaults)
        if let fileURL {
            ProtectedUUIDSetStore.migrateLegacyIfNeeded(fileURL: fileURL, legacyKey: Self.storageKey, defaults: defaults)
            let snapshot = ProtectedUUIDSetStore.snapshot(fileURL: fileURL)
            self.hiddenIds = snapshot.ids
            self.canPreview = snapshot.canPreview
        } else {
            self.hiddenIds = Self.read(fileURL: nil, defaults: defaults)
            self.canPreview = true
        }
    }

    public func isHidden(_ accountId: UUID) -> Bool { hiddenIds.contains(accountId) }

    public func setHidden(_ hidden: Bool, accountId: UUID) {
        lock.lock(); defer { lock.unlock() }
        var ids = hiddenIds
        if hidden { ids.insert(accountId) } else { ids.remove(accountId) }
        hiddenIds = ids
        Self.write(ids, fileURL: fileURL, defaults: defaults)
    }

    public func toggle(_ accountId: UUID) { setHidden(!isHidden(accountId), accountId: accountId) }

    /// Remove a transaction set / account list down to the VISIBLE ones (hidden accounts filtered out).
    public func visibleAccounts(_ accounts: [Account]) -> [Account] {
        accounts.filter { !hiddenIds.contains($0.id) }
    }

    /// Clear all hidden flags (right-to-erasure). Idempotent.
    public func clear() { persist([]) }

    private func persist(_ ids: Set<UUID>) {
        lock.lock(); defer { lock.unlock() }
        hiddenIds = ids
        Self.write(ids, fileURL: fileURL, defaults: defaults)
    }

    /// Protected file for the standard domain; nil (⇒ use the injected suite) otherwise.
    nonisolated private static func fileURL(for defaults: UserDefaults) -> URL? {
        defaults === UserDefaults.standard
            ? ProtectedUUIDSetStore.fileURL(named: fileName)
            : nil
    }

    nonisolated private static func read(fileURL: URL?, defaults: UserDefaults) -> Set<UUID> {
        if let fileURL {
            return ProtectedUUIDSetStore.load(fileURL: fileURL, legacyKey: storageKey, legacyDefaults: defaults)
        }
        let raw = defaults.stringArray(forKey: storageKey) ?? []
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    nonisolated private static func write(_ ids: Set<UUID>, fileURL: URL?, defaults: UserDefaults) {
        if let fileURL {
            ProtectedUUIDSetStore.save(ids, fileURL: fileURL)
        } else {
            defaults.set(ids.map(\.uuidString), forKey: storageKey)
        }
    }

    /// Read the hidden set without a live instance — for off-main-actor filtering paths.
    nonisolated public static func persistedHiddenIds(defaults: UserDefaults = .standard) -> Set<UUID> {
        read(fileURL: fileURL(for: defaults), defaults: defaults)
    }
}

// MARK: - Per-category privacy lock (Task 106)

/// Tracks categories whose transactions require a fresh unlock to view. The store holds only the
/// policy (which categories are locked); the unlock prompt itself is driven by `AppLockService`.
/// Persisted in a file-protected, backup-excluded store (SEC-225).
public final class CategoryPrivacyLockStore: ObservableObject, @unchecked Sendable {

    /// Legacy (≤ pre-SEC-225) plaintext `UserDefaults` key. Retained only for one-time migration + purge.
    nonisolated public static let storageKey = "ghawazi.privacy.lockedCategories"

    /// Protected-file name for the locked-category set.
    nonisolated public static let fileName = "privacy-locked-categories.json"

    private let defaults: UserDefaults
    private let fileURL: URL?
    private let lock = NSLock()

    let canPreview: Bool
    @Published public private(set) var lockedIds: Set<UUID>

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.fileURL = Self.fileURL(for: defaults)
        if let fileURL {
            ProtectedUUIDSetStore.migrateLegacyIfNeeded(fileURL: fileURL, legacyKey: Self.storageKey, defaults: defaults)
            let snapshot = ProtectedUUIDSetStore.snapshot(fileURL: fileURL)
            self.lockedIds = snapshot.ids
            self.canPreview = snapshot.canPreview
        } else {
            self.lockedIds = Self.read(fileURL: nil, defaults: defaults)
            self.canPreview = true
        }
    }

    public func isLocked(_ categoryId: UUID) -> Bool { lockedIds.contains(categoryId) }

    /// Whether a transaction is behind a category lock (uncategorized transactions are never locked).
    public func isLocked(transactionCategoryId categoryId: UUID?) -> Bool {
        guard let categoryId else { return false }
        return lockedIds.contains(categoryId)
    }

    public func setLocked(_ locked: Bool, categoryId: UUID) {
        lock.lock(); defer { lock.unlock() }
        var ids = lockedIds
        if locked { ids.insert(categoryId) } else { ids.remove(categoryId) }
        lockedIds = ids
        Self.write(ids, fileURL: fileURL, defaults: defaults)
    }

    public func toggle(_ categoryId: UUID) { setLocked(!isLocked(categoryId), categoryId: categoryId) }

    /// True when ANY category is locked — drives whether a list needs the unlock gate at all.
    public var hasAnyLock: Bool { !lockedIds.isEmpty }

    public func clear() { persist([]) }

    private func persist(_ ids: Set<UUID>) {
        lock.lock(); defer { lock.unlock() }
        lockedIds = ids
        Self.write(ids, fileURL: fileURL, defaults: defaults)
    }

    nonisolated private static func fileURL(for defaults: UserDefaults) -> URL? {
        defaults === UserDefaults.standard
            ? ProtectedUUIDSetStore.fileURL(named: fileName)
            : nil
    }

    nonisolated private static func read(fileURL: URL?, defaults: UserDefaults) -> Set<UUID> {
        if let fileURL {
            return ProtectedUUIDSetStore.load(fileURL: fileURL, legacyKey: storageKey, legacyDefaults: defaults)
        }
        let raw = defaults.stringArray(forKey: storageKey) ?? []
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    nonisolated private static func write(_ ids: Set<UUID>, fileURL: URL?, defaults: UserDefaults) {
        if let fileURL {
            ProtectedUUIDSetStore.save(ids, fileURL: fileURL)
        } else {
            defaults.set(ids.map(\.uuidString), forKey: storageKey)
        }
    }

    nonisolated public static func persistedLockedIds(defaults: UserDefaults = .standard) -> Set<UUID> {
        read(fileURL: fileURL(for: defaults), defaults: defaults)
    }
}
