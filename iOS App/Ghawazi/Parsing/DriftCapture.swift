// Captures a KNOWN bank's unreadable messages (format drift) so the user can teach a template to self-heal.
import Foundation
import Combine
import CryptoKit
import Security

/// One captured message that a *known* bank sent but the parser couldn't read — i.e. format drift, not a
/// non-bank message (v0.13.7). Stored locally so the user (or AI) can turn it into a `CustomTemplate` in
/// the test-drive, which then parses that format on its own next time — the loop "heals" the drift.
public struct DriftMessage: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var rawMessage: String
    public var senderId: String?
    public var bankId: String?
    public var capturedAt: Date

    public init(id: UUID = UUID(), rawMessage: String, senderId: String? = nil,
                bankId: String? = nil, capturedAt: Date = Date()) {
        self.id = id
        self.rawMessage = rawMessage
        self.senderId = senderId
        self.bankId = bankId
        self.capturedAt = capturedAt
    }

    /// "Bank Muscat" / the sender / "Unknown bank" — a readable label for the fix-it list.
    public var displayName: String {
        if let bankId { return bankId.split(separator: "-").map { $0.capitalized }.joined(separator: " ") }
        return senderId ?? "Unknown bank"
    }

    /// SEC-164: the salted, one-way bucket for this capture's sender — the *sanctioned* key for any
    /// diagnostics/grouping that aggregates drift by sender. Diagnostics code must read this, never the
    /// raw `senderId`, so no raw sender is ever placed on a diagnostics/telemetry path. Derived on demand
    /// (not persisted, not encoded); same normalized sender ⇒ same key on this install; `nil` for no
    /// sender. The genuine `senderId` above is retained ONLY for the local teach prefill
    /// (`ParseTestDriveView.loadDrift`) under the same consent/TTL/file-protection posture as `rawMessage`;
    /// it is never uploaded and never used as a diagnostics key.
    public var senderBucket: String? { DriftSenderBucket.bucket(for: senderId) }
}

/// On-device store for captured drift messages. Mirrors `CustomTemplateStore`: an `@MainActor`
/// `ObservableObject` for the fix-it UI plus a `nonisolated` recorder for the background ingestion path
/// (which has no live instance). Local only — nothing leaves the device.
///
/// PRIVACY POSTURE (security-audit-2026-06-21 §E). A drift capture is the *full raw bank message* — the
/// most sensitive payload the app holds — kept verbatim because teaching a template needs the real
/// (drifted) format, so redaction isn't an option here. To keep that retention honest:
///   • #23 at-rest: stored in a **file-protected, backup-excluded** JSON file (NOT `UserDefaults`, whose
///     plist is unencrypted and swept into device/iCloud backups). Protection class matches the SwiftData
///     store (`.completeUnlessOpen`) so the locked-device `ForwardMessageIntent` intake path can still
///     append. A one-time migration moves any legacy plist captures into the protected file and PURGES
///     the old unprotected copy.
///   • #24 consent: `record(...)` is a **no-op when the user has turned off raw-message retention** via
///     the dedicated Settings ▸ Privacy toggle (`retainRawMessagesKey`, default ON to match the app's
///     standing on-device raw-retention posture). It previously fired unconditionally even for users who
///     declined data collection; now retention is an explicit, documented user control. Injectable for tests.
///   • #26 retention: bounded by a **90-day TTL** (mirroring the `raw_messages` server window) in addition
///     to the item cap, applied on every read and write; `clear()` wipes it for the privacy dashboard.
///   • SEC-164 senderId: the captured `senderId` is retained verbatim ONLY to prefill the local teach flow
///     (`ParseTestDriveView.loadDrift`), under the exact same consent/TTL/file-protection posture as the
///     raw body — never uploaded. Any diagnostics/grouping that aggregates drift *by sender* must read the
///     salted one-way `DriftMessage.senderBucket`, NOT the raw `senderId`, so the raw sender never reaches a
///     diagnostics/telemetry path. The only telemetry that touches a sender (`UnknownSenderTelemetry`)
///     already stores a salted bucket + counts, never the sender text.
@MainActor
public final class DriftCaptureStore: ObservableObject {

