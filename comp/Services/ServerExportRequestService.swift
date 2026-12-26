// [comp pilot] merge target: iOS App/Ghawazi/Services/ServerExportRequestService.swift — implemented
//
// Feature #11 — the OPTIONAL second export mode: a SERVER-generated export the user requests and
// receives by email when it's ready. This is the ASYNC alternative to the default, instant, on-device
// `LocalDataExportService` (which stays the offline default and is never replaced by this).
//
// This file is the pure contract + a compile-safe stub. It has ZERO Apple-UI dependencies and no live
// network code yet: the concrete transport is a merge step that wires it to the Supabase `export-request`
// edge function. Until wired, the live impl throws `.notConfigured`, so nothing silently fails and the
// on-device path keeps working regardless.
//
// Money is not formatted here (no `Money` involved); the request only carries a scope (date range + which
// transaction types) and the delivery email. The heavy artifact is built server-side and emailed as a
// secure link — the raw bank-message text never leaves the device through this path.
import Foundation

// MARK: - Request scope

/// The date window an export should cover. Both bounds are optional: a `nil` `start` means "from the
/// beginning of the user's history" and a `nil` `end` means "up to now". `allTime` is both-nil.
public struct ExportDateRange: Equatable, Sendable {
    /// Inclusive lower bound, or `nil` for "no lower bound".
    public var start: Date?
    /// Inclusive upper bound, or `nil` for "up to now".
    public var end: Date?

    public init(start: Date? = nil, end: Date? = nil) {
        self.start = start
        self.end = end
    }

    /// The whole history — no bounds.
    public static let allTime = ExportDateRange()

    /// `true` when neither bound is set (the full history).
    public var isAllTime: Bool { start == nil && end == nil }
}

/// Everything the server needs to build and deliver an export. Value type, `Sendable`, no UI.
public struct ExportRequestOptions: Equatable, Sendable {
    /// The time window to include.
    public var dateRange: ExportDateRange
    /// Include debit (spending) transactions.
    public var includeExpenses: Bool
    /// Include credit (income) transactions.
    public var includeIncomes: Bool
    /// Include recurring subscriptions / bills.
    public var includeSubscriptions: Bool
    /// Address the ready-export link is emailed to (server delivery). For the on-device path this is
    /// unused — that export writes a local file and needs no address.
    public var deliveryEmail: String

    public init(
        dateRange: ExportDateRange = .allTime,
        includeExpenses: Bool = true,
        includeIncomes: Bool = true,
        includeSubscriptions: Bool = true,
        deliveryEmail: String = ""
    ) {
        self.dateRange = dateRange
        self.includeExpenses = includeExpenses
        self.includeIncomes = includeIncomes
        self.includeSubscriptions = includeSubscriptions
        self.deliveryEmail = deliveryEmail
    }

    /// `true` when at least one transaction type is selected — an export with nothing selected is empty.
    public var hasSelectedType: Bool {
        includeExpenses || includeIncomes || includeSubscriptions
    }

    /// `deliveryEmail` trimmed of surrounding whitespace/newlines.
    public var sanitizedEmail: String {
        deliveryEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validate the request for the SERVER path (which always emails a result): at least one type and a
    /// non-empty delivery address. Throws `ServerExportRequestError.invalidOptions` otherwise. The
    /// on-device path reuses these same options but does NOT require an email, so it must not call this.
    public func validatedForServer() throws {
        guard hasSelectedType, !sanitizedEmail.isEmpty else {
            throw ServerExportRequestError.invalidOptions
        }
    }
}

// MARK: - Receipt

/// Proof that a server export was accepted for processing. The user is emailed the actual file/link
/// later; this is just the acknowledgement (so the UI can show a reference and a "we'll email you" note).
public struct ExportRequestReceipt: Equatable, Sendable, Identifiable {
    /// Server-assigned request identifier (shown to the user as a support reference).
    public let id: String
    /// When the server accepted the request.
    public let submittedAt: Date

