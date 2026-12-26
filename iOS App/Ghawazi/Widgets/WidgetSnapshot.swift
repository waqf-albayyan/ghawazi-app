// FB1-60 — the tiny, offline snapshot the app writes for the Home-Screen widgets to read.
//
// Shared by BOTH the app and the widget extension (via the App Group). Deliberately primitive-only
// (no app domain types like Money/Tier/Currency) so the widget target needs nothing from the app target
// but these two files — keeping the extension's compile surface minimal. The widget renders entirely
// from this; it never reads SwiftData or calls StoreKit.
import Foundation

/// One per-currency amount, pre-resolved to primitives the widget can format without `Money`.
public struct WidgetMoney: Codable, Hashable, Sendable {
    public let amountMinor: Int64
    public let currencyCode: String
    public let scale: Int

    /// PERF-281 — `10^scale`, computed once at init (scale is immutable) so `display()` never
    /// re-derives the divisor per call. Not `Codable`-persisted: reconstructed by every initializer.
    private let divisor: UInt64

    public init(amountMinor: Int64, currencyCode: String, scale: Int) {
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        let clamped = WidgetMoney.clampScale(scale)
        self.scale = clamped
        self.divisor = WidgetMoney.divisor(for: clamped)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.amountMinor = try container.decode(Int64.self, forKey: .amountMinor)
        self.currencyCode = try container.decode(String.self, forKey: .currencyCode)
        let clamped = WidgetMoney.clampScale(try container.decode(Int.self, forKey: .scale))
        self.scale = clamped
        self.divisor = WidgetMoney.divisor(for: clamped)
    }

    private enum CodingKeys: String, CodingKey {
        case amountMinor, currencyCode, scale
    }

    /// PE-088 — powers of ten for scales 0…4, so the widget extension never rebuilds `10^scale`
    /// (the extension twin of the in-app #22/#211 lookup). OMR is scale-3, which the table holds
    /// exactly.
    private static let pow10: [UInt64] = [1, 10, 100, 1000, 10000]

    /// J5-11: clamp to the `pow10` table's bounds (`0...4`) so a corrupt/tampered snapshot's `scale`
    /// can never drive `divisor(for:)` past the table — a large scale used to multiply out an
    /// unbounded `UInt64` in a loop and trap on overflow, crash-looping the widget. Negative scales
    /// were already floored to 0; this floors the upper end too.
    private static func clampScale(_ scale: Int) -> Int {
        min(max(0, scale), pow10.count - 1)
    }

    /// `10^scale` via the precomputed lookup. `scale` is always pre-clamped to `0...4` by
    /// `clampScale`, so this never indexes out of bounds or multiplies out unbounded.
    private static func divisor(for scale: Int) -> UInt64 {
        pow10[scale]
    }

    /// "OMR 12.500" / "USD 4.20" — fixed-scale, code-prefixed. Locale-light on purpose (a glance figure).
    public func display(showCode: Bool = true) -> String {
        let negative = amountMinor < 0
        let magnitude = UInt64(amountMinor.magnitude)
        let whole = magnitude / divisor
        let frac = magnitude % divisor
        var number = String(whole)
        if scale > 0 {
            number += "." + String(format: "%0\(scale)llu", frac)
        }
        let signed = (negative ? "-" : "") + number
        return showCode ? "\(currencyCode) \(signed)" : signed
    }
}

/// The dashboard glance the app publishes for the widgets.
public struct WidgetSnapshot: Codable, Sendable {
    /// Balance for the default scope, one entry per currency.
    public let balance: [WidgetMoney]
    /// Today's spend, one entry per currency.
    public let todaySpend: [WidgetMoney]
    public let todayCount: Int
    public let scopeLabel: String
    /// Honors stealth mode — when true the widget masks figures.
    public let isBalanceHidden: Bool
    /// Historical purchase metadata. Local widget contents are available to everyone.
    public let tierRaw: String
    public let updatedAt: Date
    /// J5-09 — the IANA zone identifier (e.g. "Asia/Muscat") the app used to compute `todaySpend`'s
    /// calendar day. The widget pins its own day-rollover `Calendar` to this zone so "today" agrees with
    /// the app instead of drifting off `Calendar.current`'s device zone. `nil` for snapshots written
    /// before this field existed (or by an older build) — the widget falls back to `Calendar.current`.
    public let reportTimeZoneIdentifier: String?

