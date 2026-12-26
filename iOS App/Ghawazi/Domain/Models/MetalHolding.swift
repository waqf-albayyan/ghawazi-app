// Islamic finance — a precious-metal holding (weight in integer milligrams) and its valuation.
import Foundation

/// A quantity of a precious metal the user owns — e.g. "120 g of gold jewellery".
///
/// Weight is stored as **integer milligrams** (`weightMilligrams`), mirroring `Money`'s minor-units
/// discipline: decimal weights cannot be represented exactly in `Double`, and a holding feeds a
/// finance-grade zakat computation. Construct from a user-entered weight + unit via
/// `init(metal:weight:unit:)`, which converts to milligrams deterministically.
///
/// `purityPerMille` (0…1000) is the metal's fineness in parts-per-thousand (999 = 24-carat fine gold,
/// 916 = 22-carat, 750 = 18-carat). Valuation multiplies by purity so 18-carat jewellery is valued at
/// 75% of the fine-metal price. Defaults to 1000 (treat as pure) when the user doesn't specify.
public struct MetalHolding: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var metal: PreciousMetal
    public var weightMilligrams: Int64
    public var purityPerMille: Int          // 0…1000; fineness in parts-per-thousand
    public var label: String?               // e.g. "Wedding set", "Coins"
    /// Whether this holding is zakatable. Investment/bullion gold is zakatable; some scholars exempt
    /// personal-use jewellery. Default `true`; the user decides per holding (the calculator honors it).
    public var isZakatable: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        metal: PreciousMetal,
        weightMilligrams: Int64,
        purityPerMille: Int = 1000,
        label: String? = nil,
        isZakatable: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.metal = metal
        self.weightMilligrams = max(0, weightMilligrams)
        self.purityPerMille = min(1000, max(0, purityPerMille))
        self.label = label
        self.isZakatable = isZakatable
        self.createdAt = createdAt
    }

    /// Build from a user-entered weight + unit, converting to integer milligrams. `weightMilliUnits`
    /// is the weight in **thousandths of the chosen unit** (e.g. 120_000 = 120.000 g, 2_500 = 2.500 oz)
    /// — the same fixed-point convention the entry field uses, so no `Double` enters the model.
    public init(
        id: UUID = UUID(),
        metal: PreciousMetal,
        weightMilliUnits: Int64,
        unit: MetalWeightUnit,
        purityPerMille: Int = 1000,
        label: String? = nil,
        isZakatable: Bool = true,
        createdAt: Date = Date()
    ) {
        // milligrams = weightMilliUnits/1000 × milligramsPerUnit  → keep integer: ×factor /1000.
        // M-06: checked multiply — this initializer can't return `nil`, so an absurd/corrupt weight
        // input saturates at `Int64.max` (mirrors `fineMilligrams`'s CALC2-03 pattern) rather than trapping.
        let (product, overflow) = weightMilliUnits.multipliedReportingOverflow(by: unit.milligramsPerUnit)
        let mg = overflow ? Int64.max : product / 1_000
        self.init(id: id, metal: metal, weightMilligrams: mg, purityPerMille: purityPerMille,
                  label: label, isZakatable: isZakatable, createdAt: createdAt)
    }

    /// Pure-metal-equivalent weight (mg) after applying purity: 120 g of 22-carat (916) gold = ~109.9 g
    /// fine. This is the weight that should be valued and counted toward the nisab.
    public var fineMilligrams: Int64 {
        // CALC2-03: `weightMilligrams * purityPerMille` can overflow Int64 and TRAP on an absurd (imported/
        // attacker-supplied) weight. Use checked multiplication and saturate to Int64.max on overflow
        // instead of crashing — realistic holdings (≤ a few kg) are ~10^9 and never come close.
        let (product, overflow) = weightMilligrams.multipliedReportingOverflow(by: Int64(purityPerMille))
        return overflow ? (Int64.max / 1_000) : product / 1_000
    }

    /// Value this holding at a given per-gram price, in the price's currency. Uses the *fine* weight, so
    /// purity is honored. Returns integer minor units (no `Double`): value = fineMg × pricePerGramMinor /
    /// 1000 (because 1 g = 1000 mg). Returns nil if the price metal doesn't match this holding's metal.
    public func value(at price: MetalPrice) -> Money? {
        guard price.metal == metal else { return nil }
        // CALC2-03: checked multiply — an overflow (absurd weight × price) returns nil rather than trapping.
        let (product, overflow) = fineMilligrams.multipliedReportingOverflow(by: price.pricePerGramMinor)
        guard !overflow else { return nil }
        return Money(amountMinor: product / 1_000, currency: price.currency)
    }
}
