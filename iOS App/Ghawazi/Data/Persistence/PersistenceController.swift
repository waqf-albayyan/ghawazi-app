// Sets up the local store (SwiftData) and owns the migration strategy.
//
// PERSISTENCE CHOICE — SwiftData (decided v0.1.5)
// SwiftData is chosen over Core Data for:
//   - Native Swift value-type ergonomics (no NSManagedObject subclasses)
//   - Macro-driven model definitions that stay close to the domain
//   - First-class async/actor support via @ModelActor
//   - Clean Codable + Sendable story for DTOs
//
// MIGRATION STRATEGY
// Every schema change so far is ADDITIVE — a new model (AccountDTO) or an additive *optional* column
// (`rawMessage`, `statusRaw`, `currencyScale`). SwiftData handles these with **automatic lightweight
// migration**, which infers the change from the store's actual columns and needs no version match.
//
// We deliberately do NOT pass a staged `migrationPlan` (INF#44): because every `VersionedSchema` below
// references the **live** model types, they all carry the current model shape and hash to the same
// checksum. A staged plan then (a) collides checksums ("Duplicate version checksums detected") and
// (b) cannot place an existing store whose recorded checksum changed after a model edit ("Cannot use
// staged migration with an unknown model version") — i.e. it would crash on the next app upgrade, not
// just in tests. Automatic lightweight migration sidesteps both for additive changes.
//
// When a TRUE transform migration is ever needed (a column type change / data rewrite), reintroduce a
// staged plan whose versioned schemas embed FROZEN copies of the models (separate types, not the live
// ones, so their checksums stay distinct), and test it against a pre-migration fixture store first.
// (A staged plan must NOT be added preemptively: an existing store created under the no-plan regime can
// record a version the plan doesn't know, and SwiftData then crashes the upgrade with "Cannot use staged
// migration with an unknown model version" — worse than the problem it would solve.)
//
// GZ-DATA-LOSS (recovery is fail-SAFE, not fail-destructive) — the critical invariant of this file:
// a store-open failure may quarantine the store when the bytes are POSITIVELY corrupt
// (`isLikelyCorruption`). Every other failure — above all a schema/migration incompatibility, where the
// data is perfectly intact and only THIS binary can't open it — must PRESERVE the store untouched and
// run this launch on a throwaway in-memory container (launch-blocked UI), so a future build (or a manual
// restore) recovers the real data. Historically the recovery path quarantined + started fresh on ANY
// non-locked failure, so a routine migration hiccup after an app update read to the user as "all my data
// reset". Losing a finance app's ledger is far worse than refusing to launch until the next update.

import SwiftData
import Foundation
import UIKit   // D-05/E-09: UIApplication.isProtectedDataAvailable probe (main-app target only)

// MARK: - Versioned schemas

enum SchemaV1: VersionedSchema {
    static var versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] { [TransactionDTO.self] }
}

/// v2 (v0.5.0) — adds `AccountDTO`. Adding a brand-new model creates a new table and leaves
/// existing `TransactionDTO` rows untouched, so the V1→V2 step is a `.lightweight` migration.
enum SchemaV2: VersionedSchema {
    static var versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] { [TransactionDTO.self, AccountDTO.self] }
}

/// v3 (v0.13.x). Home of the additive **optional** columns added on the live
/// `TransactionDTO`: `rawMessage`, `statusRaw` (settlement state, v0.13.8), and `currencyScale`
/// (persisted minor-unit scale, INF#44). These are migrated automatically (see the MIGRATION STRATEGY
/// note at the top of this file); the `SchemaV1`/`SchemaV2` enums are retained only as version history.
enum SchemaV3: VersionedSchema {
    static var versionIdentifier = Schema.Version(3, 0, 0)
    static var models: [any PersistentModel.Type] { [TransactionDTO.self, AccountDTO.self] }
}

/// Additive optional settlement and account removal fields plus a separate local sync outbox.
enum SchemaV4: VersionedSchema {
    static var versionIdentifier = Schema.Version(4, 0, 0)
    static var models: [any PersistentModel.Type] { [TransactionDTO.self, AccountDTO.self, SyncDeletionIntent.self] }
}

// MARK: - Controller

/// Owns the `ModelContainer` and is the single place that configures storage.
///
/// Pass `inMemory: true` for tests and SwiftUI previews — data is discarded on process exit.
/// The shared instance uses a real on-disk store in the app's default location.
final class PersistenceController: Sendable {

