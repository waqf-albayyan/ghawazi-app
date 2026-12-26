// What-leaves-my-phone ledger (Task 107): an append-only on-device record of every time data left
// the device — so the user can audit Ghawazi's privacy posture in plain language.
//
// PRIVACY POSTURE (matches PROJECT_DESCRIPTION's trust pillar)
//  • The ledger itself NEVER leaves the device and never holds the transmitted payload — only a
//    category, a coarse direction, an optional non-sensitive detail string (e.g. "merchant name",
//    "1 account row"), and a timestamp. It can describe egress without re-leaking it.
//  • Offline-first: it is a local UserDefaults-backed log, no network of its own.
//  • Deterministic: every egress path in the app calls `DataEgressLedger.record` at its choke point,
//    so the ledger is the single honest answer to "what has left my phone?".
import Foundation

/// The kind of data that left (or could leave) the device. Stable raw values — persisted.
public enum DataEgressKind: String, Codable, CaseIterable, Hashable, Sendable {
    /// Raw bank message text sent to Cloud AI for parsing (only when Cloud AI consent is ON).
    case cloudAIMessage
    /// Merchant name + amount sent to Cloud AI for categorization.
    case cloudAICategorization
    /// AI-3: a repeated Cloud AI extraction request matched the on-device dedup/LRU cache, so NOTHING
    /// was sent to the network this time — recorded as *avoided* egress so "what leaves my phone"
    /// doesn't lie by omission about a request that never actually went out.
    case cloudAICacheHit
    /// A merchant name sent to the Maps place-category proxy (Smart merchant lookup).
    case mapsLookup
    /// Anonymized, PII-free parsing templates shared to improve the deterministic parser.
    case trainingShare
    /// Counts-only telemetry snapshot uploaded (opt-in).
    case telemetryUpload
    /// The full data set synced to the user's own server account (premium cloud sync).
    case cloudSync
    /// Account identifier / email written to the server profile.
    case profileUpdate
    /// A file the user themselves exported via the share sheet / Files app.
    case userExport

    /// Localization key suffix for the human-readable label (resolved by the UI via `String(localized:)`).
    public var localizationKey: String { "egress.kind.\(rawValue)" }
}

/// One entry in the egress ledger. Append-only and PII-free by construction: `detail` is a short,
/// non-sensitive descriptor (never the transmitted value itself).
public struct DataEgressEvent: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let kind: DataEgressKind
    /// When it left the device.
    public let date: Date
    /// A short, non-sensitive descriptor of WHAT left — e.g. "1 message", "merchant name + amount".
    /// Never the actual transmitted content. Optional; nil when the kind alone is self-describing.
    public let detail: String?
    /// Where it went, in plain language (e.g. "Ghawazi AI server", "Ghawazi sync"). Non-sensitive.
    public let destination: String?

    public init(
        id: UUID = UUID(),
        kind: DataEgressKind,
        date: Date = Date(),
        detail: String? = nil,
        destination: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.date = date
        self.detail = detail
        self.destination = destination
    }
}
