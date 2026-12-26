// Local actions are independent of purchase history. Legacy purchase identity is for
// recovery and presentation only. Hosted services require separate account-bound grants.
import Foundation
import Combine
import Security
import CryptoKit

public enum PremiumFeature: String, CaseIterable, Sendable {
    case cloudAI, cloudSync
    case advancedReports, additionalAccounts, autoInput, dashboardCustomization, budgets
}

/// Only the authenticated rights response supplies these values. A local receipt, profile,
/// referral or trial alone cannot authorize a cloud request.
struct VerifiedCloudAIGrant: Equatable, Sendable {
    let userID: UUID
    let premiumExpiresAt: Date?
    let cloudAI: Bool

    // Callers migrating from the old response may still pass the retired flag.
    init(userID: UUID, lifetime _: Bool = false, premiumExpiresAt: Date?, cloudAI: Bool) {
        self.userID = userID
        self.premiumExpiresAt = premiumExpiresAt
        self.cloudAI = cloudAI
    }

    func allows(sessionUserID: UUID?, consent: Bool, now: Date) -> Bool {
        guard let premiumExpiresAt else { return false }
        return cloudAI && consent && sessionUserID == userID && premiumExpiresAt > now
    }
}

public enum EntitlementDecision: Equatable, Sendable {
    case allowed
    case blocked(String)

    public var isAllowed: Bool { self == .allowed }
    public var prompt: String? {
        if case .blocked(let reason) = self { return reason }
        return nil
    }
}

public struct EntitlementService: Sendable {
    /// Historical value retained for migrations and regression tests.
    public static let freeAccountLimit = 2
    public let tier: Tier
    public init(tier: Tier) { self.tier = tier }

    public func isEntitled(to feature: PremiumFeature) -> Bool {
        switch feature {
        case .advancedReports, .additionalAccounts, .autoInput, .dashboardCustomization, .budgets:
            return true
        case .cloudAI, .cloudSync:
            // Tier is never a substitute for verified, account-specific remote permissions.
            return false
        }
    }

    public func evaluate(_ feature: PremiumFeature) -> EntitlementDecision {
        isEntitled(to: feature) ? .allowed : .blocked(feature.rawValue)
    }

    public var accountLimit: Int? { nil }
    public func canAddAccount(activeAccountCount: Int) -> Bool { true }
    public func evaluateAddAccount(activeAccountCount: Int) -> EntitlementDecision { .allowed }

    // MARK: - AI client factory

    /// The shipping app uses the local model. Compatibility tests can inject an alternate client.
    static func makeAIClient(
        userEnabled: Bool = true,
        deviceCapable: OnDeviceModelCapability = OnDeviceModelCapabilityProbe.current(),
        cloudFallback: AIClient? = nil,
        telemetry: AIRoutingTelemetry = AIRoutingTelemetry()
    ) -> AIClient {
        let local = OnDeviceAIClient.system(userEnabled: userEnabled, deviceCapable: deviceCapable)
        return CompositeAIClient(onDevice: local, cloud: cloudFallback, telemetry: telemetry)
    }
}

// MARK: - Server-backed entitlement (legacy identity)

/// Only Premium is recognized. Retired and unknown server values resolve to free.
public enum SubscriptionStatus {
    public static func tier(forSubscriptionStatus status: String) -> Tier {
        status == "premium" ? .premium : .free
    }
}

/// One row of `public.profiles` as returned by PostgREST (camel/snake mirror of the migration).
public struct ProfileWire: Codable, Equatable, Sendable {
    public let user_id: String
    public let email: String?
    public let subscription_status: String
    public let subscription_source: String?
    public let subscription_expires_at: String?
    /// The "help improve Ghawazi" retention consent flag (migration 0029) — default-off, user-editable.
    /// Decoded leniently (missing key → `false`) so a device talking to a server whose migration hasn't
    /// landed yet doesn't fail the WHOLE profile decode over one additive column.
    public let improveOptIn: Bool
    /// Historical metadata for compatibility. Never a purchase or grant.
    public let promoPremiumUntil: String?

    private enum CodingKeys: String, CodingKey {
        case user_id, email, subscription_status, subscription_source, subscription_expires_at
        case improveOptIn = "improve_opt_in"
        case promoPremiumUntil = "promo_premium_until"
    }

