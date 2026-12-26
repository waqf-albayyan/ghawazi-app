// Maps an incoming sender or card reference to a user account; prompts once for unknown senders.
import Foundation

/// Persists the sender→account mapping table. Abstracted so the mapper is testable with an
/// in-memory store and ships with a `UserDefaults` store (the table is tiny: a few string keys).
/// Not itself `Sendable`: `AccountMapper` owns the store and serializes every access under its lock.
public protocol AccountMappingStore {
    func load() -> [String: UUID]
    func save(_ mappings: [String: UUID])

    /// SVC-03: persist the *pending* (seen-but-unmapped) sender set alongside the mappings so a sender
    /// that landed in the inbox before the user opened the mapping UI survives an app kill. Defaulted to
    /// a no-op so stores that don't persist pending (in-memory/legacy plist) keep compiling unchanged;
    /// only `FileProtectedAccountMappingStore` overrides them.
    func loadPending() -> [String: SenderDescriptor]
    func savePending(_ pending: [String: SenderDescriptor])

    /// SVC-02: an opaque token that moves whenever the backing store is mutated on disk — including by a
    /// *different process* (e.g. the share extension appending a mapping). `AccountMapper` reads it before a
    /// lookup and reloads its in-memory copy when the token changes, so a cross-process write is seen without
    /// an app relaunch. `nil` means the store can't be mutated out-of-process (in-memory / legacy plist) — the
    /// mapper then skips reloading, preserving the old load-once behavior. Cheap and offline-safe: a single
    /// file-attribute stat, never a read of the contents.
    func modificationToken() -> Date?
}

public extension AccountMappingStore {
    func loadPending() -> [String: SenderDescriptor] { [:] }
    func savePending(_ pending: [String: SenderDescriptor]) {}
    func modificationToken() -> Date? { nil }
}

/// `UserDefaults`-backed store. The map is serialized as `[key: uuidString]` so it round-trips as a
/// plist dictionary.
///
/// SH-035 SECURITY POSTURE. This store writes the sender→account table — `origin#ref`, where `origin`
/// is the bank id and `ref` is the card last-4 — to an **unencrypted, backup-captured** `UserDefaults`
/// plist, revealing which banks/cards the user holds (the same PII class audit #24 protected for
/// DriftCapture). It is retained ONLY as a legacy/migration source and for tests that pass an explicit
/// `defaults`; new production wiring uses `FileProtectedAccountMappingStore` (the `AccountMapper` default),
/// which moves the table into a file-protected, backup-excluded JSON file and PURGES this plist on first
/// load. Existing callers that construct this type directly keep compiling unchanged.
public struct UserDefaultsAccountMappingStore: AccountMappingStore {
    private let defaults: UserDefaults
    private let storageKey: String

    /// Default key for the legacy plist — shared with `FileProtectedAccountMappingStore` so the migration
    /// reads/purges the same location.
    public static let defaultStorageKey = "ghawazi.accountMappings"

    public init(defaults: UserDefaults = .standard, storageKey: String = UserDefaultsAccountMappingStore.defaultStorageKey) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    public func load() -> [String: UUID] {
        Self.decode(defaults.dictionary(forKey: storageKey) as? [String: String])
    }

    public func save(_ mappings: [String: UUID]) {
        defaults.set(Self.encode(mappings), forKey: storageKey)
    }

    /// `[key: UUID]` → plist-safe `[key: uuidString]`.
    static func encode(_ mappings: [String: UUID]) -> [String: String] {
        mappings.reduce(into: [String: String]()) { $0[$1.key] = $1.value.uuidString }
    }

    /// plist `[key: uuidString]` → `[key: UUID]`, dropping any unparsable entry.
    static func decode(_ raw: [String: String]?) -> [String: UUID] {
        guard let raw else { return [:] }
        return raw.reduce(into: [:]) { result, pair in
            if let id = UUID(uuidString: pair.value) { result[pair.key] = id }
        }
    }
}

