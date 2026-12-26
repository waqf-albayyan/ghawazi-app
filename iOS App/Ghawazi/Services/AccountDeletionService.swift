// Right-to-erasure: permanently delete the user's account + all data (SEC#30 / BAC#71 / UX#76).
//
// Two halves. (1) SERVER: a call to the `delete-account` edge function, which deletes the auth user —
// every public table (accounts, transactions, raw_messages, liabilities, categories, rules,
// review_queue, sync_state, audit_logs, shared_templates, profiles, import_jobs) has
// `on delete cascade` from auth.users, so one delete erases the whole server footprint. (2) DEVICE:
// wipe the local SwiftData store, every on-device UserDefaults store, and the Keychain, then sign out.
//
// A signed-in account's deletion REQUIRES the server call to succeed first — we never wipe the device
// while leaving server data orphaned. A local-only install (no account) just runs the local wipe.
import Foundation
import os
import Security
import WidgetKit   // D-07: reloadAllTimelines after purging the widget snapshot file

public enum AccountDeletionError: Error, Equatable, Sendable {
    /// The user is signed in but no deletion client is configured, so the server account can't be
    /// erased — we refuse rather than do a partial (device-only) delete.
    case serverUnavailable
    case server(status: Int)
    /// D-06 — one or more of the LOCAL wipe steps (repository `deleteAll()`) failed after any required
    /// server delete already succeeded. The UI must not report "deleted" as if nothing remained.
    case partialLocalWipe
}

extension AccountDeletionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .serverUnavailable:
            return String(localized: "account.delete.error.serverUnavailable",
                           defaultValue: "Couldn't reach the server to delete your account. Try again once you're online.")
        case .server:
            return String(localized: "account.delete.error.server",
                           defaultValue: "Couldn't delete your account right now. Try again.")
        case .partialLocalWipe:
            return String(localized: "account.delete.error.partialLocalWipe",
                           defaultValue: "Some data on this device couldn't be erased. Try again.")
        }
    }
}

/// Calls the server `delete-account` edge function for the authenticated caller.
public protocol AccountDeletionClient: Sendable {
    func deleteAccount() async throws
}

/// PostgREST/edge HTTP client for `delete-account` (mirrors `HTTPProfileClient`/`HTTPSyncClient`:
/// same `SupabaseConfig` base URL + bearer-token plumbing).
public struct HTTPAccountDeletionClient: AccountDeletionClient {
    private let config: SupabaseConfig
    private let accessToken: @Sendable () -> String?
    private let session: URLSession

    /// SH-051: default to the dedicated pinned/ephemeral edge session, NOT `URLSession.shared`. The
    /// right-to-erasure call carries a bearer JWT; a silent `.shared` default would ship it over system
    /// trust and a persistent on-disk cache. Production wiring still injects the shared pinned session
    /// (so pin rotation is centralized); the default just removes the unpinned footgun for any caller
    /// that forgets to pass one.
    public init(config: SupabaseConfig, accessToken: @escaping @Sendable () -> String?, session: URLSession = EdgeFunctionSession.make()) {
        self.config = config
        self.accessToken = accessToken
        self.session = session
    }

    private static func endpoint(_ config: SupabaseConfig, _ function: String) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/functions/v1/" + function) ?? config.url
    }

    public func deleteAccount() async throws {
        guard let token = accessToken() else { throw ProfileError.notAuthenticated }
        var request = URLRequest(url: Self.endpoint(config, "delete-account"))
        request.httpMethod = "POST"
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProfileError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw AccountDeletionError.server(status: http.statusCode) }
    }
}

