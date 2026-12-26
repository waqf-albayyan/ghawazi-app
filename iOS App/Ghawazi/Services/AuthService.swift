// Manages optional auth: local-only mode, Apple Sign-In, and email/phone OTP.
import Foundation
import Combine
import Security

/// The user's authentication state.
///
/// Local-first is a hard product rule: a fresh install is fully usable with **no account**, so the
/// default is `.localOnly` and nothing in the app gates on being signed in. Accounts are purely
/// additive — Apple Sign-In and email/phone OTP add the `.signedIn` case (v0.8.2), and signing out
/// always returns here. The user id is a plain `String` (not a typed auth model) so this stays free
/// of any auth SDK and reusable on Android later.
public enum AuthState: Equatable, Sendable {
    /// No account: everything runs on-device, no network required. The fresh-install default.
    case localOnly
    /// Signed in to a server account. `userId` is the backend's stable identifier.
    case signedIn(userId: String)

    public var isSignedIn: Bool {
        if case .signedIn = self { return true }
        return false
    }

    public var userId: String? {
        if case .signedIn(let id) = self { return id }
        return nil
    }
}

/// A signed-in session returned by the auth backend.
///
/// SEC-32: tokens (especially the long-lived `refreshToken`) are secrets and must never land in
/// plaintext UserDefaults or a Codable file (which iCloud/iTunes backups would capture). When a
/// `TokenStore` is injected into `AuthService`, the session is persisted in the **Keychain** with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` — accessible to the background ingestion path
/// after first unlock, but never device-portable — and zeroized on `signOut()`.
public struct AuthSession: Equatable, Sendable, Codable {
    public let userId: String
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date

    public init(userId: String, accessToken: String, refreshToken: String, expiresAt: Date) {
        self.userId = userId
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}

/// Who an OTP is being sent to / verified for.
public enum OTPIdentifier: Equatable, Sendable {
    case email(String)
    case phone(String)   // E.164, e.g. "+96891234567"

    /// Cheap, deterministic shape check (not full validation): email has `x@y.z`; phone is `+`digits.
    public var isWellFormed: Bool {
        switch self {
        case .email(let e):
            let parts = e.split(separator: "@")
            return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".")
        case .phone(let p):
            return p.hasPrefix("+") && p.dropFirst().count >= 6 && p.dropFirst().allSatisfy(\.isNumber)
        }
    }
}

public enum AuthError: Error, Equatable, Sendable {
    /// No backend was injected — sign-in is unavailable (e.g. local-only build, or before config lands).
    case backendNotConfigured
    /// The email/phone failed the shape check before any request was sent.
    case invalidIdentifier
    /// The backend returned a non-success status.
    case server(status: Int, message: String?)
    /// The response could not be decoded into a session.
    case malformedResponse
    /// SEC-33: the Apple sign-in raw nonce was missing/empty, so replay protection cannot hold — the
    /// request is rejected before any network call.
    case missingNonce
    /// E-3: the base URL + path could not be formed into a valid `URL` (malformed `SupabaseConfig`).
    case malformedRequestURL
}

// MARK: - Secure session persistence (SEC-32)

/// SEC-014: the outcome of a `TokenStore` read, distinguishing an **empty** store (no session was
/// ever persisted — a legitimate signed-out state) from an **inaccessible** one (an item likely
/// exists but can't be read right now, e.g. `errSecInteractionNotAllowed` on a cold/background launch
/// while the device is still locked before first unlock). Collapsing both into `nil` (as the legacy
/// `load()` does) makes a transient locked-Keychain read look identical to "signed out", so the caller
/// must be able to tell them apart to fail CLOSED.
public enum TokenLoadResult: Sendable {
    /// A persisted session was read and decoded successfully.
    case session(AuthSession)
    /// No item is stored — the user is genuinely signed out.
    case empty
    /// The item could not be read (locked Keychain / OS error). A session may still exist; the caller
    /// must NOT treat this as signed-out and must not clear the store on this outcome.
    case inaccessible
}