/// SH-035: the production `AccountMappingStore`. Moves the sender→account table off the unencrypted,
/// backup-captured `UserDefaults` plist (which revealed the user's bank/card holdings) into a
/// **file-protected, backup-excluded** JSON file in the app container — mirroring the DriftCapture (#24),
/// `LearnedRuleStore` (SH-036) and `MerchantAliasStore` (SH-037) at-rest hardening so the whole
/// merchant/sender-derivative corpus shares one posture.
///
///   • at-rest: stored in `…/Application Support/Ghawazi/account-mappings.json` with the
///     `.completeFileProtectionUnlessOpen` class (matching the SwiftData store) so the locked-device
///     `ForwardMessageIntent` ingestion path can still resolve/append, and excluded from iCloud/iTunes
///     backups. A one-time migration moves any legacy plist table into the protected file and PURGES the
///     old unprotected copy, so the fix is real and not merely additive.
///   • offline-first: pure on-device file I/O, no network; `.completeUnlessOpen` keeps locked reads working.
public struct FileProtectedAccountMappingStore: AccountMappingStore {
    private let fileURL: URL
    /// SVC-03: sibling protected file holding the *pending* sender set, so senders seen before the user
    /// opened the mapping UI survive an app kill. Same at-rest posture as `fileURL` (the descriptors carry
    /// the same bank/card-tail PII).
    private let pendingFileURL: URL
    /// Legacy `UserDefaults` location, read once during migration then purged.
    private let legacyDefaults: UserDefaults
    private let legacyStorageKey: String

    public init(
        fileURL: URL = FileProtectedAccountMappingStore.defaultFileURL,
        pendingFileURL: URL = FileProtectedAccountMappingStore.defaultPendingFileURL,
        legacyDefaults: UserDefaults = .standard,
        legacyStorageKey: String = UserDefaultsAccountMappingStore.defaultStorageKey
    ) {
        self.fileURL = fileURL
        self.pendingFileURL = pendingFileURL
        self.legacyDefaults = legacyDefaults
        self.legacyStorageKey = legacyStorageKey
    }

    public func load() -> [String: UUID] { (try? checkedMappings()) ?? [:] }

    func checkedMappings() throws -> [String: UUID] {
        if let raw = try LedgerReadFiles.decode([String: String].self, at: fileURL) {
            let mappings = try Self.validate(raw)
            if legacyDefaults.object(forKey: legacyStorageKey) != nil {
                legacyDefaults.removeObject(forKey: legacyStorageKey)
            }
            return mappings
        }
        guard let legacy = legacyDefaults.object(forKey: legacyStorageKey) else { return [:] }
        guard let raw = legacy as? [String: String] else { throw DefaultsJSON.Failure.incompatible }
        let mappings = try Self.validate(raw)
        try writeMappings(mappings)
        legacyDefaults.removeObject(forKey: legacyStorageKey)
        return mappings
    }

    private static func validate(_ raw: [String: String]) throws -> [String: UUID] {
        let mappings = UserDefaultsAccountMappingStore.decode(raw)
        guard mappings.count == raw.count else { throw DefaultsJSON.Failure.damaged }
        return mappings
    }

    public func save(_ mappings: [String: UUID]) { try? writeMappings(mappings) }

    func writeMappings(_ mappings: [String: UUID]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let raw = UserDefaultsAccountMappingStore.encode(mappings)
        try JSONEncoder().encode(raw).write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        Self.excludeFromBackup(fileURL)
    }

    public func loadPending() -> [String: SenderDescriptor] { (try? checkedPending()) ?? [:] }

    func checkedPending() throws -> [String: SenderDescriptor] {
        let rows = try LedgerReadFiles.decode([String: SenderDescriptor].self, at: pendingFileURL) ?? [:]
        guard rows.allSatisfy({ $0.key == $0.value.key }) else { throw DefaultsJSON.Failure.damaged }
        return rows
    }

