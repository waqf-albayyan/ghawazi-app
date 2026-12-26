// On-device persistence for the self-feeding learning loop: learned merchant→category rules + tallies.
import Foundation
import Combine

/// Persists the `RuleLearner` **on device only** so the self-feeding learning loop survives relaunches
/// (v0.13.6). An `@MainActor ObservableObject` for the UI (advanced-mode rule management, manual-entry
/// category prediction) plus `nonisolated` static helpers for the background ingestion path and the
/// transaction-edit save path, both of which have no live instance. Nothing here ever leaves the device —
/// learned rules are deterministic, free-tier, and offline.
///
/// Two writers, one backing store:
///   • the UI store instance (this class) — used where a `@StateObject` is natural;
///   • `LearnedRuleStore.record(...)` (static) — used from `TransactionDetailView.save()` and anywhere
///     a correction is observed without plumbing an instance through.
/// Both back the same store, so a correction recorded by either is read by `loadLearner()` on the next
/// ingest.
///
/// PRIVACY POSTURE (security-hardening-2026-06-22 SH-036). Learned rules are keyed on real merchant
/// strings — including P2P counterparty names — so the persisted blob is a behavioral profile, the same
/// sensitivity class as a DriftCapture body. It must therefore live in the **file-protected,
/// backup-excluded** store, NOT in `UserDefaults.standard` (whose plist is unencrypted, swept into
/// device/iCloud backups, and readable after first unlock).
///
/// Storage routing (additive, signature-preserving):
///   • the PRODUCTION path (`defaults === .standard`) reads/writes a file-protected, backup-excluded JSON
///     file in Application Support — mirroring `DriftCaptureStore`. A one-time migration moves any legacy
///     `.standard` plist blob into the protected file and PURGES the old unprotected copy, so the at-rest
///     fix is real and not merely additive.
///   • an INJECTED `defaults` (tests pass a fresh suite) keeps the original plist round-trip unchanged, so
///     the existing suite continues to exercise persistence against the store it hands in.
/// The `seededKey` idempotency flag is a non-sensitive boolean and stays on `defaults` either way.
@MainActor
final class LearnedRuleStore: ObservableObject {

    @Published private(set) var learner: RuleLearner

    private let defaults: UserDefaults
    /// Legacy location (≤ the SH-036 hardening): the unencrypted, backed-up `UserDefaults.standard` plist
    /// blob. Read once during migration, then deleted. Retained as a constant only so the migration can
    /// find + purge it; injected-`defaults` callers still use it as their live key.
    nonisolated static let storageKey = "ghawazi.learnedRules"
    /// Set once the cold-start seed has been applied, so seeding is idempotent and never re-adds a
    /// mapping the user has since deleted.
    nonisolated static let seededKey = "ghawazi.learnedRules.seeded"