    static let shared   = PersistenceController(inMemory: false)
    static let preview  = PersistenceController(inMemory: true)

    let container: ModelContainer

    /// D-05 — true for the remainder of this process when `init` fell back to a throwaway in-memory
    /// container instead of the real on-disk store (device locked / protected data unavailable at cold
    /// start, or the last-resort disk-full stub). Writes made against `container` while this is `true`
    /// are NOT durable — they evaporate the moment the process exits, silently, with no error thrown.
    /// Callers that must not tell the user something was saved when it wasn't (e.g.
    /// `ForwardMessageIntent`) check this BEFORE ingesting. Never set for the `inMemory: true`
    /// (tests/previews) construction path — that's an intentional, expected in-memory store, not a
    /// fallback.
    public private(set) static var isEphemeralFallback: Bool = false

    init(inMemory: Bool = false) {
        let schema = Schema(SchemaV4.models)
        let config = ModelConfiguration(isStoredInMemoryOnly: inMemory)

        // In-memory stores (tests / previews) have no on-disk file: there is nothing to corrupt,
        // snapshot, or quarantine, and a failure to open one is a programming error, not a field
        // condition — so they keep the simple direct path. The on-disk store goes through the
        // hardened open below (II-080/II-081/II-082).
        if inMemory {
            do {
                container = try ModelContainer(for: schema, configurations: config)
            } catch {
                fatalError("SwiftData in-memory container could not be created: \(error)")
            }
            return
        }

        // II-081 — Pre-migration local-store backup snapshot. Copy the live store to a sidecar BEFORE
        // SwiftData touches it, so the FIRST true transform migration (GI#51) can be rolled back
        // on-device if it corrupts the store. Best-effort: a snapshot failure never blocks launch.
        DurabilityWriteGate.registerPersistentStore(config.url)
        let madeSnapshot = Self.snapshotStoreBeforeMigration(storeURL: config.url)

        // II-080 — Local-store corruption recovery path. A corrupted SQLite store (interrupted
        // migration, disk full, a botched first transform migration) used to hit `fatalError` and
        // brick the install in a launch-loop on EVERY cold start, with no path out. Instead we open
        // once, and on failure quarantine the bad store and start fresh so the app always launches —
        // offline-first guarantee: manual entry must always work even after a store wipe. The
        // recovered, empty store is then a clean slate that the app layer can repopulate from the
        // most recent local/iCloud `BackupService` artifact (see `needsRecoveryRestore`).
        do {
            container = try Self.openContainer(schema: schema, config: config)
            // D-05/E-09: a direct open succeeded, so any earlier "protected data unavailable" launch is
            // over — clear the flag so a stale one-launch note doesn't linger.
            Self.clearProtectedDataUnavailableAtLaunch()
            // GZ-DATA-LOSS: a clean open also ends any prior launch-blocked / "couldn't open your data"
            // state — e.g. an update that fixes a migration finally opens the store that the previous
            // build had to preserve-and-block on. Clear both so the app returns to normal on that launch.
            Self.clearLaunchBlocked()
            Self.clearStoreUnopenablePreserved()
            Self.isEphemeralFallback = false
        } catch {
            // II-082 — capture the load/migration failure as a countable, on-device diagnostic before
            // we recover, so a corrupt-store launch becomes a signal rather than an invisible event.
            Self.diagnostics.recordStoreOpenFailure(error)
            container = Self.recover(schema: schema, config: config, triggeringError: error)
        }

        // SEC-02 — data-at-rest protection for the finance DB. Without this the SQLite store
        // inherits the iOS default (CompleteUntilFirstUserAuthentication), readable any time
        // after first unlock — exposing the full ledger to forensic extraction on a powered-on
        // lost/stolen device. We raise it to `completeUnlessOpen`: the file is encrypted while
        // locked, yet the background ForwardMessageIntent ingestion path can still WRITE to an
        // already-open store while the device is locked. In-memory stores have no file to protect.
        guard !Self.isEphemeralFallback else { return }
        Self.applyFileProtection(.completeUnlessOpen, to: config.url)

        // SEC-238 — the store is now open (migration succeeded, or a snapshot rollback recovered it),
        // so the pre-migration byte copy taken above has served its purpose. Purge it so a second full
        // copy of the finance DB isn't left protected-but-present on disk after every successful launch.
        if madeSnapshot && !Self.needsRecoveryRestore() {
            Self.purgePreMigrationSnapshot(storeURL: config.url)
        }
    }