    /// SVC-03: persist the pending set with the same file-protected, backup-excluded posture as the mappings.
    public func savePending(_ pending: [String: SenderDescriptor]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: pendingFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(pending) else { return }
        try? data.write(to: pendingFileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        Self.excludeFromBackup(pendingFileURL)
    }

    /// SVC-02: the later of the mappings/pending file modification dates, so a write to *either* file — by
    /// this process or a cross-process one (share extension) — moves the token and triggers a reload. `nil`
    /// only when neither file exists yet (nothing to reload). A pure attribute stat, no content read.
    public func modificationToken() -> Date? {
        let fm = FileManager.default
        let dates = [fileURL, pendingFileURL].compactMap {
            (try? fm.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
        return dates.max()
    }

    /// Wipe the protected table (and any lingering legacy plist) — the consent-withdrawal / right-to-erasure
    /// hook (SH-042). After this, `load()` returns empty and the file no longer exists.
    public func purge() {
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: pendingFileURL)
        legacyDefaults.removeObject(forKey: legacyStorageKey)
    }

    // MARK: - Storage location (file-protected, backup-excluded)

    /// `…/Application Support/Ghawazi/account-mappings.json` in the app container. Mirrors
    /// `DriftCaptureStore.defaultFileURL`.
    public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("account-mappings.json")
    }

    /// SVC-03: `…/Application Support/Ghawazi/account-pending.json` — sibling of the mappings file.
    public static var defaultPendingFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("account-pending.json")
    }

    /// Best-effort exclusion of the store file from device/iCloud backups.
    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

/// Non-persistent store for tests and previews. Access is serialized by `AccountMapper`'s lock.
public final class InMemoryAccountMappingStore: AccountMappingStore, @unchecked Sendable {
    private var mappings: [String: UUID]
    public init(_ mappings: [String: UUID] = [:]) { self.mappings = mappings }
    public func load() -> [String: UUID] { mappings }
    public func save(_ mappings: [String: UUID]) { self.mappings = mappings }
}

/// A sender awaiting a one-time account assignment — what the mapping UI lists. `key` is the stable
/// mapping key (also the `Identifiable` id); the rest is just for a readable label.
public struct SenderDescriptor: Identifiable, Hashable, Sendable, Codable {
    public let key: String
    public let bankId: String?
    public let senderId: String?
    public let accountRef: String?

    public var id: String { key }

    public init(key: String, bankId: String?, senderId: String?, accountRef: String?) {
        self.key = key
        self.bankId = bankId
        self.senderId = senderId
        self.accountRef = accountRef
    }

    /// e.g. "Bank Muscat •••• 1234" / "Alizz" / "Unknown sender".
    public var displayName: String {
        let origin = bankId.map(Self.prettifyBankId) ?? senderId ?? "Unknown sender"
        if let accountRef, !accountRef.isEmpty {
            return "\(origin) •••• \(accountRef)"
        }
        return origin
    }

