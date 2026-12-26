// Task 49 — user-defined merchant alias merges, persisted on-device.
//
// `MerchantNormalizer` collapses KNOWN noisy names deterministically. This store lets the USER merge
// merchants the normalizer didn't ("My Cafe" + "MY CAFE LLC" → "My Cafe"), and is consulted AFTER the
// normalizer so a user merge always wins. Mirrors `LearnedRuleStore`: an `@MainActor ObservableObject` for
// the merge UI plus `nonisolated` static helpers for the background ingestion / list-decoration paths that
// have no live instance. On-device only — nothing here ever leaves the device (offline-first, free-tier).
//
// PRIVACY POSTURE (SH-037, mirroring the DriftCapture #23 hardening). A user-authored alias merge embeds
// real merchant text and — for P2P/transfer merges — a counterparty's *person name* (both the chosen
// `canonical` and the folded source keys). That is PII of the same class DriftCapture protects. Previously
// this store JSON-encoded the merges to `UserDefaults.standard` under `ghawazi.merchantAliases`, whose plist
// is unencrypted, swept into device/iCloud backups, and readable after first unlock. SH-037 moves it to a
// **file-protected, backup-excluded** JSON file (NOT `UserDefaults`), with a protection class that still
// permits the locked-device ingestion path to write (`.completeFileProtectionUnlessOpen`, matching the
// SwiftData store and DriftCapture). A one-time migration moves any legacy plist merges into the protected
// file and PURGES the old unprotected copy, so the at-rest fix is real and not merely additive.
import Foundation
import Combine

/// One user-authored merge: a set of source (folded) merchant keys that should all display as `canonical`.
public struct MerchantAlias: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// The canonical display name the user chose for the merged group.
    public var canonical: String
    /// Folded source keys (via `MerchantNormalizer.fold`) that map to `canonical`. Folded so matching is
    /// case/diacritic/punctuation insensitive and stable across stored vs. incoming text.
    public var foldedSources: [String]
    public var createdAt: Date

    public init(id: UUID = UUID(), canonical: String, foldedSources: [String], createdAt: Date = Date()) {
        self.id = id
        self.canonical = canonical
        self.foldedSources = foldedSources
        self.createdAt = createdAt
    }
}

/// A pure resolver over a list of aliases: folds an input and returns the user's canonical name if any
/// alias claims it. Separated from the store so it is `Sendable` and unit-testable without UserDefaults.
public struct MerchantAliasResolver: Sendable {
    private let canonicalByFoldedSource: [String: String]

    public init(aliases: [MerchantAlias]) {
        var map: [String: String] = [:]
        // Later aliases override earlier ones for the same source (newest wins).
        for alias in aliases.sorted(by: { $0.createdAt < $1.createdAt }) {
            for source in alias.foldedSources where !source.isEmpty {
                map[source] = alias.canonical
            }
        }
        self.canonicalByFoldedSource = map
    }

    /// The user's canonical name for `name`, or `nil` if no merge claims it. `name` may be raw or already
    /// normalized — it's folded before lookup, so either works.
    public func canonical(for name: String) -> String? {
        let key = MerchantNormalizer.fold(name)
        guard !key.isEmpty else { return nil }
        return canonicalByFoldedSource[key]
    }
}

/// On-device store for user merchant-alias merges. Two writers, one protected file (mirrors `LearnedRuleStore`
/// API + `DriftCaptureStore` at-rest hardening).
@MainActor
public final class MerchantAliasStore: ObservableObject {

    @Published public private(set) var aliases: [MerchantAlias]

    /// Legacy `UserDefaults` injected at init. Used ONLY as the migration source / purge target now that the
    /// authoritative store is the protected file — retained so the existing `init(defaults:)` contract (and
    /// any test that injects an isolated `UserDefaults`) keeps working without a signature change (SH-037).
    private let defaults: UserDefaults
    /// Authoritative on-disk location for this store after SH-037 (file-protected, backup-excluded).
    private let fileURL: URL

    /// Legacy location (≤ pre-SH-037): an unencrypted, backed-up `UserDefaults` plist. Read once during
    /// migration, then deleted. Retained as a constant only so the migration can find + purge it, and so
    /// pre-existing references to `storageKey` keep resolving.
    nonisolated public static let storageKey = "ghawazi.merchantAliases"

    /// Preserves the existing `init(defaults:)` contract. The injected `defaults` is now the *legacy*
    /// migration source; the authoritative store is the protected file (`fileURL`, defaulting to the app
    /// container). Tests that previously injected an isolated `UserDefaults` for the legacy plist still work;
    /// a test wanting full isolation can also pass `fileURL`.
    public init(defaults: UserDefaults = .standard, fileURL: URL = MerchantAliasStore.defaultFileURL) {
        self.defaults = defaults
        self.fileURL = fileURL
        self.aliases = Self.load(fileURL: fileURL, legacyDefaults: defaults)
    }

    /// Reload from disk (after the background ingestion path recorded merges while the UI was away).
    public func reload() { aliases = Self.load(fileURL: fileURL, legacyDefaults: defaults) }

    /// Newest first, for the merge-management list.
    public var sortedAliases: [MerchantAlias] {
        aliases.sorted { $0.createdAt > $1.createdAt }
    }