    /// The on-disk store URL for a real (non-in-memory) container — the SAME `ModelConfiguration` default
    /// SwiftData resolves in `init`. Exposed so another owner (`LocalDataWiper`, D-07) can locate the
    /// quarantine/pre-migration sidecar files next to the live store without duplicating SwiftData's
    /// URL-resolution logic.
    static var defaultStoreURL: URL {
        ModelConfiguration(isStoredInMemoryOnly: false).url
    }

    /// Single place that opens the on-disk container. Kept separate so both the first attempt and the
    /// post-recovery retry use identical configuration (II-080).
    ///
    /// No staged migrationPlan: rely on automatic lightweight migration for the additive-only changes
    /// this app makes (see the MIGRATION STRATEGY note above). A staged plan over live-type schemas
    /// crashes on upgrade with duplicate/unknown-version errors.
    private static func openContainer(schema: Schema, config: ModelConfiguration) throws -> ModelContainer {
        try ModelContainer(for: schema, configurations: config)
    }

    /// D-05 / E-09 — true when a store-open failure is plausibly caused by the device being LOCKED
    /// (protected data unavailable) rather than genuine corruption. A background launch — e.g. a Shortcuts
    /// SMS-forward automation reaching `PersistenceController.shared` for the FIRST time in a fresh process
    /// while the phone is locked — can fail to open the `.completeUnlessOpen`-protected store even though
    /// it is perfectly healthy. Mistaking that for corruption and quarantining it would destroy good data.
    static func isProtectedDataUnavailable(_ error: Error) -> Bool {
        // Primary signal: the OS itself reports protected data unavailable right now (no first-unlock yet
        // this boot). Safe to read here — this file compiles only into the main app target, never an
        // extension, so `UIApplication.shared` is always valid in this process.
        if !UIApplication.shared.isProtectedDataAvailable { return true }
        // Secondary signal: the underlying error is itself a file-protection/permission failure — some
        // SwiftData/SQLite failures surface as a wrapped Cocoa error rather than tripping the flag above.
        let nsError = error as NSError
        var candidates = [nsError]
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError { candidates.append(underlying) }
        return candidates.contains { candidate in
            (candidate.domain == NSCocoaErrorDomain && candidate.code == NSFileReadNoPermissionError)
                || candidate.code == Int(errSecInteractionNotAllowed)
        }
    }

    /// Flatten an error and its `NSUnderlyingErrorKey` chain to `NSError`s, so a classifier can inspect a
    /// wrapped SQLite/Core Data cause and not just the outermost SwiftData wrapper. Bounded to avoid a
    /// pathological cycle.
    static func flattenErrorChain(_ error: Error) -> [NSError] {
        var out: [NSError] = []
        var current: NSError? = error as NSError
        var guardCount = 0
        while let e = current, guardCount < 8 {
            out.append(e)
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            guardCount += 1
        }
        return out
    }

    /// GZ-DATA-LOSS — POSITIVELY identify a store-open failure as genuine on-disk CORRUPTION (the bytes
    /// are unreadable), as distinct from a schema/migration incompatibility (the store is intact, this
    /// binary just can't migrate it) or any unknown error.
    ///
    /// Deliberately CONSERVATIVE — it returns `true` only for signatures that mean the data is already
    /// unrecoverable, and treats everything it is unsure about as NOT corruption. That asymmetry is the
    /// whole point: the only failure allowed to quarantine a finance ledger is one where the ledger is provably
    /// already gone. A false "not corrupt" merely blocks this launch (data preserved for a later build);
    /// a false "corrupt" would destroy good data. We accept the former, never the latter.
    ///
    /// Notably EXCLUDED (these are migration, not corruption): `NSPersistentStoreIncompatibleVersionHash`
    /// and the `NSMigration*` family — an incompatible version hash is exactly "this binary can't open a
    /// perfectly good older store", the reset case we are fixing.
    static func isLikelyCorruption(_ error: Error) -> Bool {
        for e in flattenErrorChain(error) {
            // SQLite result codes wrapped by Core Data: 11 = SQLITE_CORRUPT ("database disk image is
            // malformed"), 26 = SQLITE_NOTADB ("file is not a database"). These mean the file is dead.
            if e.domain == "NSSQLiteErrorDomain" && (e.code == 11 || e.code == 26) { return true }
            // The file itself is corrupt/unreadable at the Cocoa layer.
            if e.domain == NSCocoaErrorDomain && e.code == NSFileReadCorruptFileError { return true }
        }
        return false
    }

