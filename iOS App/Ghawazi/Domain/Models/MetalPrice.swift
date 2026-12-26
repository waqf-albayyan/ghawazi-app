// Islamic finance — a manually-entered (optional) precious-metal price, per gram, in integer minor units.
import Foundation

/// A user-supplied current price for one gram of a precious metal, in a given currency.
///
/// **Manual / optional by design** (offline-first, no required network): the user reads today's gold
/// price from wherever they like and enters it; the app never calls a price API. `pricePerGramMinor`
/// is the price of one gram of *fine* (pure) metal, in the currency's integer minor units — e.g.
/// OMR 25.500/g → `pricePerGramMinor = 25_500`, currency OMR (scale 3). `asOf` lets the UI show how
/// stale the figure is and nudge a refresh, but nothing expires automatically.
public struct MetalPrice: Hashable, Codable, Sendable, Identifiable {
    public let metal: PreciousMetal
    public let pricePerGramMinor: Int64
    public let currency: Currency
    public let asOf: Date

    /// Stable identity per metal+currency, so a store keyed by metal+currency dedupes cleanly.
    public var id: String { "\(metal.rawValue)-\(currency.code)" }

    public init(metal: PreciousMetal, pricePerGramMinor: Int64, currency: Currency, asOf: Date = Date()) {
        self.metal = metal
        self.pricePerGramMinor = max(0, pricePerGramMinor)
        self.currency = currency
        self.asOf = asOf
    }

    /// The per-gram price as `Money`, for display.
    public var perGram: Money { Money(amountMinor: pricePerGramMinor, currency: currency) }

    /// The value of a nisab weight of this metal at this price (gold = 85 g, silver = 595 g), or `nil`
    /// for a metal that doesn't anchor the nisab. This is the *currency* nisab threshold the user's
    /// liquid wealth is compared against.
    public var nisabValue: Money? {
        guard let mg = NisabThreshold.milligrams(for: metal) else { return nil }
        // M-06: an absurd/corrupt manually-entered price can make `mg * pricePerGramMinor` overflow
        // Int64 and trap (mirrors the CALC2-03 guard already on `MetalHolding.value(at:)`). Checked
        // multiply; return nil rather than crash the zakat/goal screen.
        let (product, overflow) = mg.multipliedReportingOverflow(by: pricePerGramMinor)
        guard !overflow else { return nil }
        return Money(amountMinor: product / 1_000, currency: currency)
    }

    /// S12 — The value of an EDITABLE nisab weight (in integer milligrams) of this metal at this price.
    /// Lets the user override the classical 85 g / 595 g weights. Returns `nil` for a metal that does not
    /// anchor the nisab (platinum/palladium — guarded via `NisabThreshold.milligrams(for:) != nil`) or when
    /// `milligrams <= 0`. Same integer math as the default property: (mg × pricePerGramMinor) / 1_000 —
    /// no `Double`, OMR 3-decimal scale preserved.
    public func nisabValue(milligrams: Int64) -> Money? {
        guard NisabThreshold.milligrams(for: metal) != nil, milligrams > 0 else { return nil }
        // M-06: checked multiply — see `nisabValue` above.
        let (product, overflow) = milligrams.multipliedReportingOverflow(by: pricePerGramMinor)
        guard !overflow else { return nil }
        return Money(amountMinor: product / 1_000, currency: currency)
    }

    /// Whether the price is older than `days` (UI staleness hint; never auto-invalidates the figure).
    public func isStale(olderThanDays days: Int = 30, now: Date = Date()) -> Bool {
        now.timeIntervalSince(asOf) > Double(days) * 86_400
    }

    // MARK: - NF-093: metal-price staleness nudge

    /// Whole calendar days since the price was set (clamped to ≥ 0). Deterministic, calendar-based so
    /// the nudge reads "set N days ago" consistently with the rest of the app's day math. Offline-only:
    /// derived from the user-entered `asOf`, never from a network clock.
    public func daysSinceSet(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let from = calendar.startOfDay(for: asOf)
        let to = calendar.startOfDay(for: now)
        let days = calendar.dateComponents([.day], from: from, to: to).day ?? 0
        return max(0, days)
    }