    /// Folded forms of every reserved "no merchant/institution identified" label this app displays —
    /// `Institution.unknown`'s bilingual name plus the list row's bilingual "Unknown merchant" fallback
    /// — in BOTH languages regardless of the device's current locale, so a merge authored on an Arabic
    /// device still refuses the English sentinel and vice versa. "Unknown" is a first-class, reserved
    /// value (the founder's ask): merging a real merchant's spend INTO it would silently hide that spend
    /// inside the unattributed total, and merging it as a SOURCE out of a real canonical name would
    /// fabricate a fake "Unknown" merchant entry. Both are destructive and irreversible from the merge UI,
    /// so `merge` below refuses either direction outright rather than relying on callers to filter it out.
    nonisolated private static let reservedUnknownFoldedKeys: Set<String> = Set([
        Institution.unknown.localizedName(locale: Locale(identifier: "en")),
        Institution.unknown.localizedName(locale: Locale(identifier: "ar")),
        "Unknown merchant",
        "تاجر غير معروف",
    ].map(MerchantNormalizer.fold))

    /// Merge `sources` (raw or normalized display names) into `canonical`. Sources are folded before
    /// storage. A blank canonical or empty source set is ignored, and so is any attempt to merge into or
    /// out of the reserved "Unknown" sentinel (see `reservedUnknownFoldedKeys`). Replaces any existing
    /// alias whose source set overlaps, so a merchant only ever belongs to one merge.
    public func merge(sources: [String], into canonical: String) {
        let trimmed = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !Self.reservedUnknownFoldedKeys.contains(MerchantNormalizer.fold(trimmed)) else { return }
        let folded = Set(sources.map(MerchantNormalizer.fold).filter { !$0.isEmpty })
        guard !folded.isEmpty else { return }
        guard folded.isDisjoint(with: Self.reservedUnknownFoldedKeys) else { return }
        // Drop any existing alias that overlaps these sources (re-merge wins).
        aliases.removeAll { existing in !Set(existing.foldedSources).isDisjoint(with: folded) }
        aliases.append(MerchantAlias(canonical: trimmed, foldedSources: Array(folded)))
        persist()
    }

    /// Remove a merge the user no longer wants.
    public func remove(_ alias: MerchantAlias) {
        aliases.removeAll { $0.id == alias.id }
        persist()
    }

    /// Wipe all merges (privacy dashboard). Clears the protected file in place.
    public func clear() {
        aliases.removeAll()
        persist()
    }

    /// A resolver snapshot for the current aliases.
    public func resolver() -> MerchantAliasResolver { MerchantAliasResolver(aliases: aliases) }

    private func persist() { Self.save(aliases, fileURL: fileURL) }

    // MARK: - Storage location (file-protected, backup-excluded — SH-037)

    /// `…/Application Support/Ghawazi/merchant-aliases.json` in the app container. Application Support is the
    /// right home for app-managed, user-invisible data (and is excluded from backup below). Mirrors
    /// `DriftCaptureStore.defaultFileURL`.
    nonisolated public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("merchant-aliases.json")
    }

    // MARK: - Nonisolated helpers (background ingestion + load)

    /// Load the protected store, migrating any legacy plist first. Kept signature-compatible with the
    /// pre-SH-037 `load(defaults:)` so existing callers don't break; the `defaults` argument is now the
    /// legacy migration source. Prefer `load(fileURL:legacyDefaults:)` for explicit file isolation.
    nonisolated public static func load(defaults: UserDefaults = .standard) -> [MerchantAlias] {
        load(fileURL: defaultFileURL, legacyDefaults: defaults)
    }

    /// File-backed load with explicit legacy-migration source. Migrates+purges any legacy plist, then decodes
    /// the protected file.
    nonisolated public static func load(
        fileURL: URL,
        legacyDefaults: UserDefaults = .standard
    ) -> [MerchantAlias] {
        migrateLegacyIfNeeded(fileURL: fileURL, defaults: legacyDefaults)
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([MerchantAlias].self, from: data) else { return [] }
        return decoded
    }

    /// Legacy persistence shim. SH-037 routes writes to the protected file instead of `UserDefaults`, so this
    /// now writes to the default protected file. Kept (signature-compatible) only so any pre-existing caller
    /// of `persist(_:to:)` keeps compiling; the `defaults` argument is ignored for storage. New code should
    /// call `save(_:fileURL:)`.
    nonisolated public static func persist(_ aliases: [MerchantAlias], to defaults: UserDefaults = .standard) {
        save(aliases, fileURL: defaultFileURL)
    }

    /// Write the protected store: create the directory, write atomically with a protection class that still
    /// permits the locked-device ingestion path to write (`.completeFileProtectionUnlessOpen`, matching the
    /// SwiftData store + DriftCapture), and exclude the file from iCloud/iTunes backup (SH-037).
    nonisolated public static func save(_ aliases: [MerchantAlias], fileURL: URL = defaultFileURL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(aliases) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// One-time move of any legacy `UserDefaults` merges into the protected file, then PURGE the unprotected,
    /// backed-up plist copy (SH-037) so the at-rest fix is real and not merely additive. Mirrors
    /// `DriftCaptureStore.migrateLegacyIfNeeded`.
    nonisolated public static func migrateLegacyIfNeeded(fileURL: URL = defaultFileURL, defaults: UserDefaults = .standard) {
        guard let legacyData = defaults.data(forKey: storageKey) else { return }
        // Only seed the protected file if it doesn't already hold merges (don't clobber newer data).
        if (try? Data(contentsOf: fileURL)) == nil,
           let legacy = try? JSONDecoder().decode([MerchantAlias].self, from: legacyData) {
            save(legacy, fileURL: fileURL)
        }
        defaults.removeObject(forKey: storageKey)
    }

    /// Best-effort exclusion of the store file from device/iCloud backups.
    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Load a resolver without a live instance — for the background ingestion path that applies user merges
    /// to a freshly parsed merchant before persisting the transaction. Migrates the legacy plist on first
    /// call like the other loaders.
    nonisolated public static func loadResolver(defaults: UserDefaults = .standard) -> MerchantAliasResolver {
        MerchantAliasResolver(aliases: load(fileURL: defaultFileURL, legacyDefaults: defaults))
    }
}
