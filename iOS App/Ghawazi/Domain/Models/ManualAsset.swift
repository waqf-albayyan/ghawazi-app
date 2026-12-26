// NF-044 — A first-class, persisted non-cash asset (property / vehicle / equity / other) so net worth
// and the zakatable base can include a car, a house, or a brokerage holding the app never sees as a
// transaction. Today `ZakatCalculator` only takes an ad-hoc "other zakatable" lump with no entity
// behind it; this gives that lump a home the user can name, value, and (optionally) appreciate.
//
// Pure value type, integer minor units, one currency per asset (mirrors `Money` / `ZakatInput`'s
// no-implicit-FX discipline). Free feature — deterministic, no AI, no network. The aggregation helpers
// below produce the already-summed minor-unit totals the existing `ZakatInput.otherZakatableMinor` and
// `NetWorthService` consume, so this file stays additive and the calculators don't change.
import Foundation

/// What kind of non-cash thing the asset is. Drives display and — crucially — the *default* zakat
/// treatment: a primary home or a personal car is not normally zakatable, whereas a brokerage holding
/// or investment property is. `String` raw values are fixed — changing them breaks persisted data.
public enum ManualAssetType: String, Codable, Hashable, Sendable, CaseIterable {
    case property   = "property"    // real estate (home, land, rental)
    case vehicle    = "vehicle"     // car, motorbike, boat
    case equity     = "equity"      // shares, brokerage, fund units, private equity
    case business   = "business"    // a business stake / its sellable assets
    case collectible = "collectible" // art, watches, valuables held for value
    case other      = "other"

    /// Whether an asset of this type is **zakatable by default**. Personal-use property and vehicles are
    /// generally exempt; investment-style holdings are zakatable. This is only the *default* — the user
    /// can override per asset via `ManualAsset.isZakatable`, exactly as `MetalHolding` lets jewellery be
    /// marked non-zakatable. The calculator never sees this enum, only the per-asset boolean.
    public var defaultZakatable: Bool {
        switch self {
        case .equity, .business, .collectible: return true
        case .property, .vehicle, .other:      return false
        }
    }

    /// Whether an asset of this type tends to appreciate (so the UI can default the appreciation field
    /// to enabled for property/equity and disabled for a depreciating vehicle). Presentation hint only.
    public var typicallyAppreciates: Bool {
        switch self {
        case .property, .equity, .business, .collectible: return true
        case .vehicle, .other:                            return false
        }
    }
}