    /// Only if even a fresh store cannot be created (disk full) do we fall back to a throwaway in-memory
    /// stub (E-12) — there is no safe on-disk fallback left. Returns the recovered container.
    private static func recover(schema: Schema, config: ModelConfiguration, triggeringError: Error) -> ModelContainer {
        // D-05 / E-09: a locked-device open failure is NOT corruption. Skip both quarantine tiers entirely
        // — the real store is left completely untouched on disk for the next successful open (e.g. once
        // the device unlocks) — and fall back to a throwaway in-memory container just for this launch, so
        // the process can still run rather than wiping/quarantining a healthy ledger on a false positive.
        if isProtectedDataUnavailable(triggeringError) {
            diagnostics.recordProtectedDataUnavailable()
            markProtectedDataUnavailableAtLaunch()
            if let stub = try? ModelContainer(
                for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            ) {
                // D-05: mark the throwaway stub so callers (ForwardMessageIntent) don't ingest into a
                // container that will silently evaporate on process exit.
                isEphemeralFallback = true
                return stub
            }
            fatalError("Protected store unavailable and in-memory fallback failed")
        }

        let storeFileExisted = FileManager.default.fileExists(atPath: config.url.path)
        // GZ-DATA-LOSS — the fail-SAFE gate. A store that EXISTS but is NOT positively corrupt is almost
        // always a schema/migration incompatibility: the ledger is intact, only this binary can't open it.
        // NEVER wipe it. Leave every byte on disk untouched, run this launch on a throwaway in-memory stub
        // (writes are ephemeral + flagged), and raise the launch-blocked UI so the user sees "your data is
        // safe, update the app" instead of a silently-emptied ledger. A later build that can open the
        // store recovers the real data with zero loss.
        if storeFileExisted && !isLikelyCorruption(triggeringError) {
            diagnostics.recordStoreUnopenablePreserved(triggeringError)
            markStoreUnopenablePreserved()
            markLaunchBlocked()
            if let stub = try? ModelContainer(
                for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            ) {
                isEphemeralFallback = true
                return stub
            }
            fatalError("Preserved store unavailable and in-memory fallback failed")
        }

        do {
            if storeFileExisted {
                // Persist both interlocks before the first rename. The current backup files
                // remain pinned in place even if the process dies before a new store opens.
                try SyncRecovery.shared.suspend()
                markNeedsRecoveryRestore()
                guard UserDefaults.standard.synchronize(), needsRecoveryRestore() else {
                    throw DurabilityArchiveError.restoreJournalUnavailable
                }
                try quarantineStore(at: config.url)
            }
            let fresh = try openContainer(schema: schema, config: config)
            diagnostics.recordRecoveryStartedFresh()
            clearLaunchBlocked()
            clearStoreUnopenablePreserved()
            return fresh
        } catch {
            // Even a brand-new store could not be created (e.g. disk full): only NOW is the install
            // genuinely unusable. Capture it, then — E-12 — fall back to a throwaway in-memory stub
            // instead of `fatalError`-ing into a permanent crash-loop. Nothing new was written to disk, so
            // freeing space and relaunching recovers normally; `launchBlocked` tells the app layer
            // (GhawaziApp) to show an explanatory full-screen state instead of silently running on data
            // that vanishes the moment the app is killed.
            diagnostics.recordRecoveryFailed(error)
            markLaunchBlocked()
            if let stub = try? ModelContainer(
                for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
            ) {
                // D-05: same throwaway-stub guard as the locked-device path above — this container's
                // writes evaporate on process exit too.
                isEphemeralFallback = true
                return stub
            }
            fatalError("SwiftData container could not be created even as an in-memory stub: \(error)")
        }
    }

    // MARK: - E-12 — launch-blocked flag (disk full / no usable store even after recovery)

    /// UserDefaults key set when even a fresh on-disk store could not be created this launch and the app
    /// is running on a throwaway in-memory stub. `GhawaziApp` reads this at startup to show a full-screen
    /// blocking state instead of silently running on data that disappears when the app is killed.
    static let launchBlockedKey = "ghawazi.persistence.launchBlocked"

