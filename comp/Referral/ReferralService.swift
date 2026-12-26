// [comp pilot] merge target: iOS App/Ghawazi/Services/ReferralService.swift — scaffold
//
// Feature #2 — referral / invite-code loop. This is the CLIENT contract + a network scaffold; the
// loop is backend-owned (a `referral` table + a `referral` edge function — see integration_notes).
// Until that backend is deployed the live service is intentionally inert: `backendReady` defaults to
// false and both methods throw `.notConfigured`, so the app stays local-first and nothing on-screen
// breaks before the server lands (mirrors how `SupabaseConfig.live()` keeps the app local-only until a
// real project is filled in).
//
// The request plumbing mirrors `EmailInboxService` exactly (bearer JWT + apikey, no cache, no cookies,
// tight per-request timeout, pinned/ephemeral session) so flipping `backendReady` to true is the whole
// wiring step once the edge function is live. No AI, no persistence, no Apple-UI — trivially testable
// and portable to Android.
import Foundation

/// A user's referral standing: their own shareable `code`, how many redemptions it has earned
/// (`redeemedCount`), and the `cap` beyond which further redemptions stop counting toward their reward.
/// Pure value type — the UI reads it directly; all counts are server-authoritative.
public struct ReferralStatus: Equatable, Sendable, Codable {
    /// The caller's own invite code (e.g. "GH-7F3K"). Shareable; never a secret.
    public let code: String
    /// How many people have redeemed this code so far (server-counted).
    public let redeemedCount: Int
    /// The maximum redemptions that count toward the reward. `redeemedCount` may be clamped to this
    /// by the server; the UI shows progress as `redeemedCount / cap`.
    public let cap: Int

    public init(code: String, redeemedCount: Int, cap: Int) {
        self.code = code
        self.redeemedCount = redeemedCount
        self.cap = cap
    }

    /// Redemptions still available before the cap is reached (never negative).
    public var remaining: Int { max(0, cap - redeemedCount) }
    /// True once the reward cap has been met.
    public var isCapReached: Bool { cap > 0 && redeemedCount >= cap }
    /// Progress toward the cap, clamped to 0…1 for a progress bar. `0` when `cap <= 0`.
    public var progress: Double {
        guard cap > 0 else { return 0 }
        return min(1, max(0, Double(redeemedCount) / Double(cap)))
    }
}

public enum ReferralError: Error, Equatable, Sendable {
    /// The referral backend (table + `referral` edge function) isn't wired yet — the default in every
    /// build until the migration + function are deployed and `backendReady` is flipped on.
    case notConfigured
    /// No signed-in session, so there is no user to attribute a code/redemption to.
    case notAuthenticated
    /// The code entered to `redeem` is empty/malformed before any request is sent.
    case invalidCode
    /// A caller cannot redeem their own code, or has already redeemed one.
    case ineligible
    /// The redemption was rejected because the referrer's cap is already met.
    case capReached
    /// The backend returned a non-success status.
    case server(status: Int, message: String?)
    /// The response could not be decoded into a `ReferralStatus`.
    case malformedResponse
}

/// The referral client contract. Kept as a small protocol so the UI and previews can bind a fake
/// (`StubReferralService`) with no network, and the live implementation stays swappable.
public protocol ReferralServing: Sendable {
    /// Fetch (or lazily mint, server-side) the caller's own invite code and its current redemption count.
    func myCode() async throws -> ReferralStatus
    /// Redeem someone else's invite `code`. Returns the caller's *own* updated status afterward so the
    /// card can refresh in one round-trip. Throws `.ineligible` / `.capReached` on a rejected redemption.
    @discardableResult
    func redeem(_ code: String) async throws -> ReferralStatus
}

// MARK: - In-memory stub (previews / tests / pre-backend UI)

/// A no-network conformer for SwiftUI previews and unit tests. Returns a fixed status and simulates a
/// redemption by incrementing the count locally. Never touches the server.
///
/// An `actor` (not a lock-guarded class): its serialized isolation makes the mutable `status` safe under
/// concurrency with no manual locking — which is also Swift-6 clean (NSLock.lock/unlock are unavailable
/// from async contexts).
public actor StubReferralService: ReferralServing {
    private var status: ReferralStatus

    public init(_ initial: ReferralStatus = ReferralStatus(code: "GH-7F3K", redeemedCount: 2, cap: 10)) {
        self.status = initial
    }

    public func myCode() async throws -> ReferralStatus { status }

    @discardableResult
    public func redeem(_ code: String) async throws -> ReferralStatus {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ReferralError.invalidCode }
        guard !trimmed.caseInsensitiveEquals(status.code) else { throw ReferralError.ineligible }
        status = ReferralStatus(code: status.code, redeemedCount: status.redeemedCount + 1, cap: status.cap)
        return status
    }
}

private extension String {
    func caseInsensitiveEquals(_ other: String) -> Bool { caseInsensitiveCompare(other) == .orderedSame }
}

// MARK: - Live service (scaffold — inert until `backendReady`)