    /// "bank-muscat" → "Bank Muscat".
    private static func prettifyBankId(_ id: String) -> String {
        id.split(separator: "-").map { $0.capitalized }.joined(separator: " ")
    }
}

/// Routes each incoming message to the account it belongs to, the multi-account correctness that the
/// ingestion pipeline needs: without it every auto-ingested transaction would pile onto one account.
///
/// **The seam it fills:** `IngestionService` resolves an account via an injected
/// `@Sendable (ParseResult) -> UUID`. v0.3.0 wired a constant "inbox" there; this mapper replaces it
/// (`asResolver`). For a **known** (sender, card-ref) it returns the mapped account; for an **unknown**
/// one it records the sender as *pending* and returns the inbox account, so the transaction is still
/// stored while the mapping UI prompts the user once. After the user assigns an account, the mapping
/// is persisted and every subsequent message with that key auto-maps — no further prompts.
///
/// **Key derivation:** `origin#ref`, where `origin` is the resolved `bankId` (or the raw `senderId`
/// when the bank is unknown) and `ref` is the parsed card/account reference. When a message carries no
/// card ref, the key is the bank alone (one account for that whole sender). Origin is lowercased so
/// SMS sender-casing drift doesn't fork a sender into two mappings.
///
/// **SVC-01 — one bank, two sender ids:** `bankId` alone isn't always populated (e.g. a paste path, or a
/// message parsed without the sender resolver having run), so a bank reachable through two different SMS
/// sender ids (`"BankMuscat"` and a numeric shortcode) would fork into two `senderId`-keyed mappings. When
/// a `SenderResolver` is injected, a `nil`-`bankId` `senderId` is first normalized to its canonical
/// `bankId` before keying, so both sender ids converge on one mapping. A one-time init migration re-keys any
/// pre-existing forked mappings to their resolved bank. Unknown senders (not one of our banks) are left as
/// the lowercased `senderId` exactly as before — never a wrong guess.
///
/// `@unchecked Sendable`: all mutable state is guarded by `lock`, so the synchronous `@Sendable`
/// resolver is safe under the actor's concurrent ingests.
public final class AccountMapper: @unchecked Sendable {

    private let lock = NSLock()
    private var mappings: [String: UUID]
    private var pending: [String: SenderDescriptor] = [:]
    private let store: any AccountMappingStore

    /// SVC-02: the store's modification token as of our last read/write of it. When the store reports a newer
    /// token before a lookup, a cross-process write happened and we reload. `nil` for stores that can't mutate
    /// out-of-process, which disables reloading entirely (load-once, as before). Guarded by `lock`.
    private var lastToken: Date?
    private var readFailed = false

    /// SVC-01: normalizes a raw SMS `senderId` to its canonical `bankId` so a bank reached through two
    /// sender ids keys to one mapping. `nil` (the default) preserves the pre-SVC-01 `bankId ?? senderId`
    /// keying byte-for-byte — inject `IngestionComposition.senderResolver` at the production seam to enable
    /// convergence.
    private let senderResolver: SenderResolver?

    /// Account that holds transactions whose sender isn't mapped yet (the v0.3.2 "inbox").
    public let fallbackAccountId: UUID

    /// SH-035: the default store is now the **file-protected, backup-excluded** `FileProtectedAccountMappingStore`
    /// (the old `UserDefaultsAccountMappingStore` left the bank/card-tail table in an unencrypted, backed-up
    /// plist). The default value changing is additive — the signature is unchanged and any caller passing an
    /// explicit `store` (e.g. tests with `InMemoryAccountMappingStore`) is unaffected. On first load the
    /// protected store migrates and purges any legacy plist table.
    public init(
        fallbackAccountId: UUID,
        store: any AccountMappingStore = FileProtectedAccountMappingStore(),
        senderResolver: SenderResolver? = nil
    ) {
        self.fallbackAccountId = fallbackAccountId
        self.store = store
        self.senderResolver = senderResolver

        var loaded: [String: UUID]
        var loadedPending: [String: SenderDescriptor]
        do {
            (loaded, loadedPending) = try Self.readTables(store)
        } catch {
            self.mappings = [:]
            self.readFailed = true
            return
        }

        // SVC-01: one-time convergence of pre-existing forked mappings. Before sender→bank normalization
        // existed, the same bank reached via two SMS sender ids could persist under two keys. Re-key every
        // stored mapping (and pending sender) to its resolved-bank canonical key, merging duplicates. Runs
        // only when a resolver is injected, is a no-op when nothing needs re-keying, and never overwrites an
        // existing canonical mapping (the bank-resolved path is the source of truth on a collision).
        if let senderResolver {
            let migratedMappings = Self.migrateForkedMappings(loaded, resolver: senderResolver)
            if migratedMappings != loaded {
                loaded = migratedMappings
                store.save(loaded)
            }
            let migratedPending = Self.migrateForkedPending(loadedPending, resolver: senderResolver)
            if migratedPending != loadedPending {
                loadedPending = migratedPending
                store.savePending(loadedPending)
            }
        }

        self.mappings = loaded
        // SVC-03: restore pending senders seen in a prior session (dropping any that got mapped meanwhile),
        // so an inbox transaction whose sender was never opened still gets its one-time prompt after relaunch.
        self.pending = loadedPending.filter { self.mappings[$0.key] == nil }
        // SVC-02: baseline the modification token to the on-disk state we just read (after any migration
        // save), so the first lookup doesn't needlessly reload our own writes.
        self.lastToken = store.modificationToken()
    }