    static func markLaunchBlocked(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: launchBlockedKey)
    }

    /// True when the CURRENT launch (or an unresolved previous one) fell back to an in-memory stub.
    static func isLaunchBlocked(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: launchBlockedKey)
    }

    /// Clear the flag — called whenever `init` opens the real on-disk store successfully (directly, via
    /// pre-migration rollback, or via a fresh post-quarantine store), so a fixed disk-space issue clears
    /// the blocking state on the very next successful launch.
    static func clearLaunchBlocked(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: launchBlockedKey)
    }

    // MARK: - GZ-DATA-LOSS — store-preserved flag (open failed, data intact and NOT wiped)

    /// UserDefaults key set when a store-open failure was determined to be a schema/migration
    /// incompatibility (or any non-corruption failure) rather than genuine corruption, so recovery
    /// PRESERVED the on-disk store untouched and ran this launch on a throwaway in-memory stub. The app
    /// layer reads it to show "this version couldn't open your data — it's safe, update the app" instead
    /// of the generic disk-full copy. Distinct from `launchBlockedKey` (which is also set) so the UI can
    /// tell "your data is safe, wrong version" apart from "your storage is full".
    static let storeUnopenablePreservedKey = "ghawazi.persistence.storeUnopenablePreserved"

    static func markStoreUnopenablePreserved(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: storeUnopenablePreservedKey)
    }

    /// True when the last launch could not open the on-disk store but PRESERVED it (no wipe) because the
    /// failure was not corruption — the user's data is intact on disk, waiting for a build that can open it.
    static func isStoreUnopenablePreserved(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: storeUnopenablePreservedKey)
    }

    static func clearStoreUnopenablePreserved(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storeUnopenablePreservedKey)
    }

    /// D-05 / E-09 — UserDefaults key noting that THIS launch treated a store-open failure as a locked-
    /// device condition (not corruption) and ran on a throwaway in-memory container instead. Diagnostic
    /// only today; exposed for tests and a future support/retry surface.
    static let protectedDataUnavailableAtLaunchKey = "ghawazi.persistence.protectedDataUnavailableAtLaunch"

    static func markProtectedDataUnavailableAtLaunch(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: protectedDataUnavailableAtLaunchKey)
    }

    static func isProtectedDataUnavailableAtLaunch(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: protectedDataUnavailableAtLaunchKey)
    }

    static func clearProtectedDataUnavailableAtLaunch(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: protectedDataUnavailableAtLaunchKey)
    }

    /// Applies `protection` to the SwiftData store file and its `-wal` / `-shm` sibling files.
    /// Best-effort: a finance DB must be protected at rest, but a transient attribute-set failure
    /// must not crash launch — the container is already valid. Exposed `static` so a test can
    /// assert the attribute is present on the on-disk store (SEC-02).
    static func applyFileProtection(_ protection: FileProtectionType, to storeURL: URL) {
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: protection]
        for url in storeFileURLs(for: storeURL) where manager.fileExists(atPath: url.path) {
            try? manager.setAttributes(attributes, ofItemAtPath: url.path)
        }
    }

    /// The store file plus its write-ahead-log (`-wal`) and shared-memory (`-shm`) siblings,
    /// which hold the same financial data and must carry the same protection class.
    static func storeFileURLs(for storeURL: URL) -> [URL] {
        let base = storeURL.path
        return [
            storeURL,
            URL(fileURLWithPath: base + "-wal"),
            URL(fileURLWithPath: base + "-shm")
        ]
    }

    // MARK: - II-081 — Pre-migration snapshot / on-device rollback

    /// Sidecar suffix for the pre-migration copy of each store file (`…store.premigration`).
    static let preMigrationSuffix = ".premigration"

    /// Copy the live store (and its `-wal`/`-shm` siblings) to `…premigration` sidecars BEFORE the
    /// container is opened — i.e. before SwiftData can run an automatic or (future) staged migration.
    ///
    /// Why: the first TRUE transform migration (column-type change / data rewrite, GI#51) is the one
    /// that can corrupt the store in place. With a byte copy taken just before, a corrupting migration
    /// remains available for manual recovery. Never overlay an unverified snapshot on the live store.
    ///
    /// Best-effort and idempotent: preserve existing recovery sidecars, and any failure (no store yet on a
    /// clean install, disk pressure) is swallowed — a snapshot is a safety net, never a launch blocker.
    ///
    /// SEC-238 — the sidecar is a full byte copy of the finance DB, so it MUST carry the same at-rest
    /// protection as the live store (`.completeUnlessOpen`); an unprotected snapshot would re-expose the
    /// whole ledger to forensic extraction on a locked device even though the store itself is protected.
    @discardableResult
    static func snapshotStoreBeforeMigration(storeURL: URL) -> Bool {
        let manager = FileManager.default
        let files = storeFileURLs(for: storeURL)
        guard manager.fileExists(atPath: storeURL.path),
              !files.contains(where: { manager.fileExists(atPath: preMigrationURL(for: $0).path) }) else { return false }
        do {
            for url in files where manager.fileExists(atPath: url.path) {
                let sidecar = preMigrationURL(for: url)
                try manager.copyItem(at: url, to: sidecar)
                try manager.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: sidecar.path)
            }
            return true
        } catch { return false }
    }

    /// SEC-238 — delete the `.premigration` sidecars after the store has opened successfully.
    ///
    /// Once the container is open the migration has succeeded (or there was nothing to migrate), so the
    /// pre-migration byte copy has served its purpose. Leaving it on disk would keep a second full copy
    /// of the finance DB around indefinitely — a needless at-rest exposure and backup-bloat surface — so
    /// we purge it. Best-effort per file; a purge failure never blocks launch (the container is valid).
    static func purgePreMigrationSnapshot(storeURL: URL) {
        let manager = FileManager.default
        for url in storeFileURLs(for: storeURL) {
            let sidecar = preMigrationURL(for: url)
            try? manager.removeItem(at: sidecar)
        }
    }

    /// The `…premigration` sidecar URL for a given store file.
    static func preMigrationURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + preMigrationSuffix)
    }

    // MARK: - II-080 — Corruption recovery (quarantine + fresh start)

    /// Move the primary last. If any rename fails, preserve every byte and fail closed.
    static func quarantineStore(at storeURL: URL) throws {
        let manager = FileManager.default
        let suffix = ".corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)"
        var moved: [(URL, URL)] = []
        let files = storeFileURLs(for: storeURL) + [storeURL.appendingPathExtension("capture-claims")]
        do {
            for url in files.reversed() where manager.fileExists(atPath: url.path) {
                let saved = URL(fileURLWithPath: url.path + suffix)
                try manager.moveItem(at: url, to: saved)
                moved.append((saved, url))
            }
        } catch {
            for (saved, live) in moved.reversed() { try? manager.moveItem(at: saved, to: live) }
            throw error
        }
    }

    static let needsRecoveryRestoreKey = "ghawazi.persistence.needsRecoveryRestore"

    /// Set after a fresh-start recovery so the app launch path can repopulate the empty store from the
    /// most recent local/iCloud backup (the actual `BackupService.restore()` happens at the app layer,
    /// which has the repositories + async context the synchronous `init` here does not — see hubNeeds).
    static func markNeedsRecoveryRestore(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: needsRecoveryRestoreKey)
    }

    /// True when the last launch recovered from a corrupted store and the store should be restored from
    /// backup. Read by the app layer; cleared via `clearNeedsRecoveryRestore` once a restore is run.
    static func needsRecoveryRestore(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: needsRecoveryRestoreKey)
    }

    /// Clear the recovery-restore flag once the app layer has run (or declined) the backup restore.
    static func clearNeedsRecoveryRestore(defaults: UserDefaults = .standard) {
        defaults.set(false, forKey: needsRecoveryRestoreKey)
    }

    // MARK: - II-082 — Persistence-failure diagnostics (opt-in, on-device)

    /// The shared diagnostics recorder for store-load / migration failures.
    static let diagnostics = PersistenceDiagnostics()
}

