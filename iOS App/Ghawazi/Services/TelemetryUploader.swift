// The SEPARATELY-consented uploader for the privacy-respecting `TelemetrySnapshot` (A6, overhaul Phase 5).
//
// `Telemetry` (Services/Telemetry.swift) already tallies the Stage-11 counters locally, opt-in and
// counts-only. This is the upload path its own comment anticipated: when the user has enabled "Share
// anonymous diagnostics" AND is signed in AND a backend is configured, the device POSTs the COUNTS-ONLY
// snapshot to the `telemetry-ingest` edge function so the founder dashboard can observe parsing accuracy,
// crash rate, and confidence quality across the fleet.
//
// PRIVACY: the body is a `TelemetrySnapshot` — twelve non-negative integers, nothing else. The type
// literally cannot carry a message, amount, merchant, account, or date. Sign-in is required (the request
// authorizes as the user via the Keychain JWT), so there is no anonymous install identifier; a local-only
// user uploads nothing until they choose to sign in. The whole thing is gated on the explicit telemetry
// opt-in by the caller (`AppEnvironment.uploadTelemetryIfNeeded`), distinct from sync / cloud-AI consent.
import Foundation

/// The outcome of an upload attempt, distinguishing retry policy (SYS-19). Diagnostics are best-effort,
/// but a signed-in-but-unauthorized user (expired/invalid session → 401/403) must NOT re-POST on every
/// launch: that is not transient, so the caller advances its throttle window rather than hammering the
/// endpoint. Transient failures (5xx / offline / encode) stay retry-next-launch.
public enum TelemetryUploadResult: Sendable {
    /// 2xx acknowledgement — advance the throttle.
    case success
    /// Transient (5xx, offline, no token, encode failure) — retry on the next launch, don't advance.
    case retryable
    /// Client rejection (4xx, e.g. 401/403) — not transient; advance the throttle so we back off.
    case nonRetryable
}

/// The seam the app calls to upload a telemetry snapshot. Injected so `AppEnvironment` can stay decoupled
/// from networking and tests can substitute a fake. `upload` returns `true` only on a 2xx server
/// acknowledgement. Prefer `uploadResult`, which also reports whether a failure is worth retrying (SYS-19);
/// it has a default implementation mapping the boolean `upload` so existing conformers need not change.
public protocol TelemetryUploading: Sendable {
    func upload(_ snapshot: TelemetrySnapshot) async -> Bool
    func uploadResult(_ snapshot: TelemetrySnapshot) async -> TelemetryUploadResult
}

public extension TelemetryUploading {
    /// Default: a boolean-only uploader can't tell a 4xx from a 5xx, so treat any non-2xx as retryable.
    func uploadResult(_ snapshot: TelemetrySnapshot) async -> TelemetryUploadResult {
        await upload(snapshot) ? .success : .retryable
    }
}

/// Uploads the snapshot to the `telemetry-ingest` edge function over `URLSession`, mirroring the
/// `CloudAIClient` conventions (apikey + bearer headers, tight/pinned session, single-shot — a transient
/// failure just means we retry on the next launch). No retry, no backoff: diagnostics are best-effort.
public struct HTTPTelemetryUploader: TelemetryUploading {

    private let config: SupabaseConfig
    private let accessToken: @Sendable () -> String?
    private let consentGranted: @Sendable () -> Bool
    /// SEC-151: true while the decoy (duress) scope is active. Defense-in-depth so a coerced-unlock session
    /// can never POST diagnostics even if a snapshot were hand-built past `Telemetry.snapshotForUpload()`.
    /// Defaults to `{ false }`; `Telemetry.uploadConsentGranted` already returns false under decoy, so the
    /// primary gate is upstream — this is the last-line no-op inside the uploader.
    private let decoyActive: @Sendable () -> Bool
    private let session: URLSession
    /// SEC-147: the on-device "what leaves my phone" ledger. When injected, a successful telemetry upload is
    /// recorded like every other egress kind, so the user's audit trail is complete. Counts-only descriptor;
    /// the snapshot itself is already PII-free integers. `nil` (default) records nothing.
    private let egressLedger: DataEgressLedger?

