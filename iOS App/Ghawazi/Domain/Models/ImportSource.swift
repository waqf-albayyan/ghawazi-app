// Describes where a transaction came from (Shortcuts SMS, manual, CSV, email, or statement).
import Foundation

/// The intake path that produced a transaction or parse result.
///
/// String raw values are fixed — changing them breaks persisted data.
/// `shortcutsSMS` is the canonical iPhone automation path (Shortcuts forwarding).
public enum ImportSource: String, Codable, Hashable, Sendable, CaseIterable {
    case shortcutsSMS = "shortcutsSMS"
    case manual       = "manual"
    case csv          = "csv"
    case email        = "email"
    case statement    = "statement"
    /// On-device receipt photo/scan OCR (premium, offline — Apple Vision). Additive: a new raw value, so
    /// older persisted rows/backups are unaffected and still decode.
    case receiptScan  = "receiptScan"
}