/// II-082 — Counts-only, **on-device, opt-in** recorder for SwiftData store-load / migration failures.
///
/// The first real breaking migration (GI#51) could fail silently at launch and leave the user with a
/// blank ledger and no signal home. This turns that into a countable diagnostic.
///
/// Privacy posture (matches the product rules + the existing `Telemetry`/`TelemetryUploader` design):
///   • **On-device only here.** Counters live in `UserDefaults`; nothing is uploaded by this type.
///   • **Opt-in / consent-gated for any upload.** Recording always happens locally (so a support flow
///     or the next launch can read it), but the SEPARATELY-consented upload feeding
///     `captureError(.persistence,…)` must be wired in `Telemetry`/`TelemetryUploader` and is gated on
///     the existing telemetry consent (`Telemetry.enabledKey`, default OFF). No body/PII is ever held —
///     only counts and the error's coarse type string.
final class PersistenceDiagnostics: @unchecked Sendable {

    /// UserDefaults keys for the counts-only persistence-failure tallies.
    enum Key {
        static let storeOpenFailures   = "ghawazi.persistence.diag.storeOpenFailures"
        static let rolledBackPreMigration = "ghawazi.persistence.diag.rolledBackPreMigration"
        static let recoveryStartedFresh = "ghawazi.persistence.diag.recoveryStartedFresh"
        static let recoveryFailed      = "ghawazi.persistence.diag.recoveryFailed"
        /// GZ-DATA-LOSS — a store-open failure was PRESERVED (not corruption): the store was left intact on
        /// disk and this launch ran ephemerally. A non-zero count here is the fingerprint of the "data
        /// reset after update" class of bug being caught and made non-destructive.
        static let storeUnopenablePreserved = "ghawazi.persistence.diag.storeUnopenablePreserved"
        /// D-05 / E-09 — a store-open failure was attributed to protected data being unavailable (locked
        /// device) rather than corruption, so recovery skipped quarantine entirely.
        static let protectedDataUnavailable = "ghawazi.persistence.diag.protectedDataUnavailable"
        /// Coarse type of the most recent failure (e.g. the error's type name) — no message, no PII.
        static let lastFailureKind     = "ghawazi.persistence.diag.lastFailureKind"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// A store/migration open attempt failed (before recovery). Bumps the counter and records the
    /// coarse error TYPE only (never the localized description, which could embed a path).
    func recordStoreOpenFailure(_ error: Error) {
        increment(Key.storeOpenFailures)
        defaults.set(String(describing: type(of: error)), forKey: Key.lastFailureKind)
    }