    public init(
        user_id: String, email: String?, subscription_status: String, subscription_source: String?,
        subscription_expires_at: String?, improveOptIn: Bool = false, promoPremiumUntil: String? = nil
    ) {
        self.user_id = user_id
        self.email = email
        self.subscription_status = subscription_status
        self.subscription_source = subscription_source
        self.subscription_expires_at = subscription_expires_at
        self.improveOptIn = improveOptIn
        self.promoPremiumUntil = promoPremiumUntil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        user_id = try c.decode(String.self, forKey: .user_id)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        subscription_status = try c.decode(String.self, forKey: .subscription_status)
        subscription_source = try c.decodeIfPresent(String.self, forKey: .subscription_source)
        subscription_expires_at = try c.decodeIfPresent(String.self, forKey: .subscription_expires_at)
        improveOptIn = try c.decodeIfPresent(Bool.self, forKey: .improveOptIn) ?? false
        promoPremiumUntil = try c.decodeIfPresent(String.self, forKey: .promoPremiumUntil)
    }

    /// The *nominal* tier the status names, ignoring expiry. Use `effectiveTier(now:)` for the real one.
    public var tier: Tier { SubscriptionStatus.tier(forSubscriptionStatus: subscription_status) }

    /// Parsed `subscription_expires_at` (ISO8601 timestamptz), or `nil` for a missing or
    /// unparseable value. Reuses the canonical sync date parser so device + server agree on the format.
    public var expiresAtDate: Date? {
        guard let s = subscription_expires_at else { return nil }
        return SyncDate.date(s)
    }

    /// Respect the profile expiry for local display. Hosted rights separately require a verified term.
    public func effectiveTier(now: Date) -> Tier {
        switch tier {
        case .premium:  return (expiresAtDate.map { $0 > now } ?? true) ? .premium : .free
        case .free:     return .free
        }
    }
}

/// The last-known authoritative entitlement, cached for offline use. Carries the resolved `tier` plus
/// the metadata the bounded-staleness grace needs (SEC#72): `lastVerifiedAt` (when a server/StoreKit
/// verdict last set it — NOT bumped on an offline keep-alive) and `expiresAt` (the server's
/// subscription expiry, SEC#24). A forged future timestamp can only ever bound an *already-legitimate*
/// Keychain-cached premium, never grant one — the tier itself lives in the backup-excluded Keychain.
public struct CachedEntitlement: Codable, Equatable, Sendable {
    public let tier: Tier
    public let lastVerifiedAt: Date
    public let expiresAt: Date?
    public init(tier: Tier, lastVerifiedAt: Date, expiresAt: Date? = nil) {
        self.tier = tier
        self.lastVerifiedAt = lastVerifiedAt
        self.expiresAt = expiresAt
    }
}

/// Persists the last-known authoritative entitlement in the Keychain rather than plaintext UserDefaults
/// (SEC-01). `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so the background ingestion path can
/// read it after first unlock, while the item is excluded from device/iCloud backups (a backup edit
/// can therefore never inject a forged tier). Mirrors `KeychainTokenStore`.
///
/// (SEC-050/297 hardening, implemented in `KeychainEntitlementCacheStore`: the persisted blob is
/// HMAC-SHA256 signed with a per-install key held in its own device-only Keychain item, so even a raw
/// jailbroken Keychain write can no longer forge a tier — `load()` recomputes the MAC and fails closed
/// on mismatch. The device-only + backup-excluded class continues to block the backup/plist-edit vector.)
public protocol EntitlementCacheStore: Sendable {
    func load() -> CachedEntitlement?
    func save(_ entitlement: CachedEntitlement)
    func clear()
}

public extension EntitlementCacheStore {
    /// Convenience: just the cached tier (used at first-frame seeding, before any grace evaluation).
    func loadTier() -> Tier? { load()?.tier }
}

/// In-memory cache for tests/previews (no Keychain side effects).
public final class InMemoryEntitlementCacheStore: EntitlementCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entitlement: CachedEntitlement?
    public init(_ initial: CachedEntitlement? = nil) { entitlement = initial }
    /// Convenience for tests that only care about the tier (defaults to a just-verified entitlement).
    public convenience init(tier: Tier, lastVerifiedAt: Date = Date(), expiresAt: Date? = nil) {
        self.init(CachedEntitlement(tier: tier, lastVerifiedAt: lastVerifiedAt, expiresAt: expiresAt))
    }
    public func load() -> CachedEntitlement? { lock.lock(); defer { lock.unlock() }; return entitlement }
    public func save(_ entitlement: CachedEntitlement) { lock.lock(); self.entitlement = entitlement; lock.unlock() }
    public func clear() { lock.lock(); entitlement = nil; lock.unlock() }
}