    @Published public private(set) var messages: [DriftMessage]

    private let fileURL: URL
    /// Legacy location (≤ v0.13.x): an unencrypted, backed-up `UserDefaults` plist. Read once during
    /// migration, then deleted. Retained as a constant only so the migration can find + purge it.
    nonisolated static let legacyStorageKey = "ghawazi.driftCaptures"
    /// Keep the most recent N; older drift is less useful and a runaway capture shouldn't bloat storage.
    static let maxCount = 50
    /// #26: time-based retention mirroring the server `raw_messages` 90-day bound. A capture older than
    /// this is dropped on the next read/write even if it's within the item cap.
    nonisolated static let retention: TimeInterval = 90 * 24 * 60 * 60

    public init(fileURL: URL = DriftCaptureStore.defaultFileURL) {
        self.fileURL = fileURL
        self.messages = Self.load(fileURL: fileURL)
    }

    /// Reload from disk (after the background path records new captures while the UI was away).
    public func reload() { messages = Self.load(fileURL: fileURL) }

    public func remove(_ message: DriftMessage) {
        messages.removeAll { $0.id == message.id }
        persist()
    }

    public func clear() {
        messages.removeAll()
        persist()
    }

    /// SH-042 — retroactive consent-withdrawal purge. Turning OFF "Keep unreadable bank messages"
    /// must not merely stop *future* captures (that's the `record(...)` no-op); it must drop the
    /// already-retained corpus AND its behavioral derivatives so consent-off means data-gone. Clears
    /// in-memory state, wipes the on-disk drift file, and delegates to the static instance-free purge
    /// so background/no-live-instance callers (the Settings toggle handler) get the same effect.
    public func purgeAll(defaults: UserDefaults = .standard) {
        messages.removeAll()
        Self.purgeAll(fileURL: fileURL, defaults: defaults)
    }

    private func persist() { Self.save(messages, fileURL: fileURL) }

    // MARK: - Storage location (file-protected, backup-excluded)