/// A user-entered non-cash asset. `currentValue` is the user's own estimate (the app never fetches a
/// market price); `appreciationBps` is an *optional* nominal annual change rate in basis points, signed
/// so a depreciating car can carry a negative rate. Projection is deterministic and integer-only.
///
/// `isZakatable` defaults from the type but is user-overridable. The value is carried as a `Money`, so a
/// 3-decimal OMR estimate stays exact; one currency per asset (the aggregation helpers skip mismatches
/// rather than guessing an FX rate).
public struct ManualAsset: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String                 // user-visible label, e.g. "Toyota Land Cruiser", "Flat 4B"
    public var type: ManualAssetType
    public var currentValue: Money          // the user's current value estimate
    public var note: String?                // optional free-text (e.g. "joint with brother — half mine")
    /// Whether this asset counts toward the zakatable base. Defaults from `type.defaultZakatable`.
    public var isZakatable: Bool
    /// Optional nominal annual appreciation rate in **basis points** (1% = 100 bps). Signed: negative
    /// depreciates. `nil` = no modelled change (value held flat). Clamped to a sane ±100% / yr band so a
    /// fat-fingered rate can't blow up a projection.
    public var appreciationBps: Int?
    /// When this asset's `currentValue` was last set, so the UI can show "valued 8 months ago — update?"
    /// the way `MetalPrice.isStale` nudges a stale gold price. Drives `isStale(...)` below.
    public var valuedAt: Date
    public let createdAt: Date

    /// Sane clamp for the annual rate: ±10_000 bps = ±100% per year. Beyond this is almost certainly an
    /// input error, and an unclamped rate would make `projectedValue` overflow or go negative absurdly.
    public static let appreciationBpsRange: ClosedRange<Int> = -10_000...10_000

    public var currency: Currency { currentValue.currency }

    public init(
        id: UUID = UUID(),
        name: String,
        type: ManualAssetType,
        currentValue: Money,
        note: String? = nil,
        isZakatable: Bool? = nil,
        appreciationBps: Int? = nil,
        valuedAt: Date = Date(),
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.currentValue = currentValue
        self.note = note
        self.isZakatable = isZakatable ?? type.defaultZakatable
        self.appreciationBps = appreciationBps.map { ManualAsset.appreciationBpsRange.clamping($0) }
        self.valuedAt = valuedAt
        self.createdAt = createdAt
    }

    // MARK: - Projection (deterministic, integer-only)

    /// Project the asset's value forward by `years` whole years at the (optional) appreciation rate,
    /// compounded annually with integer arithmetic. With no rate, or `years <= 0`, returns `currentValue`
    /// unchanged. Floored at zero — an asset can lose all its modelled value but never go negative.
    ///
    /// Per-year step: `value = value × (10_000 + bps) / 10_000`. Integer division floors each year, which
    /// is the conservative direction (never over-states an appreciating asset). Pure — no `Calendar`.
    public func projectedValue(afterYears years: Int) -> Money {
        guard years > 0, let bps = appreciationBps, bps != 0 else { return currentValue }
        let factorNum = Int64(10_000 + bps)            // bps is clamped to ≥ -10_000, so this is ≥ 0
        var minor = currentValue.amountMinor
        var remaining = years
        while remaining > 0 {
            // Guard the multiply so a huge value × many years can't trap; clamp at Int64.max instead.
            let (product, overflow) = minor.multipliedReportingOverflow(by: factorNum)
            minor = overflow ? Int64.max : product / 10_000
            if minor < 0 { minor = 0 }
            remaining -= 1
        }
        return Money(amountMinor: max(0, minor), currency: currency)
    }

    /// Convenience: value projected one year out (the figure most net-worth dashboards preview).
    public var projectedValueNextYear: Money { projectedValue(afterYears: 1) }

    // MARK: - Staleness nudge

    /// Whether the value estimate is older than `days` (default 180 ≈ 6 months) as of `reference`, so the
    /// UI can prompt a re-valuation — the same calm guard `MetalPrice.isStale` gives a stale metal price.
    public func isStale(asOf reference: Date = Date(), olderThanDays days: Int = 180) -> Bool {
        guard days > 0 else { return false }
        let cutoff = reference.addingTimeInterval(-Double(days) * 86_400)
        return valuedAt < cutoff
    }

    // MARK: - Codable (backward-compatible, additive-friendly)

    private enum CodingKeys: String, CodingKey {
        case id, name, type, currentValue, note, isZakatable, appreciationBps, valuedAt, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id            = try c.decode(UUID.self, forKey: .id)
        name          = try c.decode(String.self, forKey: .name)
        type          = try c.decode(ManualAssetType.self, forKey: .type)
        currentValue  = try c.decode(Money.self, forKey: .currentValue)
        note          = try c.decodeIfPresent(String.self, forKey: .note)
        let decodedZakatable = try c.decodeIfPresent(Bool.self, forKey: .isZakatable)
        isZakatable   = decodedZakatable ?? type.defaultZakatable
        appreciationBps = try c.decodeIfPresent(Int.self, forKey: .appreciationBps)
            .map { ManualAsset.appreciationBpsRange.clamping($0) }
        valuedAt      = try c.decodeIfPresent(Date.self, forKey: .valuedAt)
            ?? (try c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        createdAt     = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

// MARK: - Aggregation (the seam ZakatInput / NetWorthService consume)

public extension Collection where Element == ManualAsset {

    /// Total value of the assets denominated in `currency`, as minor units. Assets in any *other*
    /// currency are skipped (no implicit FX — same rule as `ZakatInput` and `NetWorthService.snapshot`).
    /// Use this to feed `NetWorthService`'s asset side or a net-worth row. Overflow saturates at Int64.max
    /// rather than trapping.
    func totalValueMinor(in currency: Currency) -> Int64 {
        var total: Int64 = 0
        for asset in self where asset.currency == currency {
            let (sum, overflow) = total.addingReportingOverflow(asset.currentValue.amountMinor)
            total = overflow ? Int64.max : sum
        }
        return total
    }

    /// Total value as a `Money` in `currency` (assets in other currencies skipped).
    func totalValue(in currency: Currency) -> Money {
        Money(amountMinor: totalValueMinor(in: currency), currency: currency)
    }

    /// The portion of the assets that is **zakatable** in `currency`, as minor units — exactly what
    /// `ZakatInput.otherZakatableMinor` expects. Non-zakatable assets (a personal home/car the user left
    /// at the default, or anything the user marked non-zakatable) are excluded. This is the bridge from a
    /// persisted `ManualAsset` list to the existing deterministic zakat computation, with no change to
    /// `ZakatCalculator`.
    func zakatableValueMinor(in currency: Currency) -> Int64 {
        var total: Int64 = 0
        for asset in self where asset.currency == currency && asset.isZakatable {
            let (sum, overflow) = total.addingReportingOverflow(asset.currentValue.amountMinor)
            total = overflow ? Int64.max : sum
        }
        return total
    }

    /// The zakatable total as a `Money` in `currency`.
    func zakatableValue(in currency: Currency) -> Money {
        Money(amountMinor: zakatableValueMinor(in: currency), currency: currency)
    }

    /// The set of currencies represented across the assets — lets a multi-currency net-worth view know it
    /// must collapse via FX (NF-045) rather than assuming a single currency.
    var currencies: Set<Currency> { Set(map { $0.currency }) }
}

// MARK: - Small integer clamp helper (kept local & private to avoid touching shared utilities)

private extension ClosedRange where Bound == Int {
    /// Clamp `value` into the range. Local helper so this file stays self-contained (additive-only).
    func clamping(_ value: Int) -> Int { Swift.min(upperBound, Swift.max(lowerBound, value)) }
}