/// Keychain-backed entitlement cache (SEC-01). Persists the `CachedEntitlement` as a signed envelope:
/// `{blob, mac}` where `blob` is the JSON-encoded entitlement and `mac` is an HMAC-SHA256 over it,
/// keyed by a per-install secret (SEC-050/297). `load()` recomputes and constant-time-compares the MAC,
/// so a raw Keychain write that forges a tier fails verification and the cache fails closed to re-verify.
public struct KeychainEntitlementCacheStore: EntitlementCacheStore {
    private let service: String
    private let account: String

    public init(service: String = "net.albayyan.ghawazi.entitlement", account: String = "tier") {
        self.service = service
        self.account = account
    }

    /// The signed on-disk representation. `blob` is the JSON-encoded `CachedEntitlement`; `mac` is the
    /// HMAC-SHA256 tag over `blob` under the per-install key. Both are stored, never the raw entitlement.
    private struct SignedEnvelope: Codable {
        let blob: Data
        let mac: Data
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // SH-002: force the modern data-protection keychain (never the legacy file-based one).
            kSecUseDataProtectionKeychain as String: true,
            // SH-003: explicitly never sync to iCloud Keychain (`…ThisDeviceOnly` already does; this is
            // a regression guard so a forged tier can't ride a sync into another device).
            kSecAttrSynchronizable as String: false
        ]
    }

    /// Keychain query for the per-install HMAC key — a sibling item under a distinct account, same
    /// device-only / non-synchronizable protection as the entitlement itself.
    private var macKeyQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account + ".mackey",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false
        ]
    }

    /// The per-install HMAC secret, generated once via `SecRandomCopyBytes` and stored device-only. Any
    /// failure to fetch or mint a key returns nil so callers fail closed (load → nil, save → no write)
    /// rather than trusting or emitting an unverifiable blob.
    private func macKey() -> SymmetricKey? {
        var query = macKeyQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound else { return nil }
        // First run on this install: mint the key once.
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let keyData = Data(bytes)
        var addQuery = macKeyQuery
        addQuery[kSecValueData as String] = keyData
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            // Lost a race with a concurrent writer — re-read the key the winner stored.
            return macKey()
        }
        guard addStatus == errSecSuccess else { return nil }
        return SymmetricKey(data: keyData)
    }

    public func load() -> CachedEntitlement? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        // Signed envelope (current format): verify the per-install HMAC before trusting the tier. A
        // tampered/forged blob, a missing key, or an undecodable payload all fail closed to nil so the
        // next refresh re-verifies against StoreKit/server rather than honoring a forged tier (SEC-050/297).
        if let envelope = try? JSONDecoder().decode(SignedEnvelope.self, from: data) {
            guard let key = macKey(),
                  HMAC<SHA256>.isValidAuthenticationCode(envelope.mac, authenticating: envelope.blob, using: key),
                  let cached = try? JSONDecoder().decode(CachedEntitlement.self, from: envelope.blob) else {
                return nil
            }
            return cached
        }
        // Legacy migration (unsigned): pre-HMAC caches stored the bare `CachedEntitlement` JSON — or, older
        // still, a bare tier rawValue string. Trust the tier but stamp lastVerifiedAt = .distantPast so the
        // FIRST post-upgrade refresh re-verifies (and, while still within the offline branch, keeps the
        // paid tier rather than instantly expiring it). The next save() re-persists it as a signed envelope.
        if let legacy = try? JSONDecoder().decode(CachedEntitlement.self, from: data) {
            return CachedEntitlement(tier: legacy.tier, lastVerifiedAt: .distantPast, expiresAt: legacy.expiresAt)
        }
        if let raw = String(data: data, encoding: .utf8), let tier = Tier(rawValue: raw) {
            return CachedEntitlement(tier: tier, lastVerifiedAt: .distantPast, expiresAt: nil)
        }
        return nil
    }

    public func save(_ entitlement: CachedEntitlement) {
        // Sign the entitlement under the per-install key. If either encoding or the key is unavailable we
        // write nothing rather than persist an unverifiable blob (load() would reject it anyway).
        guard let blob = try? JSONEncoder().encode(entitlement), let key = macKey() else { return }
        let mac = Data(HMAC<SHA256>.authenticationCode(for: blob, using: key))
        guard let data = try? JSONEncoder().encode(SignedEnvelope(blob: blob, mac: mac)) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    public func clear() { SecItemDelete(baseQuery as CFDictionary) }

    /// Historical identity for local display only. Hosted permissions never come from this cache.
    public static func cachedRealTier(service: String = "net.albayyan.ghawazi.entitlement",
                                      account: String = "tier",
                                      now: Date = Date(),
                                      clock: ClockHighWaterStore? = ClockHighWaterStore()) -> Tier {
        // S-11: advance() persists forward progress and returns max(mark, now) — the trusted reference.
        let trustedNow = clock.map { max(now, $0.advance(now: now)) } ?? now
        let cached = KeychainEntitlementCacheStore(service: service, account: account).load()
        return EntitlementCoordinator.trustedCache(cached, now: trustedNow)?.tier ?? .free
    }

    /// Backward-compatible reader. A historical trial marker never changes purchase identity.
    public static func cachedTier(service: String = "net.albayyan.ghawazi.entitlement",
                                  account: String = "tier",
                                  now: Date = Date(),
                                  trial _: (any TrialStore)? = nil,
                                  clock: ClockHighWaterStore? = ClockHighWaterStore()) -> Tier {
        cachedRealTier(service: service, account: account, now: now, clock: clock)
    }
}