    /// `…/Application Support/Ghawazi/drift-captures.json` in the app container. Application Support is
    /// the right home for app-managed, user-invisible data (and is excluded from backup below).
    nonisolated public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("drift-captures.json")
    }

    // MARK: - Consent (#24)

    /// UserDefaults key for the dedicated "keep raw messages on this device" control (Settings ▸ Privacy).
    /// Absent ⇒ ON, matching the app's existing on-device raw-retention default; the user can opt out.
    nonisolated public static let retainRawMessagesKey = "ghawazi.privacy.retainRawMessages"

    /// True when the user permits keeping raw bank-message text on the device. Backed by a dedicated
    /// opt-OUT toggle (default ON, consistent with the app's standing raw-retention posture) rather than
    /// the telemetry opt-in, so self-healing drift capture works without forcing diagnostics on. Injectable
    /// `defaults` keeps it testable.
    nonisolated public static func isConsented(defaults: UserDefaults = .standard) -> Bool {
        // Absent ⇒ retained (true); once the user sets the toggle, honor their explicit choice.
        defaults.object(forKey: retainRawMessagesKey) == nil ? true : defaults.bool(forKey: retainRawMessagesKey)
    }

    // MARK: - Retention (#26)

    /// Drop captures older than the TTL, then cap to the most recent `maxCount`. Input is assumed
    /// newest-first; output preserves that order.
    nonisolated static func prune(_ messages: [DriftMessage], now: Date = Date()) -> [DriftMessage] {
        let cutoff = now.addingTimeInterval(-retention)
        return Array(messages.filter { $0.capturedAt >= cutoff }.prefix(maxCount))
    }

    // MARK: - Nonisolated (background ingestion + load)

    /// Load the protected store (migrating any legacy plist first) and apply the TTL/cap on read so an
    /// expired capture is never surfaced even before the next write physically removes it.
    nonisolated public static func load(
        fileURL: URL = defaultFileURL,
        legacyDefaults: UserDefaults = .standard
    ) -> [DriftMessage] {
        migrateLegacyIfNeeded(fileURL: fileURL, defaults: legacyDefaults)
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([DriftMessage].self, from: data) else { return [] }
        return prune(decoded)
    }

    /// Write the protected store: create the directory, write atomically with a protection class that
    /// still permits the locked-device intake path to write (`.completeFileProtectionUnlessOpen`, matching
    /// the SwiftData store), and exclude the file from iCloud/iTunes backup (#23).
    nonisolated static func save(_ messages: [DriftMessage], fileURL: URL = defaultFileURL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(messages) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// One-time move of any legacy `UserDefaults` captures into the protected file, then PURGE the
    /// unprotected, backed-up plist copy (#23) so the at-rest fix is real and not merely additive.
    nonisolated static func migrateLegacyIfNeeded(fileURL: URL, defaults: UserDefaults) {
        guard let legacyData = defaults.data(forKey: legacyStorageKey) else { return }
        // Only seed the protected file if it doesn't already hold captures (don't clobber newer data).
        if (try? Data(contentsOf: fileURL)) == nil,
           let legacy = try? JSONDecoder().decode([DriftMessage].self, from: legacyData) {
            save(prune(legacy), fileURL: fileURL)
        }
        defaults.removeObject(forKey: legacyStorageKey)
    }

    /// Best-effort exclusion of the store file from device/iCloud backups.
    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Record a drifted message (newest first, deduped by text, TTL-bounded, capped). Called from the
    /// background `ForwardMessageIntent` when a KNOWN bank's message couldn't be parsed.
    ///
    /// #24: a NO-OP when the user has turned raw-message retention OFF (`consented` defaults to the
    /// dedicated `retainRawMessagesKey` toggle, default ON) — an opted-out user never has a raw bank
    /// message retained. Thread-safe (atomic file replace); `consented`/`fileURL` are injectable for tests.
    nonisolated public static func record(
        rawMessage: String,
        senderId: String?,
        bankId: String?,
        at date: Date = Date(),
        consented: Bool? = nil,
        fileURL: URL = defaultFileURL,
        defaults: UserDefaults = .standard
    ) {
        // #23: always purge/migrate the legacy unprotected plist copy, even when this capture is
        // consent-gated out below — otherwise a non-consenting upgrader's old captures would linger.
        migrateLegacyIfNeeded(fileURL: fileURL, defaults: defaults)
        guard consented ?? isConsented(defaults: defaults) else { return }   // #24
        // SEC-215: strip high-risk secret tokens (full PAN, CVV/CVC, OTP) BEFORE the raw message is
        // stored or later shown/taught-from. These are never parse targets, so redaction is loss-free.
        let redacted = SensitiveTokenRedactor.redact(rawMessage)
        let trimmed = redacted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var messages = load(fileURL: fileURL, legacyDefaults: defaults)
        guard !messages.contains(where: { $0.rawMessage == trimmed }) else { return }   // dedupe by text
        messages.insert(DriftMessage(rawMessage: trimmed, senderId: senderId, bankId: bankId, capturedAt: date), at: 0)
        save(prune(messages, now: date), fileURL: fileURL)   // #26: TTL + cap on write
    }

    // MARK: - Consent withdrawal (SH-042)

    /// Static, instance-free retroactive purge invoked when the user flips "Keep unreadable bank
    /// messages" OFF (Settings ▸ Privacy `retainRawMessagesKey`). Consent withdrawal should clear the
    /// retained raw-message corpus AND the merchant/sender derivatives those messages produced — a
    /// no-op-going-forward `record` alone would leave the historical body + every learned rule, alias,
    /// and account mapping in place, which is not honest consent integrity.
    ///
    /// This wipes, best-effort and idempotently:
    ///   • the file-protected drift store (+ any legacy plist blob, so a later migration can't undo it);
    ///   • `LearnedRuleStore` (merchant→category corrections) via its instance-free `purgeAll`;
    ///   • `MerchantAliasStore` merges (file + legacy plist);
    ///   • `FileProtectedAccountMappingStore` account/sender mappings (file + legacy plist).
    ///
    /// Live `@MainActor` stores observed by the UI won't see their in-memory arrays cleared by this
    /// static path, so the Settings handler that owns those instances should also call their instance
    /// `clear()`/`purge()`/`purgeAll()` (reported as a cross-file need). The on-disk truth is wiped here
    /// regardless, so a relaunch comes up empty even if an instance method is missed.
    nonisolated public static func purgeAll(fileURL: URL = defaultFileURL, defaults: UserDefaults = .standard) {
        let fm = FileManager.default

        // 1. Drift corpus — the raw bodies themselves.
        try? fm.removeItem(at: fileURL)
        defaults.removeObject(forKey: legacyStorageKey)

        // 2. Learned merchant→category rules (instance-free purge already exists).
        LearnedRuleStore.purgeAll(defaults: defaults)

        // 3. Merchant aliases / merges (no static purge on that store; wipe its protected file + legacy plist).
        try? fm.removeItem(at: MerchantAliasStore.defaultFileURL)
        defaults.removeObject(forKey: MerchantAliasStore.storageKey)

        // 4. Account / sender mappings (file-protected store + legacy plist table).
        try? fm.removeItem(at: FileProtectedAccountMappingStore.defaultFileURL)
        defaults.removeObject(forKey: UserDefaultsAccountMappingStore.defaultStorageKey)
    }
}