    public init(id: String, submittedAt: Date) {
        self.id = id
        self.submittedAt = submittedAt
    }
}

// MARK: - Errors

public enum ServerExportRequestError: Error, Equatable, Sendable {
    /// No live transport is wired yet (the default stub), or the backend is unconfigured (local-only
    /// build). Callers should keep offering the on-device export, which needs no server.
    case notConfigured
    /// The caller isn't signed in — a server export needs an account (delivery + server-side scoping).
    case notAuthenticated
    /// The request scope is empty/invalid (no type selected, or no delivery email).
    case invalidOptions
    /// The edge function returned a non-2xx status.
    case server(status: Int)
    /// The response wasn't the expected shape.
    case malformedResponse
}

// MARK: - Contract

/// The one async entry point: submit a scoped export request and get back a receipt. The default,
/// instant on-device export uses `LocalDataExportService` instead and does NOT go through this.
public protocol ServerExportRequesting: Sendable {
    func requestExport(_ options: ExportRequestOptions) async throws -> ExportRequestReceipt
}

// MARK: - Live impl (compile-safe stub)

/// The production `ServerExportRequesting`. Kept fully isolated: the actual HTTP call to the Supabase
/// `export-request` edge function is injected as `submit`, so this file has no dependency on
/// `SupabaseConfig`/`URLSession` and compiles on its own. Until a transport is injected, every request
/// throws `.notConfigured` — the on-device export stays the working default.
///
/// merge-dep: at merge, build `submit` exactly like `HTTPAccountDeletionClient`/`HTTPProfileClient`:
///   • Endpoint: `${SupabaseConfig.url}/functions/v1/export-request` (POST).
///   • Headers: `apikey: config.anonKey`, `Authorization: Bearer <AuthService.accessToken>`.
///   • Session: `EdgeFunctionSession.make()` (pinned/ephemeral — the JWT must not ride `URLSession.shared`).
///   • Body: JSON of `ExportRequestOptions` (ISO-8601 dates, the three include flags, deliveryEmail).
///   • Server side: create a NEW edge function `server/supabase/functions/export-request` that enqueues
///     the job (RLS-scoped to the caller), returns `{ "id": "<request-id>", "submittedAt": "<iso8601>" }`,
///     and — when the artifact is built — emails the user a secure, expiring download link. The raw
///     export is generated server-side from the user's own synced rows; no plaintext bank message is
///     sent up by this request.
public struct LiveServerExportRequestService: ServerExportRequesting {
    /// Injected transport. `nil` = not wired yet → `.notConfigured`.
    private let submit: (@Sendable (ExportRequestOptions) async throws -> ExportRequestReceipt)?
    /// D-09 — the on-device "what leaves my phone" ledger. When injected, a successfully-submitted export
    /// request (which carries `deliveryEmail` and the requested scope to Ghawazi's server) is recorded at
    /// this choke point, mirroring how `AIClient`/`SyncService` record their own egress. `nil` (default)
    /// records nothing, matching every other optional-ledger call site in the app.
    private let egressLedger: DataEgressLedger?

    public init(
        submit: (@Sendable (ExportRequestOptions) async throws -> ExportRequestReceipt)? = nil,
        egressLedger: DataEgressLedger? = nil
    ) {
        self.submit = submit
        self.egressLedger = egressLedger
    }

    public func requestExport(_ options: ExportRequestOptions) async throws -> ExportRequestReceipt {
        try options.validatedForServer()
        guard let submit else { throw ServerExportRequestError.notConfigured }
        let receipt = try await submit(options)
        // D-09 — record only AFTER the server accepted the request, matching the "did it actually leave"
        // posture of the other egress choke points. No dedicated `DataEgressKind` case exists yet for a
        // server export request (comp/ does not own `Domain/Models/DataEgressEvent.swift` to add one);
        // `.userExport` is the closest existing bucket — a user-initiated data export — disambiguated with
        // an explicit `detail`/`destination` so the ledger reads honestly rather than silently as a share.
        egressLedger?.record(
            .userExport,
            detail: "Server export request (\(options.dateRange.isAllTime ? "all time" : "date range"))",
            destination: "Ghawazi server"
        )
        return receipt
    }
}