/// The server profile contract, abstracted so `EntitlementService` (the actor below) is testable
/// without a network. `HTTPProfileClient` is the concrete PostgREST implementation, reusing the SAME
/// `SupabaseConfig` base URL + bearer-token plumbing as `AuthService`/`HTTPSyncClient`.
public protocol ProfileClient: Sendable {
    /// Fetch the caller's own `profiles` row (RLS scopes it to `auth.uid()`), or `nil` if absent.
    func fetchProfile() async throws -> ProfileWire?
    /// PATCH the caller's `profiles.email` (the only user-editable column; subscription_* is service-role only).
    func updateEmail(_ email: String) async throws
    /// PATCH the caller's `profiles.improve_opt_in` — the "help improve Ghawazi" email-retention consent
    /// flag (default-off, migration 0029). Read at `email-consume` time, so flipping this off stops any
    /// new anonymized retention immediately.
    func updateImproveOptIn(_ enabled: Bool) async throws
}

public enum ProfileError: Error, Equatable, Sendable {
    /// No bearer token — the user is local-only; the cache/StoreKit path governs entitlement instead.
    case notAuthenticated
    case malformedResponse
    case server(status: Int)
}

/// PostgREST client for `public.profiles`, over plain `URLSession` (mirrors `HTTPSyncClient`).
public struct HTTPProfileClient: ProfileClient {
    private let config: SupabaseConfig
    private let accessToken: @Sendable () -> String?
    private let session: URLSession

    /// SH-051: the session default is the dedicated **pinned-capable** `EdgeFunctionSession.make()`, NOT
    /// `URLSession.shared`. The `.shared` default was a footgun: it silently shipped the full server
    /// profile (entitlement tier + email) over system trust, on the global shared cache, for any future
    /// caller that constructed the client bare. Production wires the real pin via
    /// `EdgeFunctionSession.make(pinningDelegate:)` from `AppEnvironment` (see `hubNeeds` SH-051); tests
    /// inject their own session explicitly. There is no longer any path that defaults to `.shared`.
    public init(config: SupabaseConfig, accessToken: @escaping @Sendable () -> String?, session: URLSession = EdgeFunctionSession.make()) {
        self.config = config
        self.accessToken = accessToken
        self.session = session
    }

    public func fetchProfile() async throws -> ProfileWire? {
        guard let token = accessToken() else { throw ProfileError.notAuthenticated }
        var request = URLRequest(url: Self.endpoint(config, query: "select=*"))
        request.httpMethod = "GET"
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProfileError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw ProfileError.server(status: http.statusCode) }
        // PostgREST returns an array; RLS guarantees at most the caller's own row.
        guard let rows = try? JSONDecoder().decode([ProfileWire].self, from: data) else {
            throw ProfileError.malformedResponse
        }
        return rows.first
    }

    public func updateEmail(_ email: String) async throws {
        guard let token = accessToken() else { throw ProfileError.notAuthenticated }
        var request = URLRequest(url: Self.endpoint(config, query: "select=*"))
        request.httpMethod = "PATCH"
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["email": email])

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProfileError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw ProfileError.server(status: http.statusCode) }
    }

    public func updateImproveOptIn(_ enabled: Bool) async throws {
        guard let token = accessToken() else { throw ProfileError.notAuthenticated }
        var request = URLRequest(url: Self.endpoint(config, query: "select=*"))
        request.httpMethod = "PATCH"
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["improve_opt_in": enabled])

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProfileError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw ProfileError.server(status: http.statusCode) }
    }

    static func endpoint(_ config: SupabaseConfig, query: String) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/rest/v1/profiles?" + query) ?? config.url
    }
}