/// The app and isolated tests share the server-first gate, D-06 failure handling and sign-out.
/// Require every effect explicitly. In particular, a private SwiftData container alone does not
/// isolate shared files, notifications, Keychain items or the process-wide verified AI grant.
@MainActor
struct AccountDeletionService {
    let authService: AuthService
    let deletionClient: (any AccountDeletionClient)?
    let cancelSync: @MainActor () async -> Void
    let deleteTransactions: @MainActor () async throws -> Void
    let deleteAccounts: @MainActor () async throws -> Void
    let clearIngestion: @MainActor () -> Void
    let clearReceipts: @MainActor () -> Void
    let wipeDevice: @MainActor () -> Void
    let egressLedger: DataEgressLedger
    let purgeAI: @MainActor () -> Void
    let hiddenAccounts: HiddenAccountStore
    let categoryLocks: CategoryPrivacyLockStore
    let parseFeedback: ParseFeedbackService
    let duressPIN: DuressPINService
    let clearNotifications: @MainActor () -> Void
    let resetEntitlement: @MainActor () -> Void
    // A content-free, app-local marker survives wiping the preferences domain.
    // Only explicit user confirmation can resume the local steps. Never replay DELETE.
    let recoveryURL: URL

    static var recoveryFile: URL {
        URL.applicationSupportDirectory.appendingPathComponent("account-erasure.pending")
    }

    func deleteAccount() async throws {
        await cancelSync()
        let manager = FileManager.default
        let resume = manager.fileExists(atPath: recoveryURL.path)
        if !resume {
            if authService.currentUserId != nil {
                guard let deletionClient else { throw AccountDeletionError.serverUnavailable }
                try await deletionClient.deleteAccount()
            }
            do {
                try manager.createDirectory(at: recoveryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1]).write(to: recoveryURL, options: [.atomic, .completeFileProtection])
                var marker = recoveryURL
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try marker.setResourceValues(values)
            } catch {
                // Still attempt every erasure step after server confirmation even
                // when storage is full. Keep the retry gate active on failure.
                AppLog.general.error("Could not persist account erasure progress")
            }
        }
        // D-06: COLLECT (rather than silently swallow via `try?`) the local-wipe step failures. The server
        // delete above has already succeeded (or there was no account), so a local failure now must not
        // read to the UI as "deleted" while the SwiftData ledger — including raw SMS text — is actually
        // still sitting on the device.
        var localWipeFailed = false
        do {
            try await deleteTransactions()
        } catch {
            localWipeFailed = true
            AppLog.general.error("Transaction cleanup did not complete")
        }
        do {
            try await deleteAccounts()
        } catch {
            localWipeFailed = true
            AppLog.general.error("Account cleanup did not complete")
        }
        clearIngestion()
        clearReceipts()
        wipeDevice()
        egressLedger.clear()
        // AI-3: explicitly purge cached extractions even though the device wipe also covers them.
        purgeAI()
        hiddenAccounts.clear()
        categoryLocks.clear()
        parseFeedback.clear()
        duressPIN.clearAll()
        // SEC-348 — cancel every scheduled/delivered notification (planned-payment reminders, digests,
        // salary/large-transaction nudges) so a pending alert can't fire after erasure and leak the prior
        // user's financial activity to whoever holds the device next. Offline-safe, best-effort.
        clearNotifications()
        resetEntitlement()
        await authService.signOut()
        // D-06: surface a typed failure AFTER every best-effort step above has still run (sign-out
        // included), so the calling UI can offer "some data could not be erased — retry" instead of
        // reporting success while live rows remain.
        if localWipeFailed { throw AccountDeletionError.partialLocalWipe }
        if manager.fileExists(atPath: recoveryURL.path) {
            do { try manager.removeItem(at: recoveryURL) }
            catch { throw AccountDeletionError.partialLocalWipe }
        }
    }
}

