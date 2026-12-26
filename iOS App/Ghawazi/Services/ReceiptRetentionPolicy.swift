// S14-6 — how long scanned receipt images are kept on the device before automatic deletion.
//
// Pure value type, no I/O — the `ReceiptImageStore` purge sweep reads `maxAge` and deletes accordingly.
// Mirrors the 90-day raw-message retention window (DriftCapture) as the default. Receipt images are
// ALWAYS stored locally (or, when opted in, the user's own iCloud) — never on Ghawazi's server — so this
// policy governs on-device lifetime only.
import Foundation

/// User-chosen retention window for receipt images. `@AppStorage`-backed in Settings.
public enum ReceiptRetentionPolicy: String, CaseIterable, Codable, Sendable {
    /// Delete on the next purge sweep after the capture/review session ends (effectively "don't keep").
    case immediately
    case sevenDays
    case thirtyDays
    case ninetyDays
    case oneYear
    /// Keep until the user deletes the transaction or clears receipts manually.
    case indefinitely

    /// UserDefaults key for the persisted preference.
    public static let storageKey = "ghawazi.privacy.receiptRetention"

    /// Default window: 90 days, matching the raw-message retention posture.
    public static let defaultPolicy: ReceiptRetentionPolicy = .ninetyDays

    /// Maximum age a receipt file may reach before it is purged. `nil` means keep forever; `0` means
    /// purge on the next sweep (the `immediately` case).
    public var maxAge: TimeInterval? {
        switch self {
        case .immediately:  return 0
        case .sevenDays:    return 7 * 86_400
        case .thirtyDays:   return 30 * 86_400
        case .ninetyDays:   return 90 * 86_400
        case .oneYear:      return 365 * 86_400
        case .indefinitely: return nil
        }
    }

    /// Whether a file of the given age (seconds since it was written) is past this policy's window.
    /// `indefinitely` never expires; `immediately` (maxAge 0) expires anything on the next sweep.
    public func isExpired(age: TimeInterval) -> Bool {
        guard let maxAge else { return false }
        return age >= maxAge
    }

    /// English title for the Settings picker.
    public var displayNameEn: String {
        switch self {
        case .immediately:  return "Don't keep"
        case .sevenDays:    return "After 7 days"
        case .thirtyDays:   return "After 30 days"
        case .ninetyDays:   return "After 90 days"
        case .oneYear:      return "After 1 year"
        case .indefinitely: return "Keep forever"
        }
    }

    /// Arabic title — Arabic is first-class.
    public var displayNameAr: String {
        switch self {
        case .immediately:  return "عدم الاحتفاظ"
        case .sevenDays:    return "بعد ٧ أيام"
        case .thirtyDays:   return "بعد ٣٠ يومًا"
        case .ninetyDays:   return "بعد ٩٠ يومًا"
        case .oneYear:      return "بعد سنة"
        case .indefinitely: return "الاحتفاظ دائمًا"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }

    /// Read the persisted policy without a live SwiftUI instance — for the background purge sweep.
    /// Defaults to `.ninetyDays` when unset or corrupt.
    public static func current(defaults: UserDefaults = .standard) -> ReceiptRetentionPolicy {
        guard let raw = defaults.string(forKey: storageKey),
              let policy = ReceiptRetentionPolicy(rawValue: raw) else { return defaultPolicy }
        return policy
    }
}