/// Where the signed-in `AuthSession` is persisted at rest, abstracted so `AuthService` stays
/// testable without touching the real Keychain. The concrete `KeychainTokenStore` stores the session
/// in the iOS Keychain (never UserDefaults / a Codable file); the in-memory double is for tests.
///
/// All methods are best-effort and non-throwing: a persistence failure must never break sign-in or
/// trap the user into a stuck state — the in-memory session in `AuthService` remains authoritative
/// for the running process.
public protocol TokenStore: Sendable {
    func load() -> AuthSession?
    func save(_ session: AuthSession)
    func clear()
    /// SEC-014: read that distinguishes "no item" from "inaccessible". Declared here (not only in the
    /// extension) so it is a real customization point with dynamic dispatch — `KeychainTokenStore`'s
    /// override is what runs when the store is held behind the `TokenStore` existential.
    func loadResult() -> TokenLoadResult
}

public extension TokenStore {
    /// SEC-014: default bridges to the legacy `load()` so existing conformers (in-memory/test doubles
    /// that only implement `load()`) keep compiling and behaving unchanged — a nil load reads as
    /// `.empty`. Only `KeychainTokenStore` (which can observe the real OSStatus) overrides this to
    /// surface `.inaccessible`.
    func loadResult() -> TokenLoadResult {
        if let session = load() { return .session(session) }
        return .empty
    }
}

/// In-memory token store for tests/previews (no Keychain side effects).
public final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var session: AuthSession?
    public init(_ initial: AuthSession? = nil) { session = initial }
    public func load() -> AuthSession? { lock.lock(); defer { lock.unlock() }; return session }
    public func save(_ session: AuthSession) { lock.lock(); self.session = session; lock.unlock() }
    public func clear() { lock.lock(); session = nil; lock.unlock() }
}

/// Persists the `AuthSession` in the iOS Keychain (SEC-32).
///
/// - Accessibility is `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: the background
///   `ForwardMessageIntent` ingestion path can read the token after first unlock, but the item is
///   `ThisDeviceOnly` so it is **excluded from device/iCloud backups** and never migrates to another
///   device — the refresh token can't leak through a backup.
/// - The whole session is stored as a single JSON blob under one generic-password item.
/// - SEC-052/SEC-058: the SecItem plumbing (query, data-protection flags, accessibility class) and a
///   testable schema-generation marker now live in the shared `KeychainStore`; this type only
///   encodes/decodes the `AuthSession` JSON and maps read outcomes onto `TokenLoadResult`. The value
///   blob is unchanged (byte-for-byte the same JSON), so a session written by an earlier build reads
///   back unchanged — the generation marker is stored alongside it, in `kSecAttrGeneric`.
public struct KeychainTokenStore: TokenStore {
    private let store: KeychainStore

    public init(service: String = "net.albayyan.ghawazi.auth", account: String = "session") {
        self.store = KeychainStore(service: service, account: account)
    }

    public func load() -> AuthSession? {
        guard case .found(let data, _) = store.read(),
              let session = try? JSONDecoder().decode(AuthSession.self, from: data) else { return nil }
        return session
    }

    /// SEC-014: the fail-CLOSED read. Unlike `load()` (which collapses every non-success status to
    /// `nil`, indistinguishable from "signed out"), this reports the actual OSStatus so a locked
    /// Keychain isn't mistaken for an empty one:
    /// - `errSecSuccess` + decodable → `.session`
    /// - `errSecItemNotFound` → `.empty` (genuinely no persisted session)
    /// - `errSecInteractionNotAllowed` (device locked before first unlock, e.g. a cold/background
    ///   launch) and any other status → `.inaccessible` (the item likely exists but can't be read
    ///   now; the caller must NOT treat this as signed-out and must NOT clear the store).
    /// A present-but-undecodable blob reads as `.empty`, matching `load()`'s corrupt-item contract.
    public func loadResult() -> TokenLoadResult {
        switch store.read() {
        case .found(let data, _):
            guard let session = try? JSONDecoder().decode(AuthSession.self, from: data) else { return .empty }
            return .session(session)
        case .notFound:
            return .empty
        case .inaccessible:
            return .inaccessible
        }
    }

    public func save(_ session: AuthSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        // SEC-058: stamps the current schema generation into `kSecAttrGeneric` alongside the JSON.
        store.write(data)
    }

    public func clear() {
        store.delete()
    }
}