/// Erases all on-device app data. Used by account deletion; complements the SwiftData wipe (the stores'
/// `deleteAll()`) and the auth token clear (`authService.signOut()`).
/// One Keychain item `LocalDataWiper.wipeAll` must erase, as a named, injectable unit (S-3, audit
/// 2026-08-05).
///
/// These five clears are the right-to-erasure contract: after "delete my account" a reinstall must not
/// find a cached entitlement, a working decoy PIN, a surviving lockout counter, a key that decrypts an
/// old backup, or a trial-used marker. They were previously five inline statements in `wipeAll`, which
/// made them untestable in the lane that actually runs: the real Keychain does not persist on an
/// unsigned simulator, so the only tests touching them (`DecoyDataIsolationTests`) skip — and even when
/// they run on a signed build, they exercise temp-service stores that MIRROR the calls rather than
/// observing `wipeAll` make them. Deleting one was therefore invisible to CI.
///
/// Modelling each clear as a value fixes that without changing behaviour: `production` is the exact
/// same five operations in the same order, and a test can both assert the list is complete and pass
/// spies through `wipeAll(keychainSteps:)` to prove each one is actually invoked.
public struct KeychainErasureStep: Sendable {
    /// Stable identifier, used by tests to assert the production set is complete. Not user-facing.
    public let name: String
    /// The erasure itself. Every underlying store is best-effort and non-throwing (a Keychain failure
    /// must never trap a user's account deletion), so this is deliberately `Void`-returning.
    public let clear: @Sendable () -> Void

    public init(name: String, clear: @escaping @Sendable () -> Void) {
        self.name = name
        self.clear = clear
    }

    /// SH-047: the cached, server/StoreKit-attested entitlement — otherwise a reinstall resumes premium.
    public static let entitlementCache = KeychainErasureStep(name: "entitlementCache") {
        KeychainEntitlementCacheStore().clear()
    }
    /// SH-047: both the real and duress PIN hashes, via the default device-only Keychain store —
    /// otherwise a reinstall still validates the old decoy PIN.
    public static let duressPINs = KeychainErasureStep(name: "duressPINs") {
        DuressPINService().clearAll()
    }
    /// SEC-19: `clearAll()` above removes only the PIN hashes. The brute-force attempt/lockout counter is
    /// a SEPARATE Keychain item (`KeychainPINAttemptStore`, account "attempts"), so erasure would
    /// otherwise leave lockout state behind for a reinstall. Idempotent.
    public static let pinAttempts = KeychainErasureStep(name: "pinAttempts") {
        KeychainPINAttemptStore().clearAttempts()
    }
    /// SH-047: the auto-backup AES key, so a surviving encrypted backup file cannot be decrypted after
    /// erasure. See `clearBackupKey` for why the item is deleted directly rather than via the store.
    public static let backupKey = KeychainErasureStep(name: "backupKey") {
        LocalDataWiper.clearBackupKey()
    }
    /// SEC-325: the device-local trial marker — so erasure neither leaves a "trial used" marker that
    /// survives a reinstall nor silently re-grants the trial. The marker is authoritative either way.
    public static let trialMarker = KeychainErasureStep(name: "trialMarker") {
        KeychainTrialStore().clear()
    }

    /// The production set, in the order `wipeAll` runs them. Adding a Keychain-backed store anywhere in
    /// the app means adding it here — `LocalDataWiperKeychainWiringTests` pins this list by name, so a
    /// deletion fails the build rather than silently shipping data that outlives account deletion.
    public static let production: [KeychainErasureStep] = [
        .entitlementCache, .duressPINs, .pinAttempts, .backupKey, .trialMarker,
    ]
}