    public init(balance: [WidgetMoney], todaySpend: [WidgetMoney], todayCount: Int,
                scopeLabel: String, isBalanceHidden: Bool, tierRaw: String, updatedAt: Date,
                reportTimeZoneIdentifier: String? = nil) {
        self.balance = balance
        self.todaySpend = todaySpend
        self.todayCount = todayCount
        self.scopeLabel = scopeLabel
        self.isBalanceHidden = isBalanceHidden
        self.tierRaw = tierRaw
        self.updatedAt = updatedAt
        self.reportTimeZoneIdentifier = reportTimeZoneIdentifier
    }

    private enum CodingKeys: String, CodingKey {
        case balance, todaySpend, todayCount, scopeLabel, isBalanceHidden, tierRaw, updatedAt
        case reportTimeZoneIdentifier
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.balance = try container.decode([WidgetMoney].self, forKey: .balance)
        self.todaySpend = try container.decode([WidgetMoney].self, forKey: .todaySpend)
        self.todayCount = try container.decode(Int.self, forKey: .todayCount)
        self.scopeLabel = try container.decode(String.self, forKey: .scopeLabel)
        self.isBalanceHidden = try container.decode(Bool.self, forKey: .isBalanceHidden)
        self.tierRaw = try container.decode(String.self, forKey: .tierRaw)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        // Decode-default nil: older snapshots (written before this field existed) simply omit the key.
        self.reportTimeZoneIdentifier = try container.decodeIfPresent(
            String.self, forKey: .reportTimeZoneIdentifier)
    }

    /// Retired and unknown raw values in old snapshots have no paid status.
    public var isPremium: Bool { tierRaw == "premium" }

    /// J5-09 — a `Calendar` pinned to `reportTimeZoneIdentifier` (the zone the app used to compute
    /// `todaySpend`, e.g. "Asia/Muscat"), so day-rollover math agrees with the app instead of drifting
    /// off the device's `Calendar.current` zone. Falls back to `Calendar.current` when the field is
    /// absent (an older snapshot) or holds an identifier `TimeZone` doesn't recognize. Lives here (the
    /// file shared by the app AND the widget extension via the App Group) rather than duplicated in
    /// each side.
    public var reportCalendar: Calendar {
        guard let identifier = reportTimeZoneIdentifier, let zone = TimeZone(identifier: identifier) else {
            return .current
        }
        var calendar = Calendar.current
        calendar.timeZone = zone
        return calendar
    }

    /// SYS-11 / J5-09 — returns `self` unchanged if `updatedAt` falls on the same calendar day as `date`
    /// in `reportCalendar`'s zone; otherwise a copy with `todaySpend`/`todayCount` zeroed (a fresh day has
    /// no recorded spend until the app republishes).
    public func dayAdjusted(asOf date: Date) -> WidgetSnapshot {
        guard !reportCalendar.isDate(updatedAt, inSameDayAs: date) else { return self }
        return WidgetSnapshot(
            balance: balance, todaySpend: [], todayCount: 0,
            scopeLabel: scopeLabel, isBalanceHidden: isBalanceHidden,
            tierRaw: tierRaw, updatedAt: updatedAt,
            reportTimeZoneIdentifier: reportTimeZoneIdentifier
        )
    }

    /// Safe placeholder for a fresh install / decode failure (the widget never crashes on missing data).
    public static let placeholder = WidgetSnapshot(
        balance: [], todaySpend: [], todayCount: 0,
        scopeLabel: "", isBalanceHidden: false, tierRaw: "free",
        updatedAt: Date(timeIntervalSince1970: 0))
}