/// The auth backend contract (Supabase GoTrue), abstracted so `AuthService` is testable without a
/// network or an SDK. `GoTrueAuthBackend` is the concrete implementation.
public protocol AuthBackend: Sendable {
    /// Exchange an Apple identity token (+ the raw nonce that was hashed into it) for a session.
    func signInWithApple(idToken: String, rawNonce: String) async throws -> AuthSession
    /// Send a one-time passcode to the email/phone (creating the user if needed).
    func requestOTP(_ identifier: OTPIdentifier) async throws
    /// Verify the passcode and return a session.
    func verifyOTP(_ identifier: OTPIdentifier, token: String) async throws -> AuthSession
    /// Best-effort server-side sign-out (revoke the refresh token).
    func signOut(accessToken: String) async throws
    /// SEC-001: exchange a still-valid refresh token for a fresh access/refresh pair (GoTrue
    /// `grant_type=refresh_token`). The returned session carries a new expiry so the client can keep an
    /// authorized session alive across the ~1h access-token lifetime without re-running OTP/Apple.
    func refresh(refreshToken: String) async throws -> AuthSession
}

public extension AuthBackend {
    /// Default so existing conformers (test doubles that predate SEC-001) keep compiling without a
    /// refresh implementation: a backend that doesn't support refresh signals "no session" by throwing,
    /// which `AuthService.refreshSession()` swallows into a `false` (degrade to offline, never downgrade).
    /// The concrete `GoTrueAuthBackend` overrides this with the real token exchange.
    func refresh(refreshToken: String) async throws -> AuthSession {
        throw AuthError.backendNotConfigured
    }
}

/// SEC-001/SEC-002 — the sync path's minimal view of session refresh, kept as a small protocol so
/// `HTTPSyncClient` depends on a *capability* rather than on `AuthService` directly (and a fake can be
/// supplied under test). `AuthService` is the production conformer.
public protocol AuthSessionRefreshing: Sendable {
    /// SEC-001: the current access token's expiry instant, or nil when not signed in. The sync path reads
    /// this to decide whether to refresh proactively before a request the server would otherwise 401.
    func accessTokenExpiry() async -> Date?
    /// SEC-001/SEC-002: exchange the stored refresh token for a fresh, persisted session. Returns true
    /// only when a fresh bearer is now available; never throws — a failure (offline / no refresh token /
    /// server rejection) returns false so the caller degrades to the offline path, never downgrading the
    /// session.
    @discardableResult
    func refreshSession() async -> Bool
}

/// Owns the authentication state and orchestrates optional sign-in. Starts in **local-only mode**
/// (v0.8.0); the whole app is usable without ever signing in. Sign-in (v0.8.2) is additive and always
/// reversible via `signOut()`.
///
/// `@MainActor ObservableObject` so SwiftUI views observe state changes (mirrors `FeatureFlags`). The
/// network/SDK lives behind the injected `AuthBackend`; with no backend, the app is local-only and
/// sign-in throws `.backendNotConfigured` (the real backend is wired once the server is reachable).
@MainActor
public final class AuthService: ObservableObject, AuthSessionRefreshing {

    /// Current auth state. Read-only to callers; only the service mutates it.
    @Published public private(set) var state: AuthState = .localOnly

    private let backend: AuthBackend?
    /// Secure at-rest persistence for the session (SEC-32). `nil` keeps the legacy in-memory-only
    /// behavior (tests/previews that don't inject one).
    private let tokenStore: TokenStore?
    /// In-memory session for the signed-in user (tokens for authorized server calls / sign-out).
    /// Mirrors `tokenStore` and stays authoritative for the running process.
    private(set) var session: AuthSession?

    /// SEC-014: set when the token store was UNREADABLE at init (a locked Keychain before first
    /// unlock — e.g. a cold/background launch after reboot), so the current `.localOnly` state is an
    /// UNCONFIRMED sign-out, not a real one. While this is true, callers must not treat local-only as
    /// an authoritative sign-out and must never clear the token store on that basis — a session very
    /// likely still exists and becomes readable after first unlock. Call `restorePendingSession()`
    /// once protected data is available to promote back to `.signedIn`.
    public private(set) var sessionRestorePending: Bool = false