// MARK: - Salted sender bucketing (SEC-164)

/// Turns a drift capture's sender into a **salted, one-way** bucket key so diagnostics/grouping can
/// aggregate drift *by sender* without ever handling — or retaining — the raw sender on that path.
///
/// Mirrors `UnknownSenderTelemetry`'s audited posture (SEC-146/SEC-260): a per-install 256-bit CSPRNG
/// salt kept in the data-protection Keychain (device-local, backup-excluded, readable after first
/// unlock so the background intake path can bucket), then a truncated SHA-256 of `salt ‖ normalized
/// sender`. The map cannot reconstruct the sender and can't be correlated across installs. A distinct
/// Keychain account keeps this domain independent of the unknown-sender tally.
enum DriftSenderBucket {

    private static let saltService = "net.albayyan.ghawazi.telemetry"
    private static let saltAccount = "driftSenderSalt"

    /// Stable per-sender bucket: same normalized sender ⇒ same key on this install; `nil` for no sender.
    static func bucket(for senderId: String?) -> String? {
        let key = senderId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !key.isEmpty else { return nil }
        let digest = SHA256.hash(data: persistedSalt() + Data(key.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Process-stable ephemeral fallback salt (generated once per launch, never persisted). Used only when
    /// the Keychain is unavailable (e.g. locked before first unlock) so same-sender buckets still coalesce
    /// within a session instead of each call minting a fresh salt. Still non-reversible, never written.
    private static let ephemeralSalt: Data = randomSalt()

    private static func persistedSalt() -> Data {
        if let existing = loadSaltFromKeychain() { return existing }
        let fresh = randomSalt()
        if storeSaltInKeychain(fresh) { return fresh }
        return loadSaltFromKeychain() ?? ephemeralSalt
    }

    /// 32 bytes from the system CSPRNG; falls back to `SystemRandomNumberGenerator` (also a CSPRNG) only
    /// if `SecRandomCopyBytes` reports failure, so the salt is never predictable.
    private static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return Data(bytes)
        }
        var rng = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    private static var saltBaseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: saltService,
            kSecAttrAccount as String: saltAccount,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false
        ]
    }

    private static func loadSaltFromKeychain() -> Data? {
        var query = saltBaseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, !data.isEmpty else { return nil }
        return data
    }

    /// Persist the salt device-locally, backup-excluded, readable after first unlock (the background
    /// intake path). Returns whether it is now stored.
    @discardableResult
    private static func storeSaltInKeychain(_ salt: Data) -> Bool {
        var addQuery = saltBaseQuery
        addQuery[kSecValueData as String] = salt
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess || status == errSecDuplicateItem
    }
}
