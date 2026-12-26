// Islamic finance — a savings goal denominated in a precious metal's WEIGHT, valued at a manual price.
import Foundation

/// A savings goal whose target is a **weight of metal** (e.g. "save 100 g of gold"), not a fixed
/// currency amount. Gold-denominated goals hold their real value against inflation, which is the whole
/// point — so the goal is stored as a weight, and the *currency* needed is derived from the current
/// (manual) metal price at view time. Free feature; integer milligrams + integer minor units, no
/// `Double`, no network.
public struct GoldGoal: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var metal: PreciousMetal
    /// Target weight in **integer milligrams** (mirrors `MetalHolding.weightMilligrams`).
    public var targetMilligrams: Int64
    /// Optional target date (for pacing copy; never affects valuation).
    public var targetDate: Date?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        metal: PreciousMetal = .gold,
        targetMilligrams: Int64,
        targetDate: Date? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.metal = metal
        self.targetMilligrams = max(0, targetMilligrams)
        self.targetDate = targetDate
        self.createdAt = createdAt
    }

    /// Convenience: target as a weight + unit (fixed-point thousandths of the unit, like `MetalHolding`).
    public init(
        id: UUID = UUID(),
        name: String,
        metal: PreciousMetal = .gold,
        targetWeightMilliUnits: Int64,
        unit: MetalWeightUnit,
        targetDate: Date? = nil,
        createdAt: Date = Date()
    ) {
        // M-06: checked multiply — an absurd/corrupt weight input must not trap; saturate instead
        // (mirrors `MetalHolding.fineMilligrams`'s CALC2-03 pattern). This initializer can't return
        // `nil`, so saturate to `Int64.max` rather than crash.
        let (product, overflow) = targetWeightMilliUnits.multipliedReportingOverflow(by: unit.milligramsPerUnit)
        let mg = overflow ? Int64.max : product / 1_000
        self.init(id: id, name: name, metal: metal, targetMilligrams: mg,
                  targetDate: targetDate, createdAt: createdAt)
    }

    /// The currency value of the goal *target* at a given metal price, or `nil` if the price's metal
    /// doesn't match. value = targetMg × pricePerGramMinor / 1000.
    public func targetValue(at price: MetalPrice) -> Money? {
        guard price.metal == metal else { return nil }
        // M-06: checked multiply — an overflow (absurd weight × price) returns nil rather than trapping.
        let (product, overflow) = targetMilligrams.multipliedReportingOverflow(by: price.pricePerGramMinor)
        guard !overflow else { return nil }
        return Money(amountMinor: product / 1_000, currency: price.currency)
    }
}

/// Progress of a gold-denominated goal. The user's saved position can be expressed either as a held
/// **weight** of metal (preferred — keeps the goal inflation-proof) or as a **currency amount** that is
/// converted to an equivalent weight at the current price. Pure value type, integer arithmetic.
public struct GoldGoalProgress: Hashable, Sendable {
    public let goal: GoldGoal
    public let price: MetalPrice
    /// Weight saved so far, in milligrams (converted from currency when the user saves in cash).
    public let savedMilligrams: Int64
    public let remainingMilligrams: Int64
    /// Progress in basis points (0…10000), integer.
    public let progressBasisPoints: Int
    /// Currency value of the saved position and the remaining target, at `price`.
    public let savedValue: Money
    public let remainingValue: Money
    public let targetValue: Money

    /// Build progress from a saved **weight** (mg) — the inflation-proof path. Requires the goal's metal
    /// to match the price's metal (a gold goal can't be valued at a silver price); returns `nil`
    /// otherwise, mirroring the cash initializer's guard so a mismatched price can't silently mis-value.
    public init?(goal: GoldGoal, price: MetalPrice, savedMilligrams: Int64) {
        guard goal.metal == price.metal else { return nil }
        self.goal = goal
        self.price = price
        let saved = max(0, savedMilligrams)
        self.savedMilligrams = saved
        let remaining = max(0, goal.targetMilligrams - saved)
        self.remainingMilligrams = remaining
        // M-06: `saved * 10_000` can overflow for an absurd saved weight and trap. Checked multiply;
        // on overflow derive the (clamped, display-only) share from the coarse pre-divided ratio.
        if goal.targetMilligrams > 0 {
            let (product, overflow) = saved.multipliedReportingOverflow(by: 10_000)
            if overflow {
                self.progressBasisPoints = saved >= goal.targetMilligrams
                    ? 10_000
                    : Int(min(10_000, saved / Swift.max(1, goal.targetMilligrams / 10_000)))
            } else {
                self.progressBasisPoints = min(10_000, Int(product / goal.targetMilligrams))
            }
        } else {
            self.progressBasisPoints = 0
        }
        let currency = price.currency
        // M-06: checked multiply — this initializer already succeeded past the metal-match guard, so an
        // overflowing valuation saturates at `Int64.max` (display-only figure) rather than trapping.
        func value(_ mg: Int64) -> Money {
            let (product, overflow) = mg.multipliedReportingOverflow(by: price.pricePerGramMinor)
            return Money(amountMinor: overflow ? Int64.max : product / 1_000, currency: currency)
        }
        self.savedValue = value(saved)
        self.remainingValue = value(remaining)
        self.targetValue = value(goal.targetMilligrams)
    }

    /// Build progress from a saved **currency amount**, converting it to an equivalent metal weight at
    /// the current price (so a cash saver still sees how much *metal* they effectively hold). Requires
    /// the goal's metal to match the price's metal and the saved amount to be in the price's currency;
    /// returns `nil` otherwise. mgEquivalent = savedMinor × 1000 / pricePerGramMinor.
    public init?(goal: GoldGoal, price: MetalPrice, savedCash: Money) {
        guard goal.metal == price.metal,
              savedCash.currency == price.currency,
              price.pricePerGramMinor > 0 else { return nil }
        // M-06: checked multiply — this initializer can already fail (`nil`), so an overflowing
        // conversion fails the same way instead of trapping.
        let (product, overflow) = savedCash.amountMinor.multipliedReportingOverflow(by: 1_000)
        guard !overflow else { return nil }
        let mg = product / price.pricePerGramMinor
        // The metal match was already verified above, so the weight initializer's guard always passes.
        self.init(goal: goal, price: price, savedMilligrams: mg)!
    }
}