    public init(backend: AuthBackend? = nil, tokenStore: TokenStore? = nil) {
        self.backend = backend
        self.tokenStore = tokenStore
        // SEC-32: restore a previously persisted session from the Keychain so a relaunch stays
        // signed in without re-running OTP/Apple, while the secret never touches UserDefaults.
        // SEC-003: re-validate the restored blob at cold launch before trusting it. A corrupt/undecodable
        // blob reads as `.empty` (so a bad item is signed-out, never a crash); here we additionally reject
        // a well-formed-but-unusable session — empty tokens/userId (shape) or one whose access token has
        // already expired — rather than parading it as `.signedIn` and then failing every authed call. A
        // rejected restore drops cleanly to local-only, which stays fully usable offline; the user
        // re-authenticates on demand. Validation is scoped to the restore path only (not `apply`), so a
        // freshly minted session is always accepted.
        // SEC-014: read via `loadResult()` (not `load()`) so a locked Keychain (`.inaccessible`) is NOT
        // mistaken for "signed out". On `.inaccessible` we FAIL CLOSED: stay local-only for now but flag
        // the restore as pending and leave the store untouched, so the session can be recovered after
        // first unlock instead of being silently discarded.
        switch tokenStore?.loadResult() {
        case .session(let restored) where Self.isRestorable(restored):
            self.session = restored
            self.state = .signedIn(userId: restored.userId)
        case .inaccessible:
            self.sessionRestorePending = true
        case .session, .empty, .none:
            break // Genuinely signed out (or a non-restorable item / no store): local-only default.
        }
    }

    /// SEC-003: a restored (cold-launch) session is trustworthy only if it is well-shaped and not yet
    /// expired. Shape guards a partially-written/tampered blob (empty id or tokens); the expiry check
    /// avoids booting into a `.signedIn` state on a token the server will already reject.
    private static func isRestorable(_ session: AuthSession, now: Date = Date()) -> Bool {
        !session.userId.isEmpty
            && !session.accessToken.isEmpty
            && !session.refreshToken.isEmpty
            && session.expiresAt > now
    }

    public var isLocalOnly: Bool { state == .localOnly }
    public var isSignedIn: Bool { state.isSignedIn }
    public var currentUserId: String? { state.userId }
    /// Whether a server backend is wired (INF#96). When false the app is local-only and sign-in can't
    /// run, so the UI should not offer it (distinct from `isLocalOnly`, which is the current session state).
    public var isBackendConfigured: Bool { backend != nil }
    /// The bearer token for authorized requests to the server, or nil in local-only mode.
    ///
    /// SEC-004: this readable accessor is the LEGACY path — it hands out a copy of the secret that a
    /// caller can stash indefinitely. Prefer `withToken(_:)`, which scopes the token to a closure and
    /// never surfaces it as a value. The property is retained only until the remaining consumers
    /// (`SettingsView`, `RootTabView`, `AppEnvironment`, and the injected `() -> String?` service
    /// closures) migrate; it must be removed once nothing reads it. Not `@available(deprecated)` yet so
    /// those out-of-module call sites don't warn before their migration lands.
    public var accessToken: String? { session?.accessToken }

    /// SEC-004: run `body` with the current bearer token handed to it *in scope*, instead of vending the
    /// token through a readable property a caller could copy and retain. Returns `nil` — without ever
    /// invoking `body` — when there is no active session (local-only), so callers degrade to the offline
    /// path exactly as the legacy `accessToken == nil` check did. The token is never returned from, nor
    /// retained past, the call. This is the intended replacement for reading `accessToken`.
    public func withToken<T>(_ body: (String) async throws -> T) async rethrows -> T? {
        guard let token = session?.accessToken else { return nil }
        return try await body(token)
    }

    // MARK: - Sign in

