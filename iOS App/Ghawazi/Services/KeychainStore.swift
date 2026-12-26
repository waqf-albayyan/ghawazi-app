// SEC-052/SEC-058: one audited wrapper over the Keychain generic-password API, with a testable
// schema "generation" marker stored alongside (never inside) each item's value.
import Foundation
import Security

/// A central, versioned wrapper over the iOS Keychain generic-password API (SEC-052).
///
/// The SecItem query/attribute plumbing that was previously open-coded in `KeychainTokenStore`
/// (and that any future secret at rest would otherwise re-copy) lives here in one place, so the
/// data-protection flags are pinned identically for every item:
/// - `kSecUseDataProtectionKeychain = true` (SH-002) — the modern data-protection keychain, never
///   the legacy file-based one.
/// - `kSecAttrSynchronizable = false` (SH-003) — never sync to iCloud Keychain.
/// - the `…ThisDeviceOnly` accessibility class (default
///   `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) — readable by the background ingestion path
///   after first unlock, but excluded from device/iCloud backups and never device-portable.
///
/// SEC-058: each item carries a **schema generation** integer in its `kSecAttrGeneric` attribute —
/// stored *alongside* the value, never encoded into it, so the value blob stays byte-for-byte
/// identical to the pre-marker layout (a legacy item written before this change reads back with a
/// `nil` generation and still decodes). Reading the marker back at cold launch lets the app detect
/// that an item was written by an older (or newer) schema; the version-compare decision is a pure
/// function (`KeychainSchemaMigration.plan`) so it is unit-testable without touching the real
/// Keychain.
public struct KeychainStore: Sendable {
    /// The generation this build stamps onto items it writes. Bump when the on-item layout changes
    /// (e.g. a new value encoding) so older items are detectable via `KeychainSchemaMigration`.
    public static let currentSchemaVersion = 1

    /// The service + account keying the single generic-password item.
    public let service: String
    public let account: String
    /// Bridged to `String` for storage so the type stays `Sendable`; re-bridges to the equivalent
    /// `CFString` at the SecItem boundary (the Keychain compares the protection class by value).
    private let accessibility: String

    public init(service: String,
                account: String,
                accessibility: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) {
        self.service = service
        self.account = account
        self.accessibility = accessibility as String
    }

    /// The outcome of a `read()`, distinguishing an item that is present, genuinely absent, or
    /// temporarily unreadable (locked Keychain before first unlock). Mirrors the fail-CLOSED contract
    /// callers rely on so a transient locked read is never mistaken for "no item".
    public enum ReadOutcome: Sendable {
        /// The item was read. `schemaVersion` is the stored generation, or `nil` for a legacy item
        /// written before the marker existed.
        case found(data: Data, schemaVersion: Int?)
        /// No item is stored (`errSecItemNotFound`).
        case notFound
        /// The item could not be read right now (any other OSStatus, e.g.
        /// `errSecInteractionNotAllowed` on a cold/background launch before first unlock).
        case inaccessible(OSStatus)
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // SH-002: force the modern data-protection keychain (never the legacy file-based one).
            kSecUseDataProtectionKeychain as String: true,
            // SH-003: explicitly never sync to iCloud Keychain (`…ThisDeviceOnly` already implies this;
            // this is a regression guard against a future accessibility-class change).
            kSecAttrSynchronizable as String: false
        ]
    }

    /// Read the item's value data together with its schema-generation marker. Reports the real
    /// OSStatus so a locked Keychain (`.inaccessible`) is never collapsed into `.notFound`.
    public func read() -> ReadOutcome {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let attrs = item as? [String: Any],
                  let data = attrs[kSecValueData as String] as? Data else { return .notFound }
            let version = Self.decodeVersion(attrs[kSecAttrGeneric as String] as? Data)
            return .found(data: data, schemaVersion: version)
        case errSecItemNotFound:
            return .notFound
        default:
            return .inaccessible(status)
        }
    }

    /// Upsert the item, stamping the schema generation into `kSecAttrGeneric`. Always pins the
    /// accessibility class; the value data (`kSecValueData`) is written unchanged. Best-effort and
    /// non-throwing — a persistence failure must never trap the caller.
    public func write(_ data: Data, schemaVersion: Int = KeychainStore.currentSchemaVersion) {
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrGeneric as String: Self.encodeVersion(schemaVersion),
            kSecAttrAccessible as String: accessibility
        ]
        // Upsert: update in place, fall back to add when the item does not exist yet.
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    /// Delete the item (idempotent — a missing item is not an error to the caller).
    public func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    /// SEC-058: how the currently stored item's generation relates to what this build expects. Reads
    /// the marker and runs the pure `KeychainSchemaMigration.plan` comparison; returns `nil` when the
    /// item is absent or unreadable (nothing to migrate right now).
    public func schemaMigration(current: Int = KeychainStore.currentSchemaVersion) -> KeychainSchemaMigration? {
        guard case .found(_, let stored) = read() else { return nil }
        return KeychainSchemaMigration.plan(stored: stored, current: current)
    }

    // MARK: - Version marker encoding

    /// UTF-8 decimal encoding of the generation, kept trivial and self-describing so a marker can be
    /// inspected by hand and decoded independent of any Codable layout.
    private static func encodeVersion(_ version: Int) -> Data {
        Data(String(version).utf8)
    }

    private static func decodeVersion(_ data: Data?) -> Int? {
        guard let data, let text = String(data: data, encoding: .utf8) else { return nil }
        return Int(text)
    }
}

/// SEC-058: the pure, unit-testable decision for how a stored Keychain item's schema generation
/// relates to the generation this build expects. Deliberately free of any SecItem call so it can be
/// exercised in a plain unit test with hand-supplied version numbers.
public enum KeychainSchemaMigration: Equatable, Sendable {
    /// The stored item predates the version marker (no `kSecAttrGeneric`). Treat as generation 0:
    /// still readable, but a migrating write should re-stamp it to the current generation.
    case legacyUnversioned
    /// Stored generation matches the current build — nothing to do.
    case current
    /// Stored generation is older than current — an upgrade migration should run.
    case upgrade(from: Int, to: Int)
    /// Stored generation is NEWER than this build writes (item written by a future app version, e.g.
    /// after a downgrade). Fail-safe: read it as-is, but do NOT silently downgrade the marker.
    case newer(stored: Int, current: Int)

    /// Compare a stored generation (`nil` == legacy/unmarked) against the current one.
    public static func plan(stored: Int?,
                            current: Int = KeychainStore.currentSchemaVersion) -> KeychainSchemaMigration {
        guard let stored else { return .legacyUnversioned }
        if stored == current { return .current }
        return stored < current ? .upgrade(from: stored, to: current) : .newer(stored: stored, current: current)
    }

    /// Whether a migration step is required before the item can be trusted at the current layout.
    /// A `.newer` item is left untouched (never downgraded), so it does not require migration here.
    public var requiresMigration: Bool {
        switch self {
        case .legacyUnversioned, .upgrade: return true
        case .current, .newer: return false
        }
    }
}