    // MARK: - Key

    /// Stable mapping key for a parsed message, or `nil` when the origin can't be identified at all
    /// (no bank and no sender) — such a message can't be mapped or meaningfully prompted for.
    public func key(for result: ParseResult) -> String? {
        guard let origin = canonicalOrigin(bankId: result.bankId, senderId: result.senderId) else { return nil }

        if let ref = result.accountRef.value?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
            return "\(origin)#\(ref)"
        }
        return origin
    }

    /// SVC-01: the stable, lowercased origin token for a message. `bankId` is authoritative when the parser
    /// resolved the bank; otherwise the raw `senderId` is normalized to its canonical `bankId` via the
    /// injected `SenderResolver`, so the *same* bank reached through two SMS sender ids keys to one mapping
    /// instead of forking. With no resolver injected — or a sender unknown to it — the lowercased sender id
    /// is used exactly as before (unknown senders can't be canonicalized; never a wrong guess).
    private func canonicalOrigin(bankId: String?, senderId: String?) -> String? {
        // Match the pre-SVC-01 `bankId ?? senderId` precedence exactly: fall back to `senderId` only when
        // `bankId` is `nil` (an authoritative-but-empty `bankId` still resolves to `nil`, as before).
        if let bankId {
            let origin = bankId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return origin.isEmpty ? nil : origin
        }
        guard let sender = senderId?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty else {
            return nil
        }
        if let resolved = senderResolver?.bankId(forSenderId: sender)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !resolved.isEmpty {
            return resolved
        }
        return sender.lowercased()
    }

    // MARK: - SVC-01 migration

    /// The canonical form of a stored `origin#ref` (or bare `origin`) key: if the resolver recognizes the
    /// origin as a bank sender, its `bankId` replaces the origin; otherwise the key is returned unchanged.
    /// The `#ref` suffix (if any) is preserved verbatim — only the origin is normalized.
    static func canonicalKey(_ key: String, resolver: SenderResolver) -> String {
        let origin: String
        let refSuffix: String
        if let hashIndex = key.firstIndex(of: "#") {
            origin = String(key[..<hashIndex])
            refSuffix = String(key[hashIndex...])   // includes the leading '#'
        } else {
            origin = key
            refSuffix = ""
        }
        guard !origin.isEmpty,
              let bankId = resolver.bankId(forSenderId: origin)?
                  .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !bankId.isEmpty else { return key }
        return bankId + refSuffix
    }

    /// One-time re-key of stored mappings onto their resolved-bank canonical key, merging forked duplicates.
    /// Entries already at their canonical key win a collision (the bank-resolved path is the source of truth);
    /// forked entries are folded in only where a canonical winner is absent. Returns the input unchanged when
    /// nothing needs re-keying, so the caller can skip a redundant persist.
    static func migrateForkedMappings(_ mappings: [String: UUID], resolver: SenderResolver) -> [String: UUID] {
        var merged: [String: UUID] = [:]
        var changed = false
        // Pass 1: entries already at their canonical key take precedence.
        for key in mappings.keys.sorted() {
            guard let account = mappings[key] else { continue }
            if canonicalKey(key, resolver: resolver) == key, merged[key] == nil { merged[key] = account }
        }
        // Pass 2: fold forked entries into their canonical key without overwriting a canonical winner.
        for key in mappings.keys.sorted() {
            guard let account = mappings[key] else { continue }
            let canonical = canonicalKey(key, resolver: resolver)
            if canonical == key { continue }
            changed = true
            if merged[canonical] == nil { merged[canonical] = account }
        }
        return changed ? merged : mappings
    }