    /// Recovery rolled back the pre-migration snapshot and reopened the store with no data loss (II-081).
    func recordRolledBackPreMigration() { increment(Key.rolledBackPreMigration) }

    /// Recovery quarantined the bad store and successfully opened a fresh empty one (II-080).
    func recordRecoveryStartedFresh() { increment(Key.recoveryStartedFresh) }

    /// GZ-DATA-LOSS — a store-open failure was PRESERVED rather than wiped (not corruption). Records the
    /// coarse error TYPE only (never a message/path), so a support readout / consented upload can tell how
    /// often a migration incompatibility is being caught non-destructively.
    func recordStoreUnopenablePreserved(_ error: Error) {
        increment(Key.storeUnopenablePreserved)
        defaults.set(String(describing: type(of: error)), forKey: Key.lastFailureKind)
    }

    /// Count of store-open failures that were preserved (not wiped) so far.
    func storeUnopenablePreservedCount() -> Int { defaults.integer(forKey: Key.storeUnopenablePreserved) }

    /// Even a fresh store could not be created — the install is genuinely unusable (disk full, etc.).
    func recordRecoveryFailed(_ error: Error) {
        increment(Key.recoveryFailed)
        defaults.set(String(describing: type(of: error)), forKey: Key.lastFailureKind)
    }

    /// D-05 / E-09 — a store-open failure was attributed to the device being locked (protected data
    /// unavailable), so recovery ran on a throwaway in-memory container instead of quarantining.
    func recordProtectedDataUnavailable() { increment(Key.protectedDataUnavailable) }

    /// Count of store-open failures recorded so far (for a support readout / a consented upload).
    func storeOpenFailureCount() -> Int { defaults.integer(forKey: Key.storeOpenFailures) }

    /// Coarse type of the most recent persistence failure, if any (no message, no PII).
    func lastFailureKind() -> String? { defaults.string(forKey: Key.lastFailureKind) }

    /// Reset all persistence diagnostics counters (e.g. after a consented upload acknowledges them).
    func reset() {
        defaults.removeObject(forKey: Key.storeOpenFailures)
        defaults.removeObject(forKey: Key.rolledBackPreMigration)
        defaults.removeObject(forKey: Key.recoveryStartedFresh)
        defaults.removeObject(forKey: Key.recoveryFailed)
        defaults.removeObject(forKey: Key.storeUnopenablePreserved)
        defaults.removeObject(forKey: Key.protectedDataUnavailable)
        defaults.removeObject(forKey: Key.lastFailureKind)
    }

    private func increment(_ key: String) {
        defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
    }
}