public enum LocalDataWiper {
    /// Remove the entire app `UserDefaults` domain (drift captures, balance ledger, learned rules,
    /// telemetry counters, custom templates, the tier mirror, every preference), the App-Group suite
    /// (SH-046: the widget snapshot + quick-add presets live there, NOT in the standard domain — so the
    /// last balance would otherwise still render on the Home-Screen widget after "delete my account"),
    /// the Keychain entitlement cache, and the Keychain duress/decoy PIN (SH-047: otherwise a re-install
    /// still validates the old decoy PIN). Idempotent.
    ///
    /// SH-047 (completed): the auto-backup AES key in `KeychainBackupKeyStore` IS cleared here, via
    /// `clearBackupKey(...)` below. That store (in `BackupService.swift`, outside this file's ownership)
    /// exposes no `clear()`, so rather than wait on a cross-file edit we delete the exact same Keychain
    /// item directly using the store's public default `service`/`account` identifiers. Without this, a
    /// re-install could still decrypt any surviving encrypted backup with the persisted key.
    public static func wipeAll(
        bundleId: String? = Bundle.main.bundleIdentifier,
        keychainSteps: [KeychainErasureStep] = KeychainErasureStep.production
    ) {
        if let bundleId {
            UserDefaults.standard.removePersistentDomain(forName: bundleId)
        }
        // SH-046: the App-Group suite is a SEPARATE persistent domain `removePersistentDomain(forName:
        // bundleId)` never touches. Clear it so no balance/preset survives erasure on the widget.
        if let appGroup = WidgetSnapshotStore.appGroupIdentifier {
            UserDefaults(suiteName: appGroup)?.removePersistentDomain(forName: appGroup)
        }
        // S-3 (audit 2026-08-05): every Keychain erasure runs through `KeychainErasureStep.production`
        // rather than as five inline statements. Behaviour is identical — same stores, same order — but
        // the list is now a value a test can assert against, and `keychainSteps` is a seam a test can
        // substitute with spies. Before this, the ONLY tests covering these five clears were the three in
        // `DecoyDataIsolationTests` that skip on an unsigned simulator (no real Keychain persistence), and
        // even those only MIRRORED the calls against temp-service stores — they never asserted that
        // `wipeAll` still makes them. Deleting a clear from this list therefore used to ship green in
        // every lane, including a signed one. Now it fails `LocalDataWiperKeychainWiringTests`.
        for step in keychainSteps { step.clear() }
        // SEC-222: the raw-message drift corpus, merchant aliases, and account mappings live in
        // FILE-backed stores (not the UserDefaults domain wiped above), so removing the app domain alone
        // leaves the on-disk raw-message corpus behind. Purge those files explicitly on account deletion.
        DriftCaptureStore.purgeAll()
        // AI-3: the on-device dedup/LRU cache for cloud AI extractions is ALSO file-backed, outside the
        // UserDefaults domain wiped above, and may hold extraction results derived from the raw messages
        // just purged. Purge it too so no cached AI reading of a deleted account's messages survives.
        AIResultCache.purgeAll()
        // (SEC-325's trial-marker clear now runs above, as `KeychainErasureStep.trialMarker`.)
        // D-07: none of the above touches quarantined corrupt-store copies / pre-migration sidecars, the
        // backup ARTIFACT files themselves (only the encryption KEY was cleared above), or the widget
        // snapshot FILE — all of which sit outside the UserDefaults domain / Keychain items cleared so far.
        purgeQuarantinedStoreCopies()
        purgeBackupFiles()
        purgeWidgetSnapshot()
        // D-07: the sync baseline (`ghawazi-sync-state.json`) holds the FULL [Account]/[Transaction] set
        // the server last agreed to, and the SEC-100 recovery store holds rows staged for undelete. Both
        // are plain JSON in Application Support — outside the UserDefaults domain, the App-Group suite,
        // the Keychain, and the SwiftData store cleared above — so erasure left a complete, readable copy
        // of the user's ledger on disk. Purge them here.
        purgeSyncFiles()
    }

    /// D-07 — remove the sync-adjacent Application-Support JSON files. Names come from
    /// `SyncFileLocations` so adding a new one cannot silently escape erasure. Idempotent: a missing file
    /// is a no-op.
    static func purgeSyncFiles(in directory: URL? = nil) {
        let manager = FileManager.default
        for name in SyncFileLocations.allFileNames {
            let url = directory?.appendingPathComponent(name) ?? SyncFileLocations.applicationSupportFile(name)
            try? manager.removeItem(at: url)
        }
    }