    /// SVC-01 counterpart for the *pending* set: re-key seen-but-unmapped senders to their canonical key and
    /// rebuild the descriptor under it, so a fork seen before the mapping UI opened doesn't prompt twice and
    /// an assignment lands on the same key later ingests produce. Same merge policy as `migrateForkedMappings`.
    static func migrateForkedPending(
        _ pending: [String: SenderDescriptor], resolver: SenderResolver
    ) -> [String: SenderDescriptor] {
        var merged: [String: SenderDescriptor] = [:]
        var changed = false
        for key in pending.keys.sorted() {
            guard let descriptor = pending[key] else { continue }
            if canonicalKey(key, resolver: resolver) == key, merged[key] == nil { merged[key] = descriptor }
        }
        for key in pending.keys.sorted() {
            guard let descriptor = pending[key] else { continue }
            let canonical = canonicalKey(key, resolver: resolver)
            if canonical == key { continue }
            changed = true
            if merged[canonical] == nil {
                merged[canonical] = SenderDescriptor(
                    key: canonical,
                    bankId: descriptor.bankId,
                    senderId: descriptor.senderId,
                    accountRef: descriptor.accountRef
                )
            }
        }
        return changed ? merged : pending
    }

    // MARK: - Resolution

    /// Pure read: the mapped account for this message, or `nil` if unmapped. No side effects — does
    /// not record a pending request (use `resolveForIngestion` for that).
    public func mappedAccountId(for result: ParseResult) -> UUID? {
        guard let key = key(for: result) else { return nil }
        return withLock {
            guard reloadIfChangedLocked() else { return nil }
            return mappings[key]
        }
    }

    /// The resolver `IngestionService` calls for every message: the mapped account when known, else
    /// the inbox account — recording the sender as pending so the UI can prompt for it once.
    public func resolveForIngestion(_ result: ParseResult) -> UUID {
        guard let key = key(for: result) else { return fallbackAccountId }
        return withLock {
            // SVC-02: pick up a mapping a cross-process writer (share extension) added since we last read.
            guard reloadIfChangedLocked() else { return fallbackAccountId }
            if let mapped = mappings[key] { return mapped }
            if pending[key] == nil {
                pending[key] = SenderDescriptor(
                    key: key,
                    bankId: result.bankId,
                    senderId: result.senderId,
                    accountRef: result.accountRef.value
                )
                // SVC-03: persist so a sender seen now survives an app kill before the mapping UI is opened.
                store.savePending(pending)
                lastToken = store.modificationToken() // SVC-02: don't reload our own write on the next lookup.
            }
            return fallbackAccountId
        }
    }

    /// Drop-in replacement for `IngestionService`'s `resolveAccountId` closure.
    public var asResolver: @Sendable (ParseResult) -> UUID {
        { [self] result in resolveForIngestion(result) }
    }

    // MARK: - Mapping management

    /// Senders seen but not yet mapped, for the mapping UI to resolve. Sorted for stable display.
    public func pendingMappings() -> [SenderDescriptor] {
        (try? pendingMappingsChecked()) ?? []
    }

    func pendingMappingsChecked() throws -> [SenderDescriptor] {
        try withLock {
            guard reloadIfChangedLocked(force: true) else { throw DefaultsJSON.Failure.damaged }
            return Array(pending.values)
        }.sorted { $0.displayName < $1.displayName }
    }