    /// Calm escalation tiers for how confidently a price can still be trusted, so the UI can pick a
    /// tone (none → no badge, aging → quiet hint, stale → "update?" prompt) instead of a single binary.
    /// Thresholds default to 30/90 days but never auto-invalidate the figure.
    public enum StalenessLevel: Int, Hashable, Sendable, Codable {
        /// Recently set — no nudge.
        case fresh = 0
        /// Past the soft threshold — a quiet hint is appropriate.
        case aging = 1
        /// Past the hard threshold — surface an "update?" prompt wherever this price drives a figure.
        case stale = 2
    }

    /// Classify the price's staleness using a soft (`agingAfterDays`) and hard (`staleAfterDays`)
    /// threshold. The spec's "gold price set 90 days ago — update?" maps to `.stale` at the 90-day hard
    /// threshold; the default 30-day soft threshold keeps the existing `isStale()` badge behaviour.
    public func stalenessLevel(
        agingAfterDays: Int = 30,
        staleAfterDays: Int = 90,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> StalenessLevel {
        let days = daysSinceSet(now: now, calendar: calendar)
        // Normalize so a caller (or localized default) that passes the two thresholds swapped or equal
        // can't collapse the aging/stale tiers (CALC2-30): the smaller value is always the soft (aging)
        // cutoff and the larger the hard (stale) cutoff, regardless of argument order.
        let soft = min(agingAfterDays, staleAfterDays)
        let hard = max(agingAfterDays, staleAfterDays)
        if days >= hard { return .stale }
        if days >= soft { return .aging }
        return .fresh
    }

    /// A ready-made, localized nudge string ("Gold price set 90 days ago — update?") for the UI to show
    /// wherever this price drives a figure (ZakatView, gold goals). Returns `nil` when the price is still
    /// fresh, so a caller can `if let` straight into a calm row. Pure presentation helper — no side
    /// effects, no auto-refresh; the user always updates the price manually.
    public func stalenessNudge(
        agingAfterDays: Int = 30,
        staleAfterDays: Int = 90,
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String? {
        let level = stalenessLevel(
            agingAfterDays: agingAfterDays,
            staleAfterDays: staleAfterDays,
            now: now,
            calendar: calendar
        )
        guard level != .fresh else { return nil }
        let days = daysSinceSet(now: now, calendar: calendar)
        let metalName = metal.displayName(locale: locale)
        // Localized template "{metal} price set {days} days ago — update?". A missing key renders the
        // deterministic English fallback below, so there is no compile/runtime break either way.
        let template = String(localized: "metalPrice.staleness.nudge", locale: locale)
        if template == "metalPrice.staleness.nudge" {
            // Deterministic English last-resort fallback (CALC2-31): a single, whole sentence — never
            // stitched from separately-localized "days"/"ago" fragments, which mis-order in RTL and
            // mis-pluralize. Correct RTL/MSA copy is supplied by translating the template key above; the
            // Arabic bundle overrides it, so this branch is only ever the untranslated English default.
            let unit = days == 1 ? "day" : "days"
            return "\(metalName) price set \(days) \(unit) ago — update?"
        }
        return template
            .replacingOccurrences(of: "{metal}", with: metalName)
            .replacingOccurrences(of: "{days}", with: String(days))
    }

    /// Whether *any* nudge (aging or stale) should be shown — convenience for a caller that only needs
    /// a boolean gate around `stalenessNudge`.
    public func needsStalenessNudge(
        agingAfterDays: Int = 30,
        staleAfterDays: Int = 90,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        stalenessLevel(
            agingAfterDays: agingAfterDays,
            staleAfterDays: staleAfterDays,
            now: now,
            calendar: calendar
        ) != .fresh
    }
}
