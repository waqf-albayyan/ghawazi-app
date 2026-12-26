// On-device dedup/LRU cache for cloud AI extraction results (AI-3): repeated identical extraction
// requests (re-parsing the same forwarded bank message) are served from here instead of re-hitting the
// network, while any miss still falls straight through to a live call — the deterministic/offline-first
// contract is unchanged either way.
//
// PRIVACY POSTURE — mirrors `DriftCaptureStore` / `MerchantAliasStore`'s at-rest hardening, because a
// cache entry holds the same class of data those stores protect (an AI reading derived from a raw bank
// message): a FILE-PROTECTED, backup-excluded JSON file OUTSIDE the `UserDefaults` domain (never
// `UserDefaults`, whose plist is unencrypted and swept into device/iCloud backups), written with
// `.completeFileProtectionUnlessOpen` (matching the SwiftData store, DriftCapture, and MerchantAlias) so
// the locked-device background ingestion path (`ForwardMessageIntent`) can still read/write it.
//
// RIGHT-TO-ERASURE WIRING (AI-3, treated as first-class, not optional):
//   • `AIResultCache.purgeAll()` — called from `LocalDataWiper.wipeAll()` (AccountDeletionService.swift),
//     alongside `DriftCaptureStore.purgeAll()`, since this file sits outside the UserDefaults domain that
//     wipe already clears.
//   • Also called from `AppEnvironment.deleteAccount()` alongside `egressLedger.clear()`, so erasure is
//     explicit at that call site too, not solely delegated to the wiper.
//   • Also called from the "Keep unreadable bank messages" toggle handler (`SettingsHubView`) alongside
//     `DriftCaptureStore.purgeAll()` — turning that OFF may retroactively purge raw messages this cache
//     holds extractions derived from.
//   • `evictKey(_:)` lets `RawMessageView.deleteRaw()` drop just the one deleted message's entry.
import Foundation
import CryptoKit

/// One cached outcome of a cloud AI extraction request: either a recovered transaction, or the server's
/// own confirmation that the message carries no transaction (OTP/promo/balance alert). Both are safe to
/// reuse without a network round-trip. A network/consent/decode FAILURE is never cached — only
/// `CloudAIClient.extractTransaction` decides what to store, and it never stores on a failed call — so a
/// transient offline blip can't be permanently mistaken for "no transaction".
public enum AIResultCacheOutcome: Codable, Equatable, Sendable {
    case extraction(AIExtraction)
    case noTransaction
}

/// One row in the cache file. `lastAccessedAt` (not just insertion order) drives eviction, so a
/// frequently re-served entry survives longer than a stale one-off — true LRU.
private struct AIResultCacheEntry: Codable {
    let key: String
    let outcome: AIResultCacheOutcome
    var lastAccessedAt: Date
}

/// File-backed LRU/dedup cache for cloud AI extraction results.
public final class AIResultCache: @unchecked Sendable {

    /// Keep at most this many most-recently-used entries (bounded storage; a busy forwarding/ingestion
    /// run shouldn't grow the file without limit). Mirrors `DriftCaptureStore.maxCount`'s shape.
    public static let maxEntries = 200

    private let fileURL: URL

    public init(fileURL: URL = AIResultCache.defaultFileURL) {
        self.fileURL = fileURL
    }

    /// Stable dedup key for one extraction request: a SHA-256 hash of exactly the SANITIZED/truncated raw
    /// message text that would be (or was) sent to the server (SEC-127/SEC-129 —
    /// `CloudAIClient.sanitizeRawForEgress`). Hashing keeps the on-disk key itself non-reversible at a
    /// glance (matching the salted-bucket posture elsewhere, e.g. SEC-164), and a caller that only holds
    /// the ORIGINAL raw text (`RawMessageView`) can still reproduce the same key by sanitizing it the
    /// same way before hashing.
    public static func key(sanitizedRawMessage: String) -> String {
        let digest = SHA256.hash(data: Data(sanitizedRawMessage.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// A cached outcome for `key`, or `nil` on a miss. Touches (and persists) `lastAccessedAt` so recency
    /// ordering — true LRU, not just insertion order — survives a relaunch.
    public func lookup(_ key: String) -> AIResultCacheOutcome? {
        var all = Self.load(fileURL: fileURL)
        guard let index = all.firstIndex(where: { $0.key == key }) else { return nil }
        all[index].lastAccessedAt = Date()
        Self.save(all, fileURL: fileURL)
        return all[index].outcome
    }

    /// Store (or refresh) the outcome for `key`, evicting the least-recently-used entries beyond
    /// `maxEntries`.
    public func store(_ key: String, outcome: AIResultCacheOutcome, now: Date = Date()) {
        var all = Self.load(fileURL: fileURL)
        all.removeAll { $0.key == key }
        all.append(AIResultCacheEntry(key: key, outcome: outcome, lastAccessedAt: now))
        if all.count > Self.maxEntries {
            all.sort { $0.lastAccessedAt < $1.lastAccessedAt }
            all.removeFirst(all.count - Self.maxEntries)
        }
        Self.save(all, fileURL: fileURL)
    }

    /// Evict exactly one entry (`RawMessageView.deleteRaw()`: erasing one raw message must drop any
    /// extraction cached from it, not the whole cache).
    public func evictKey(_ key: String) {
        Self.evictKey(key, fileURL: fileURL)
    }

    /// Wipe this instance's cache file (account deletion via an already-injected instance).
    public func clear() {
        Self.purgeAll(fileURL: fileURL)
    }

    // MARK: - Storage location (file-protected, backup-excluded)

    /// `…/Application Support/Ghawazi/ai-result-cache.json` in the app container. Mirrors
    /// `DriftCaptureStore.defaultFileURL` / `MerchantAliasStore.defaultFileURL`.
    nonisolated public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("ai-result-cache.json")
    }

    // MARK: - Instance-free helpers (LocalDataWiper, the retention-toggle handler, RawMessageView)

    /// Evict exactly one entry without a live instance.
    nonisolated public static func evictKey(_ key: String, fileURL: URL = AIResultCache.defaultFileURL) {
        var all = load(fileURL: fileURL)
        let before = all.count
        all.removeAll { $0.key == key }
        guard all.count != before else { return }
        save(all, fileURL: fileURL)
    }

    /// Wipe the entire cache without a live instance (right-to-erasure / consent withdrawal). Idempotent —
    /// a missing file is a no-op success.
    nonisolated public static func purgeAll(fileURL: URL = AIResultCache.defaultFileURL) {
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Persistence

    nonisolated private static func load(fileURL: URL) -> [AIResultCacheEntry] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([AIResultCacheEntry].self, from: data) else { return [] }
        return decoded
    }

    /// Write the protected store: create the directory, write atomically with a protection class that
    /// still permits the locked-device ingestion path to write (`.completeFileProtectionUnlessOpen`,
    /// matching the SwiftData store, DriftCapture, and MerchantAlias), and exclude the file from
    /// iCloud/iTunes backup.
    nonisolated private static func save(_ entries: [AIResultCacheEntry], fileURL: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// Best-effort exclusion of the store file from device/iCloud backups.
    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