    /// D-07 — purge every quarantined corrupt-store copy (`…store<ext>.corrupt-<epoch>-<uuid>`, written by
    /// `PersistenceController.quarantineStore` on a corruption recovery) and any leftover `.premigration`
    /// sidecar. These sit NEXT TO the live SwiftData store and are untouched by `deleteAll()` /
    /// `removePersistentDomain`, so erasure would otherwise leave a full byte copy of the user's OLD
    /// ledger on disk.
    static func purgeQuarantinedStoreCopies() {
        let storeURL = PersistenceController.defaultStoreURL
        let directory = storeURL.deletingLastPathComponent()
        let baseName = storeURL.lastPathComponent
        let manager = FileManager.default
        guard let contents = try? manager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in contents where name.hasPrefix(baseName)
            && (name.contains(".corrupt-") || name.hasSuffix(PersistenceController.preMigrationSuffix)) {
            try? manager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// D-07 — remove the auto-backup FILE at both the current (`ghawazi-backup.csv`) and legacy
    /// (plaintext `ghawazi-backup.json`) names, at both the local Application-Support fallback and
    /// (best-effort) the iCloud container. `wipeAll()` only clears the backup encryption KEY — the
    /// artifact BYTES (for a legacy pre-encryption backup, human-readable PLAINTEXT) were otherwise left
    /// on disk after "delete my account".
    static func purgeBackupFiles() {
        let manager = FileManager.default
        var candidates: [URL] = []
        if let local = try? FileBackupDestination.localFallback() { candidates.append(local.url) }
        if let localLegacy = try? FileBackupDestination.localFallback(fileName: FileBackupDestination.legacyFileName) {
            candidates.append(localLegacy.url)
        }
        if let cloud = try? FileBackupDestination.iCloudDocuments() { candidates.append(cloud.url) }
        if let cloudLegacy = try? FileBackupDestination.iCloudDocuments(fileName: FileBackupDestination.legacyFileName) {
            candidates.append(cloudLegacy.url)
        }
        for url in candidates {
            try? manager.removeItem(at: url)
        }
    }

    /// D-07 / J5-02 — erase the widget snapshot FILE (not just the App-Group UserDefaults domain cleared
    /// above) and reload the widget timelines, so a deleted user's balance doesn't keep rendering on the
    /// Home-Screen widget indefinitely.
    static func purgeWidgetSnapshot() {
        WidgetSnapshotStore.removeSnapshotFile()
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// SH-047: delete the `KeychainBackupKeyStore` auto-backup encryption key from the Keychain.
    ///
    /// `KeychainBackupKeyStore` (BackupService.swift) has no `clear()` and is not in this file's
    /// ownership, so we reconstruct the exact same query from its public default `service`/`account`
    /// constants and the same modern-data-protection / non-synchronizable attributes it stores under,
    /// then `SecItemDelete`. The defaults match `KeychainBackupKeyStore.init`; if production ever wires a
    /// non-default service/account, pass them through and this stays correct. Idempotent —
    /// `errSecItemNotFound` is a no-op success.
    ///
    /// Self-contained on purpose: it avoids a cross-file edit to add `KeychainBackupKeyStore.clear`,
    /// while still completing the erasure guarantee. If `KeychainBackupKeyStore.clear` is later added,
    /// this can delegate to it.
    static func clearBackupKey(service: String = "net.albayyan.ghawazi.backup",
                               account: String = "auto-backup-key") {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        // D-08: the auto-backup key now has TWO possible Keychain items — the legacy device-only one and
        // the new iCloud-Keychain-synchronizable one (`KeychainBackupKeyStore`). Erasure must remove BOTH,
        // or a reinstall / a new device signed into the same iCloud account could still decrypt a
        // surviving encrypted backup via the synced item.
        var legacy = base; legacy[kSecAttrSynchronizable as String] = false
        var synced = base; synced[kSecAttrSynchronizable as String] = true
        SecItemDelete(legacy as CFDictionary)
        SecItemDelete(synced as CFDictionary)
    }
}