    public func assign(_ accountId: UUID, toKey key: String) {
        try? assignChecked(accountId, toKey: key)
    }

    /// A failed table read must never replace history or consume the pending prompt.
    func assignChecked(_ accountId: UUID, toKey key: String, expecting sender: SenderDescriptor? = nil) throws {
        try withLock {
            guard reloadIfChangedLocked(force: true) else { throw DefaultsJSON.Failure.damaged }
            if let sender, pending[key] != sender { throw DefaultsJSON.Failure.stale }
            var updated = mappings
            updated[key] = accountId
            if let protected = store as? FileProtectedAccountMappingStore {
                try protected.writeMappings(updated)
            } else {
                store.save(updated)
            }
            mappings = updated
            pending[key] = nil
            // A pending row left on disk is filtered by its committed mapping on every read.
            store.savePending(pending)
            lastToken = store.modificationToken()
        }
    }

    /// Convenience for the UI, which holds a `SenderDescriptor`.
    public func assign(_ accountId: UUID, to descriptor: SenderDescriptor) {
        assign(accountId, toKey: descriptor.key)
    }

    /// Whether this message's sender already has a mapping.
    public func hasMapping(for result: ParseResult) -> Bool {
        mappedAccountId(for: result) != nil
    }

    /// Drop every mapping and pending sender from memory and persistence — the consent-withdrawal /
    /// right-to-erasure hook (SH-035 / SH-042). When the backing store is the file-protected store its
    /// JSON file (and any legacy plist) is deleted; for the legacy `UserDefaults` store the table is
    /// overwritten empty. After this, the mapper resolves everything to the inbox until the user re-maps.
    public func purgeAll() {
        withLock {
            mappings.removeAll()
            pending.removeAll()
            if let protectedStore = store as? FileProtectedAccountMappingStore {
                protectedStore.purge() // removes both the mappings and pending files
            } else {
                store.save([:])
                store.savePending([:]) // SVC-03: clear any persisted pending set too.
            }
            lastToken = store.modificationToken() // SVC-02: baseline to the post-purge state.
        }
    }

    // MARK: - SVC-02 cross-process reload

    /// Reload the in-memory mapping/pending tables if the backing store changed on disk since we last touched
    /// it. The store's `modificationToken()` moves on any write — including a cross-process one (the share
    /// extension appending a mapping) — so a change made outside this process is picked up on the next lookup
    /// instead of only after an app relaunch. A no-op (single file stat) when nothing changed, and skipped
    /// entirely for stores whose token is `nil` (in-memory / legacy plist can't mutate out-of-process). Applies
    /// the same SVC-01 forked-key normalization as `init` in memory, but never writes back — reloading must
    /// stay a cheap read so it can run before every lookup. Must be called under `lock`.
    private static func readTables(_ store: any AccountMappingStore) throws -> ([String: UUID], [String: SenderDescriptor]) {
        if let protected = store as? FileProtectedAccountMappingStore {
            return try (protected.checkedMappings(), protected.checkedPending())
        }
        return (store.load(), store.loadPending())
    }

    private func reloadIfChangedLocked(force: Bool = false) -> Bool {
        let token = store.modificationToken()
        let checkFiles = force && store is FileProtectedAccountMappingStore
        guard checkFiles || readFailed || token != lastToken else { return true }
        var loaded: [String: UUID]
        var loadedPending: [String: SenderDescriptor]
        do {
            (loaded, loadedPending) = try Self.readTables(store)
        } catch {
            readFailed = true
            return false
        }
        if let senderResolver {
            loaded = Self.migrateForkedMappings(loaded, resolver: senderResolver)
            loadedPending = Self.migrateForkedPending(loadedPending, resolver: senderResolver)
        }
        mappings = loaded
        pending = loadedPending.filter { mappings[$0.key] == nil }
        lastToken = token
        readFailed = false
        return true
    }

    // MARK: - Locking

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