    /// Exchange an Apple identity token for a session (the raw nonce must match the one hashed into it).
    ///
    /// SEC-33: a per-request random nonce is generated by the caller (`SignInView` hashes SHA256(nonce)
    /// into the Apple request) and passed here as `rawNonce`; GoTrue verifies it against the id_token's
    /// `nonce` claim server-side. We reject a missing/empty nonce *before* any network call so a
    /// careless caller (or a fixed/empty nonce) can never defeat replay protection.
    public func signInWithApple(idToken: String, rawNonce: String) async throws {
        let backend = try requireBackend()
        guard !rawNonce.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AuthError.missingNonce
        }
        apply(try await backend.signInWithApple(idToken: idToken, rawNonce: rawNonce))
    }

    /// Send an OTP to the given email/phone. Throws `.invalidIdentifier` before any network call.
    public func requestOTP(_ identifier: OTPIdentifier) async throws {
        let backend = try requireBackend()
        guard identifier.isWellFormed else { throw AuthError.invalidIdentifier }
        try await backend.requestOTP(identifier)
    }

    /// Verify an OTP and become signed-in.
    public func verifyOTP(_ identifier: OTPIdentifier, token: String) async throws {
        let backend = try requireBackend()
        guard identifier.isWellFormed else { throw AuthError.invalidIdentifier }
        apply(try await backend.verifyOTP(identifier, token: token))
    }

    // MARK: - Sign out / local-only

    /// Sign out of the account and return to fully-local use. Best-effort revokes the server session,
    /// then clears local state regardless — sign-out must never fail the user into a stuck state.
    public func signOut() async {
        if let backend, let token = session?.accessToken {
            try? await backend.signOut(accessToken: token)
        }
        session = nil
        sessionRestorePending = false // SEC-014: an explicit sign-out confirms the signed-out state.
        tokenStore?.clear() // SEC-32: zeroize the persisted refresh/access token on sign-out.
        state = .localOnly
    }

    /// Use the app without an account (no network). Onboarding's "Continue without signing in".
    public func continueLocalOnly() {
        session = nil
        sessionRestorePending = false // SEC-014: an explicit local-only choice confirms the state.
        tokenStore?.clear() // SEC-32: drop any persisted token when dropping to local-only.
        state = .localOnly
    }

    /// SEC-014: re-attempt a restore that was deferred at launch because the Keychain was locked
    /// (`sessionRestorePending`). Call this once protected data becomes available — e.g. from
    /// `applicationProtectedDataDidBecomeAvailable`, or on the first foreground after unlock. It is a
    /// no-op unless a restore is pending and the app is still in `.localOnly` (if the user signed in or
    /// explicitly went local-only in the meantime, that newer state wins and the pending flag clears).
    /// Only a well-shaped, unexpired session is promoted to `.signedIn`; a now-readable empty/no store
    /// confirms the sign-out, while a still-locked read keeps the flag set for a later retry.
    @discardableResult
    public func restorePendingSession() -> Bool {
        guard sessionRestorePending, case .localOnly = state else {
            sessionRestorePending = false
            return false
        }
        switch tokenStore?.loadResult() {
        case .session(let restored) where Self.isRestorable(restored):
            session = restored
            state = .signedIn(userId: restored.userId)
            sessionRestorePending = false
            return true
        case .inaccessible:
            return false // Still locked — keep pending so a later call can retry.
        case .session, .empty, .none:
            sessionRestorePending = false // Now readable and empty/non-restorable: confirmed signed out.
            return false
        }
    }

    // MARK: - Session refresh (SEC-001 / SEC-002)

    /// SEC-001: the current access token's expiry instant, or nil when not signed in.
    public func accessTokenExpiry() async -> Date? { session?.expiresAt }

    /// SEC-001/SEC-002: exchange the stored refresh token for a fresh session and persist it.
    ///
    /// Offline-first, never-downgrade: any failure — no backend, no session, an empty refresh token, a
    /// network error, or a server rejection — returns false and leaves the current session untouched, so
    /// a flaky link or a transient 5xx never silently signs the user out. Only a *successful* exchange
    /// installs the new session; `apply` persists it to the Keychain via `tokenStore` exactly like a fresh
    /// sign-in and overwrites the prior token in place (both in memory and in the single Keychain item).
    @discardableResult
    public func refreshSession() async -> Bool {
        guard let backend, let current = session, !current.refreshToken.isEmpty else { return false }
        guard let refreshed = try? await backend.refresh(refreshToken: current.refreshToken),
              !refreshed.accessToken.isEmpty, !refreshed.refreshToken.isEmpty else { return false }
        // If the user signed out / dropped to local-only while the refresh was in flight (this method
        // suspends across the network call), honor that newer local state rather than resurrecting a
        // session the user just discarded.
        guard session != nil else { return false }
        apply(refreshed)
        return true
    }

    // MARK: - Internals

    private func apply(_ session: AuthSession) {
        self.session = session
        sessionRestorePending = false // SEC-014: a fresh/refreshed session supersedes any pending restore.
        tokenStore?.save(session) // SEC-32: persist to Keychain (never UserDefaults / a Codable file).
        state = .signedIn(userId: session.userId)
    }

    private func requireBackend() throws -> AuthBackend {
        guard let backend else { throw AuthError.backendNotConfigured }
        return backend
    }
}