    /// ING-28 — serializes every load-modify-save against the backing store so the two documented
    /// writers (the main-actor instance and the background static `record`/`seedIfNeeded`) can't
    /// interleave a load→modify→persist and clobber each other's just-written tally or rule. Every disk
    /// read and write funnels through this one serial queue; higher-level mutations run their whole
    /// read-modify-write inside a single `sync` block so the sequence is atomic, not just each write.
    nonisolated private static let storeQueue = DispatchQueue(label: "net.ghawazi.learnedRuleStore")

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.learner = Self.loadLearner(defaults: defaults)
    }

    /// A failed refresh must not publish an empty learner over a previously valid one.
    @discardableResult
    func reload() -> Bool {
        guard let current = Self.read(defaults) else { return false }
        learner = current
        return true
    }

    var rules: [Rule] { learner.rules }

    @discardableResult
    func recordCorrection(merchant: String, categoryId: UUID, at date: Date = Date()) -> Rule? {
        guard let saved = Self.mutate(defaults: defaults, { learner in
            learner.recordCorrection(merchant: merchant, categoryId: categoryId, at: date)
        }) else { return nil }
        learner = saved.learner
        return saved.result
    }

    func category(forMerchant merchant: String) -> UUID? {
        learner.category(forMerchant: merchant)
    }

    func forget(_ rule: Rule) {
        if let saved = Self.mutate(defaults: defaults, { $0.forget(ruleId: rule.id) }) {
            learner = saved.learner
        }
    }

    @discardableResult
    func clearAll() -> Bool {
        guard let saved = Self.mutate(defaults: defaults, { $0 = RuleLearner() }) else { return false }
        learner = saved.learner
        return true
    }

    // MARK: - Serialized read, edit and verified write

    nonisolated private static func read(_ defaults: UserDefaults) -> RuleLearner? {
        storeQueue.sync {
            do { return try loadLocked(defaults).learner }
            catch {
                DefaultsJSON.report(error, key: storageKey)
                return nil
            }
        }
    }

    nonisolated static func loadLearner(defaults: UserDefaults = .standard) -> RuleLearner {
        read(defaults) ?? RuleLearner()
    }

    nonisolated private static func mutate<T>(
        defaults: UserDefaults, _ body: (inout RuleLearner) -> T
    ) -> (learner: RuleLearner, result: T)? {
        storeQueue.sync {
            do { return try mutateLocked(defaults: defaults, body) }
            catch {
                DefaultsJSON.report(error, key: storageKey)
                return nil
            }
        }
    }

    nonisolated private static func mutateLocked<T>(
        defaults: UserDefaults, _ body: (inout RuleLearner) -> T
    ) throws -> (learner: RuleLearner, result: T) {
        var snapshot = try loadLocked(defaults)
        let result = body(&snapshot.learner)
        let bytes = try JSONEncoder().encode(snapshot.learner)
        _ = try decodeLearner(bytes)
        if defaults === UserDefaults.standard {
            try saveToFile(bytes, replacing: snapshot.bytes, fileURL: protectedFileURL())
        } else {
            try DefaultsJSON.write(bytes, replacing: snapshot.bytes, forKey: storageKey, in: defaults)
        }
        return (snapshot.learner, result)
    }

    @discardableResult
    nonisolated static func persist(_ learner: RuleLearner, to defaults: UserDefaults = .standard) -> Bool {
        mutate(defaults: defaults, { $0 = learner }) != nil
    }

    @discardableResult
    nonisolated static func record(merchant: String, categoryId: UUID, defaults: UserDefaults = .standard,
                                   at date: Date = Date()) -> Rule? {
        mutate(defaults: defaults) {
            $0.recordCorrection(merchant: merchant, categoryId: categoryId, at: date)
        }?.result
    }

    /// Consent withdrawal intentionally erases even unreadable bytes. Attempt every location,
    /// including the old plist, even if removing the file fails.
    nonisolated static func purgeAll(defaults: UserDefaults = .standard) {
        storeQueue.sync {
            if defaults === UserDefaults.standard {
                do {
                    try FileManager.default.removeItem(at: protectedFileURL())
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Already absent.
                } catch {
                    DefaultsJSON.report(DefaultsJSON.Failure.writeDenied, key: storageKey)
                }
            }
            for key in [storageKey, seededKey] {
                defaults.removeObject(forKey: key)
                if defaults.object(forKey: key) != nil {
                    DefaultsJSON.report(DefaultsJSON.Failure.writeDenied, key: key)
                }
            }
        }
    }

    /// RuleLearner encodes a dictionary as an unordered row array. Check the wire rows
    /// before folding them, so reordering is harmless but collisions or extra fields fail.
    private struct Wire: Codable {
        struct Tally: Codable {
            let merchantKey: String
            let categoryId: UUID
            let count: Int
        }
        let threshold: Int?
        let rules: [Rule]?
        let tallies: [Tally]?
    }

    nonisolated private static func decodeLearner(_ bytes: Data) throws -> RuleLearner {
        let wire = try DefaultsJSON.decodeChecked(Wire.self, from: bytes)
        let threshold = wire.threshold ?? 2
        guard threshold > 0, wire.rules != nil || wire.tallies != nil || wire.threshold != nil else {
            throw DefaultsJSON.Failure.damaged
        }
        try DefaultsJSON.unique(wire.rules ?? [])
        var seen: [String: Set<UUID>] = [:]
        for tally in wire.tallies ?? [] {
            guard (1..<threshold).contains(tally.count),
                  seen[tally.merchantKey, default: []].insert(tally.categoryId).inserted else {
                throw DefaultsJSON.Failure.damaged
            }
        }
        return try JSONDecoder().decode(RuleLearner.self, from: bytes)
    }

    nonisolated private static func loadLocked(_ defaults: UserDefaults) throws -> (learner: RuleLearner, bytes: Data?) {
        let bytes: Data?
        if defaults === UserDefaults.standard {
            let url = try protectedFileURL()
            try migrateLegacyIfNeeded(defaults: defaults, fileURL: url)
            bytes = try readFile(url)
        } else {
            bytes = try preferencesBytes(defaults)
        }
        guard let bytes else { return (RuleLearner(), nil) }
        return (try decodeLearner(bytes), bytes)
    }

    nonisolated private static func preferencesBytes(_ defaults: UserDefaults) throws -> Data? {
        guard let stored = defaults.object(forKey: storageKey) else { return nil }
        guard let bytes = stored as? Data else { throw DefaultsJSON.Failure.incompatible }
        return bytes
    }

    // MARK: - Protected, backup-excluded production storage

    nonisolated private static func protectedFileURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("learned-rules.json")
    }

    nonisolated private static func readFile(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    nonisolated private static func verify(_ bytes: Data, at url: URL) throws {
        guard try Data(contentsOf: url) == bytes,
              try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw DefaultsJSON.Failure.writeDenied
        }
    }

    nonisolated private static func saveToFile(_ data: Data, replacing prior: Data?, fileURL: URL) throws {
        let fm = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // Stage outside Application Support so a crash cannot strand an unmanaged
        // merchant-history file there. This directory is on the destination volume.
        let temporary = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                   appropriateFor: fileURL, create: true)
        defer { try? fm.removeItem(at: temporary) }
        var staged = temporary.appendingPathComponent(fileURL.lastPathComponent)
        do {
            try data.write(to: staged, options: [.atomic, .completeFileProtectionUnlessOpen])
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try staged.setResourceValues(flags)
            try verify(data, at: staged)
            guard try readFile(fileURL) == prior else { throw DefaultsJSON.Failure.stale }
            if prior == nil {
                try fm.moveItem(at: staged, to: fileURL)
            } else {
                _ = try fm.replaceItemAt(fileURL, withItemAt: staged, options: .usingNewMetadataOnly)
            }
            try verify(data, at: fileURL)
        } catch let failure as DefaultsJSON.Failure {
            throw failure
        } catch {
            throw DefaultsJSON.Failure.writeDenied
        }
    }

    /// A retry can find the protected copy already installed. Only retire an identical
    /// source after verifying the protected destination. Never guess between two histories.
    nonisolated static func migrateLegacyIfNeeded(defaults: UserDefaults, fileURL: URL) throws {
        guard let legacy = try preferencesBytes(defaults) else { return }
        _ = try decodeLearner(legacy)
        if let current = try readFile(fileURL) {
            guard current == legacy else { throw DefaultsJSON.Failure.stale }
        } else {
            try saveToFile(legacy, replacing: nil, fileURL: fileURL)
        }
        try verify(legacy, at: fileURL)
        try DefaultsJSON.write(nil, replacing: legacy, forKey: storageKey, in: defaults)
    }

    nonisolated static func seedIfNeeded(categories: [Category], defaults: UserDefaults = .standard) {
        storeQueue.sync {
            guard !defaults.bool(forKey: seededKey) else { return }
            do {
                _ = try mutateLocked(defaults: defaults) { learner in
                    for rule in MerchantCategorySeed.rules(categories: categories) {
                        learner.insertLearnedRule(rule)
                    }
                }
                defaults.set(true, forKey: seededKey)
                if !defaults.bool(forKey: seededKey) {
                    DefaultsJSON.report(DefaultsJSON.Failure.writeDenied, key: seededKey)
                }
            } catch {
                DefaultsJSON.report(error, key: storageKey)
            }
        }
    }
}