/// Source of truth for "what tier is this user really on", combining the **server** profile (when
/// online) with a **StoreKit**-verified read, and caching the result in the Keychain for offline use
/// (SEC-01, SEC-10). The plaintext UserDefaults flag is never consulted as an authority here.
///
/// `@MainActor` so SwiftUI observes `tier` changes (mirrors `FeatureFlags`/`AuthService`). All inputs
/// are injected, so this is testable with no network and no StoreKit sandbox.
@MainActor
public final class EntitlementCoordinator: ObservableObject {

    /// Bounded-staleness ceiling (SEC#72): how long the Keychain-cached tier may keep premium working
    /// **offline** without a fresh server/StoreKit verdict. Past this, the cache no longer escalates and
    /// we fall back to StoreKit-only (the only thing still provable offline) — so a server revocation
    /// eventually takes effect even on a device that never reconnects, while a single failed network
    /// call never downgrades. Measured from `CachedEntitlement.lastVerifiedAt`. Shared with the
    /// background path's `cachedTier(...)` so both agree on the number.
    public nonisolated static let maxEntitlementStaleness: TimeInterval = 30 * 24 * 60 * 60   // 30 days

    @Published public private(set) var tier: Tier
    public var verifiedTier: Tier { tier }

    private let cache: any EntitlementCacheStore
    private let profileClient: (any ProfileClient)?
    private let storeKitEntitlements: @Sendable () async -> [OwnedEntitlement]
    private let onTierResolved: @MainActor (Tier) -> Void
    private let clock: ClockHighWaterStore?
    private var refreshID = UUID()

    public init(
        cache: any EntitlementCacheStore = KeychainEntitlementCacheStore(),
        profileClient: (any ProfileClient)? = nil,
        storeKitOwnedProductIDs: (@Sendable () async -> Set<String>)? = nil,
        storeKitEntitlements: @escaping @Sendable () async -> [OwnedEntitlement] = {
            await LiveStoreKitGateway().entitledProducts()
        },
        trial _: (any TrialStore)? = nil,
        clock: ClockHighWaterStore? = ClockHighWaterStore(),
        onTierResolved: @escaping @MainActor (Tier) -> Void = { _ in }
    ) {
        self.cache = cache
        self.profileClient = profileClient
        if let storeKitOwnedProductIDs {
            // Compatibility for existing ID-only test gateways. Production always reads expiry.
            self.storeKitEntitlements = {
                await storeKitOwnedProductIDs().map { OwnedEntitlement(productID: $0, expirationDate: nil) }
            }
        } else {
            self.storeKitEntitlements = storeKitEntitlements
        }
        self.clock = clock
        self.onTierResolved = onTierResolved
        let now = clock.map { max(Date(), $0.advance()) } ?? Date()
        self.tier = Self.trustedCache(cache.load(), now: now)?.tier ?? .free
    }

    nonisolated fileprivate static func trustedCache(_ item: CachedEntitlement?, now: Date) -> CachedEntitlement? {
        guard let item else { return nil }
        guard item.expiresAt.map({ $0 > now }) ?? true,
              now.timeIntervalSince(item.lastVerifiedAt) <= maxEntitlementStaleness else { return nil }
        return item
    }

    /// Reconcile independent evidence without lending an old server expiry to a newer subscription.
    @discardableResult
    public func refresh() async -> Tier {
        let id = UUID()
        refreshID = id
        let owned = await storeKitEntitlements()
        guard refreshID == id else { return tier }
        let profile = try? await profileClient?.fetchProfile()
        guard refreshID == id else { return tier }
        let now = clock.map { max(Date(), $0.advance()) } ?? Date()
        let apple = ProductCatalog.resolve(fromOwned: owned, now: now)
        let server = profile?.effectiveTier(now: now)
        let cached = profile == nil ? Self.trustedCache(cache.load(), now: now) : nil
        let resolved: CachedEntitlement
        if apple.tier == .premium || server == .premium {
            let expiry = [apple.expiresAt, server == .premium ? profile?.expiresAtDate : nil]
                .compactMap { $0 }.max()
            resolved = CachedEntitlement(tier: .premium, lastVerifiedAt: now, expiresAt: expiry)
        } else {
            resolved = cached ?? CachedEntitlement(tier: .free, lastVerifiedAt: profile == nil ? .distantPast : now)
        }
        cache.save(resolved)
        tier = resolved.tier
        onTierResolved(tier)
        return tier
    }

    public func updateEmail(_ email: String) async throws {
        guard let profileClient else { throw ProfileError.notAuthenticated }
        try await profileClient.updateEmail(email)
    }

    public func reset() {
        refreshID = UUID()
        CloudAIComposition.clearVerifiedAccess()
        cache.clear()
        tier = .free
        onTierResolved(.free)
    }
}