// MARK: - Concrete GoTrue backend (Supabase), dependency-free

/// Connection details for the Supabase gateway. `url` is the Kong base (auth routes live under
/// `/auth/v1`); `anonKey` is the publishable key sent as the `apikey` header.
public struct SupabaseConfig: Equatable, Sendable {
    public let url: URL
    public let anonKey: String

    public init(url: URL, anonKey: String) {
        self.url = url
        self.anonKey = anonKey
    }

    /// Ghawazi 2.0 never constructs a hosted client, even with an older Info.plist.
    /// Explicit configurations remain available to isolated compatibility tests.
    public static func live(bundle _: Bundle = .main) -> SupabaseConfig? { nil }

    /// Pure parser (testable without a bundle): a config only when both values are present, non-empty,
    /// not a placeholder, and the host forms a valid https URL.
    static func from(host: String?, anonKey: String?) -> SupabaseConfig? {
        let dnsName = #"^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$"#
        guard let host = ForkConfiguration.configuredValue(host), host.utf8.count <= 253,
              host.range(of: dnsName, options: .regularExpression) != nil,
              let anonKey = ForkConfiguration.configuredValue(anonKey),
              !anonKey.contains(where: \.isWhitespace) else { return nil }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host.lowercased()
        guard let url = origin.url else { return nil }
        return SupabaseConfig(url: url, anonKey: anonKey)
    }
}

/// Talks to Supabase GoTrue over `URLSession` — no SDK. Request construction is factored into
/// `GoTrueRequest` (pure, unit-testable); this type only performs the calls and decodes responses.
///
/// SEC-31: the default session is `EdgeFunctionSession.make(...)` — a dedicated session with a tight
/// request timeout and an optional TLS SPKI pinning delegate — rather than `URLSession.shared`, so the
/// bearer JWT can't be read by a trusted-root MITM proxy on the auth call. Pass `pinningDelegate`
/// (shared with `HTTPSyncClient`/`CloudAIClient`) to enable pinning; an empty pin set is system-default
/// trust, so this never bricks before pins are published.
public struct GoTrueAuthBackend: AuthBackend {
    private let config: SupabaseConfig
    private let session: URLSession

    public init(config: SupabaseConfig, session: URLSession) {
        self.config = config
        self.session = session
    }

    /// Convenience: build the dedicated pinned/tight session for this backend (SEC-31).
    public init(config: SupabaseConfig, pinningDelegate: PinnedSessionDelegate? = nil) {
        self.init(config: config, session: EdgeFunctionSession.make(pinningDelegate: pinningDelegate))
    }

    public func signInWithApple(idToken: String, rawNonce: String) async throws -> AuthSession {
        // SEC-33: defense-in-depth — never send an empty nonce to GoTrue.
        guard !rawNonce.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AuthError.missingNonce
        }
        return try await sessionResult(for: GoTrueRequest.appleIdToken(config, idToken: idToken, rawNonce: rawNonce))
    }

    public func requestOTP(_ identifier: OTPIdentifier) async throws {
        _ = try await send(GoTrueRequest.otp(config, identifier: identifier))
    }

    public func verifyOTP(_ identifier: OTPIdentifier, token: String) async throws -> AuthSession {
        try await sessionResult(for: GoTrueRequest.verify(config, identifier: identifier, token: token))
    }

    public func signOut(accessToken: String) async throws {
        _ = try await send(GoTrueRequest.logout(config, accessToken: accessToken))
    }

    public func refresh(refreshToken: String) async throws -> AuthSession {
        // Defense-in-depth: never spend a round-trip on an empty refresh token.
        guard !refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AuthError.malformedResponse
        }
        // GoTrue's refresh_token grant returns the same token/verify JSON shape, so the existing decoder
        // reconstructs the session (with a fresh expiry) unchanged. A rejected/expired refresh token maps
        // to `AuthError.server` via `send`, which the caller swallows into a degrade-to-offline `false`.
        return try await sessionResult(for: GoTrueRequest.refresh(config, refreshToken: refreshToken))
    }

    // MARK: helpers

    private func sessionResult(for request: URLRequest) async throws -> AuthSession {
        let data = try await send(request)
        guard let session = GoTrueTokenResponse.decode(data) else { throw AuthError.malformedResponse }
        return session
    }

    /// Perform a request, mapping non-2xx to `AuthError.server`. Returns the body for decoding.
    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AuthError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw AuthError.server(status: http.statusCode, message: GoTrueTokenResponse.errorMessage(data))
        }
        return data
    }
}