    /// `session` defaults to a dedicated, tightly-timed session (PERF-27). Inject a TLS-pinned session
    /// (SEC-31) built via `EdgeFunctionSession.make(pinningDelegate:)` for production, as `AppEnvironment`
    /// does, so the bearer JWT can't be read by a trusted-root MITM proxy.
    ///
    /// SEC-143 (defense-in-depth): `consentGranted` is the telemetry opt-in gate evaluated *inside* the
    /// uploader at the last moment before any network I/O. Pass `{ telemetry.uploadConsentGranted }` so a
    /// future caller that forgets to gate — or one that hand-builds a `TelemetrySnapshot` bypassing
    /// `Telemetry.snapshotForUpload()` — still cannot POST diagnostics without live consent. Defaults to
    /// `{ true }` to stay source-compatible with existing call sites that already gate upstream; when the
    /// live consent closure is injected, withdrawing consent immediately blocks the upload here too.
    public init(config: SupabaseConfig,
                accessToken: @escaping @Sendable () -> String?,
                consentGranted: @escaping @Sendable () -> Bool = { true },
                decoyActive: @escaping @Sendable () -> Bool = { false },
                session: URLSession = EdgeFunctionSession.make(),
                egressLedger: DataEgressLedger? = nil) {
        self.config = config
        self.accessToken = accessToken
        self.consentGranted = consentGranted
        self.decoyActive = decoyActive
        self.session = session
        self.egressLedger = egressLedger
    }

    public func upload(_ snapshot: TelemetrySnapshot) async -> Bool {
        await uploadResult(snapshot) == .success
    }

    public func uploadResult(_ snapshot: TelemetrySnapshot) async -> TelemetryUploadResult {
        // SEC-143: consent is checked here, inside the uploader, as defense-in-depth — a caller that skips
        // the opt-in gate can't leak diagnostics. Consent withdrawal is a durable, deliberate user choice,
        // not a transient fault, so treat "no consent" like a client rejection: don't re-attempt every
        // launch. .nonRetryable also lets the caller advance its throttle rather than hammer this path.
        guard consentGranted() else { return .nonRetryable }
        // SEC-151: hard no-op under the decoy (duress) scope. Like consent-off this is a deliberate, durable
        // state (not a transient fault), so back off the throttle rather than re-attempt every launch.
        guard !decoyActive() else { return .nonRetryable }
        // Sign-in required: without a token the request can't authorize, so don't even build it (this also
        // keeps the no-account path completely offline and makes the method testable without a network).
        // Missing token / encode failure are transient (token may arrive next launch), so: retryable.
        guard let token = accessToken() else { return .retryable }
        guard let body = try? JSONEncoder().encode(snapshot) else { return .retryable }

        var request = URLRequest(url: Self.endpoint(config))
        request.httpMethod = "POST"
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        // Transport failure (offline, timeout, TLS) → retry next launch.
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .retryable
        }
        switch http.statusCode {
        case 200..<300:
            // SEC-147: record the completed telemetry upload to the on-device ledger like other egress
            // kinds, at the choke point and only after a 2xx acknowledgement. Counts-only descriptor; the
            // snapshot is already PII-free integers, never a message/amount/merchant.
            egressLedger?.record(
                .telemetryUpload,
                detail: "counts-only diagnostics snapshot",
                destination: "Ghawazi diagnostics"
            )
            return .success
        // SYS-19: 4xx (401/403 auth, 400 malformed) is a client rejection, not transient. Retrying every
        // launch just spams the endpoint for a signed-in-but-unauthorized user, so back off via the caller's
        // throttle. 5xx is a server-side transient → retry next launch.
        case 400..<500: return .nonRetryable
        default: return .retryable
        }
    }

    /// The `${url}/functions/v1/telemetry-ingest` URL under the Supabase gateway (mirrors CloudAIClient).
    static func endpoint(_ config: SupabaseConfig) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/functions/v1/telemetry-ingest") ?? config.url
    }
}