/// Talks to the `referral` edge function over `URLSession` — no SDK — the same shape as
/// `EmailInboxService`. Currently a **scaffold**: with `backendReady == false` (the default) every call
/// throws `.notConfigured` before any network I/O, so shipping this before the backend exists is safe.
///
/// merge-dep: `SupabaseConfig` and `EdgeFunctionSession` are app-module types (see `AuthService.swift` /
///            `EmailInboxService.swift`). They live in the same target on merge; referenced here rather
///            than re-declared.
/// merge-dep: needs a `referral` Postgres table (referrer_id, code UNIQUE, redeemed_count, cap, RLS
///            scoped to the owner) and a `referral` edge function exposing `{action:"code"}` and
///            `{action:"redeem", code}`. See integration_notes for the migration + function outline.
public final class LiveReferralService: ReferralServing, @unchecked Sendable {
    /// SEC-116-style hard cap on the response body before decode (a referral status is a few hundred
    /// bytes; anything near this is hostile).
    static let maxResponseBytes = 64 * 1024

    private let config: SupabaseConfig
    private let accessToken: @Sendable () -> String?
    private let session: URLSession
    /// Master switch. Stays `false` until the `referral` table + edge function are deployed; while false
    /// the service is inert and throws `.notConfigured`. Flip to `true` at the wiring step — that is the
    /// entire enablement change on the client side.
    private let backendReady: Bool
    /// D-09 — the on-device "what leaves my phone" ledger. When injected, every successful referral
    /// network round-trip (checking/minting the caller's own code, or redeeming someone else's) is
    /// recorded, mirroring how `AIClient`/`SyncService` record their own egress. `nil` (default) records
    /// nothing.
    private let egressLedger: DataEgressLedger?

    public init(
        config: SupabaseConfig,
        accessToken: @escaping @Sendable () -> String?,
        // Default to the pinned/ephemeral edge session (never `URLSession.shared`), matching
        // EmailInboxService — the call carries the bearer JWT.
        session: URLSession = EdgeFunctionSession.make(),
        backendReady: Bool = false,
        egressLedger: DataEgressLedger? = nil
    ) {
        self.config = config
        self.accessToken = accessToken
        self.session = session
        self.backendReady = backendReady
        self.egressLedger = egressLedger
    }

    public func myCode() async throws -> ReferralStatus {
        try await call(body: ["action": "code"])
    }

    @discardableResult
    public func redeem(_ code: String) async throws -> ReferralStatus {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ReferralError.invalidCode }
        return try await call(body: ["action": "redeem", "code": trimmed])
    }

    // MARK: - Networking (mirrors EmailInboxService.confirmConsumed)

    private func call(body: [String: String]) async throws -> ReferralStatus {
        guard backendReady else { throw ReferralError.notConfigured }
        guard let token = accessToken() else { throw ReferralError.notAuthenticated }

        var request = URLRequest(url: Self.endpoint(config, "referral"))
        request.httpMethod = "POST"
        // SH-058 posture: never cache a per-user server read, never carry cookies.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = EdgeFunctionSession.requestTimeout
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(body)

        let data: Data, response: URLResponse
        (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ReferralError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.mapError(status: http.statusCode, data: data)
        }
        guard data.count <= Self.maxResponseBytes,
              let wire = try? JSONDecoder().decode(ReferralStatusWire.self, from: data) else {
            throw ReferralError.malformedResponse
        }
        // D-09 — record only after a successful round-trip. No dedicated `DataEgressKind` case exists yet
        // for a referral check/redemption (comp/ does not own `Domain/Models/DataEgressEvent.swift` to add
        // one); `.profileUpdate` is the closest existing bucket — a small, non-financial, account-scoped
        // server call — disambiguated with an explicit `detail` so the ledger reads honestly.
        let action = body["action"] ?? "referral"
        egressLedger?.record(.profileUpdate, detail: "Referral \(action) check", destination: "Ghawazi server")
        return wire.toStatus()
    }

    /// Map a non-2xx edge response onto a typed error. 409 is the natural "can't redeem" code (own
    /// code / already redeemed / cap met); the body may carry a `reason` to disambiguate.
    private static func mapError(status: Int, data: Data) -> ReferralError {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let message = (obj?["error"] ?? obj?["message"] ?? obj?["msg"]) as? String
        if status == 409 {
            // OPT-162: the edge function returns the conflict reason under the "error" key, not "reason".
            // Read both so this works before AND after the server redeploy, and match the RPC's actual
            // literals (invalid_code / self_referral / already_redeemed / cap_reached).
            let reason = (obj?["reason"] as? String) ?? message
            switch reason {
            case "cap_reached", "cap": return .capReached
            default: return .ineligible   // self_referral / already_redeemed / invalid_code / legacy strings
            }
        }
        return .server(status: status, message: message)
    }

    // merge-dep: identical to `EmailInboxService.endpoint(_:_:)`; inlined to keep this file self-contained.
    static func endpoint(_ config: SupabaseConfig, _ function: String) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/functions/v1/" + function) ?? config.url
    }
}

/// The `referral` edge function's JSON shape (snake_case), decoded into the domain `ReferralStatus`.
private struct ReferralStatusWire: Decodable {
    let code: String
    let redeemed_count: Int
    let cap: Int
    func toStatus() -> ReferralStatus {
        ReferralStatus(code: code, redeemedCount: redeemed_count, cap: cap)
    }
}