/// Pure builders for the GoTrue endpoints the app uses. Kept separate so URLs/headers/bodies are
/// unit-testable without a network.
public enum GoTrueRequest {

    public static func appleIdToken(_ config: SupabaseConfig, idToken: String, rawNonce: String) throws -> URLRequest {
        try post(config, path: "/auth/v1/token", query: [URLQueryItem(name: "grant_type", value: "id_token")],
             jsonBody: ["provider": "apple", "id_token": idToken, "nonce": rawNonce])
    }

    public static func otp(_ config: SupabaseConfig, identifier: OTPIdentifier) throws -> URLRequest {
        var json: [String: Any] = ["create_user": true]
        switch identifier {
        case .email(let e): json["email"] = e
        case .phone(let p): json["phone"] = p
        }
        return try post(config, path: "/auth/v1/otp", query: [], jsonBody: json)
    }

    public static func verify(_ config: SupabaseConfig, identifier: OTPIdentifier, token: String) throws -> URLRequest {
        var json: [String: Any] = ["token": token]
        switch identifier {
        case .email(let e): json["type"] = "email"; json["email"] = e
        case .phone(let p): json["type"] = "sms";   json["phone"] = p
        }
        return try post(config, path: "/auth/v1/verify", query: [], jsonBody: json)
    }

    public static func refresh(_ config: SupabaseConfig, refreshToken: String) throws -> URLRequest {
        try post(config, path: "/auth/v1/token", query: [URLQueryItem(name: "grant_type", value: "refresh_token")],
             jsonBody: ["refresh_token": refreshToken])
    }

    public static func logout(_ config: SupabaseConfig, accessToken: String) throws -> URLRequest {
        var req = try post(config, path: "/auth/v1/logout", query: [], jsonBody: [:])
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return req
    }

    // MARK: base

    /// E-3: was `URL(string: base + path)!` — a malformed `base + path` (e.g. an unexpected host from a
    /// misconfigured `SupabaseConfig`) would force-unwrap-crash the whole auth path instead of failing an
    /// individual request. Throws `AuthError.malformedRequestURL` instead so a bad config surfaces as a
    /// catchable auth error.
    private static func post(_ config: SupabaseConfig, path: String, query: [URLQueryItem], jsonBody: [String: Any]) throws -> URLRequest {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        var components = URLComponents(string: base + path)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url ?? URL(string: base + path) else {
            throw AuthError.malformedRequestURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        // SH-058: defense-in-depth on every server request. Auth/token responses are secrets and must
        // never be served from (or written to) any HTTP cache — including a proxy that mis-handles the
        // ephemeral session — so force a fresh network load. Cookies are disabled so no proxy-/MITM-
        // injected Set-Cookie is stored and re-attached (with the bearer JWT) on a subsequent call.
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.httpShouldHandleCookies = false
        req.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: jsonBody)
        return req
    }
}

/// Decodes GoTrue's token/verify response into an `AuthSession`.
struct GoTrueTokenResponse: Decodable {
    let access_token: String
    let refresh_token: String
    let expires_in: Int
    let user: User
    struct User: Decodable { let id: String }

    static func decode(_ data: Data, now: Date = Date()) -> AuthSession? {
        guard let r = try? JSONDecoder().decode(GoTrueTokenResponse.self, from: data) else { return nil }
        return AuthSession(
            userId: r.user.id,
            accessToken: r.access_token,
            refreshToken: r.refresh_token,
            expiresAt: now.addingTimeInterval(TimeInterval(r.expires_in))
        )
    }

    /// Pull a human-readable error from a GoTrue error body (`msg`/`error_description`/`error`).
    static func errorMessage(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (obj["msg"] ?? obj["error_description"] ?? obj["error"] ?? obj["message"]) as? String
    }
}
