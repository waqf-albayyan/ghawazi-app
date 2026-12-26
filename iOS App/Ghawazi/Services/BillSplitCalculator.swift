// Task 82 — pure, deterministic bill-split math in integer minor units.
//
// Splitting money is a classic place to lose a baisa to rounding: 10.000 OMR / 3 is not exact, and a
// naive `total / count` per person silently drops the remainder so the shares no longer sum to the
// bill. This service distributes the remainder one minor unit at a time (largest-remainder for the
// weighted case) so the shares ALWAYS reconcile to the original total — the same integer-minor-unit
// discipline the rest of the app uses. Stateless, `Sendable`, single-currency (no implicit FX), so it
// is trivially testable and reusable by the iMessage extension and the in-app split sheet.
import Foundation

public struct BillSplitCalculator: Sendable {

    public init() {}

    /// One person's share of a split.
    public struct Share: Hashable, Sendable, Identifiable {
        public let name: String
        public let amount: Money
        public var id: String { name }
        public init(name: String, amount: Money) {
            self.name = name
            self.amount = amount
        }
    }

    /// Split `total` evenly into `count` minor-unit amounts that sum EXACTLY to `total`.
    ///
    /// The base share is `total / count` (integer division); the leftover `total % count` minor units
    /// are handed out one each to the first people, so e.g. OMR 10.000 / 3 → [3.334, 3.333, 3.333].
    /// Works for refunds (negative totals) too: the remainder is distributed in the sign's direction.
    public func evenSplitMinor(total: Money, count: Int) -> [Money] {
        guard count > 0 else { return [] }
        let currency = total.currency
        let n = Int64(count)
        let base = total.amountMinor / n               // truncates toward zero
        var remainder = total.amountMinor - base * n   // signed leftover (-(n-1)…(n-1))
        let step: Int64 = remainder >= 0 ? 1 : -1
        var shares: [Money] = []
        shares.reserveCapacity(count)
        for _ in 0..<count {
            var minor = base
            if remainder != 0 { minor += step; remainder -= step }
            shares.append(Money(amountMinor: minor, currency: currency))
        }
        return shares
    }

    /// Even split labelled with participant names. Names drive identity/order; the amounts reconcile.
    public func evenSplit(total: Money, participants: [String]) -> [Share] {
        let amounts = evenSplitMinor(total: total, count: participants.count)
        return zip(participants, amounts).map { Share(name: $0, amount: $1) }
    }

    /// Split `total` proportionally to integer `weights`, reconciling to `total` exactly via the
    /// largest-remainder method (the standard apportionment rule). All-zero (or empty) weights fall
    /// back to an even split so a caller can't produce empty/zero shares by mistake.
    public func weightedSplit(total: Money, weights: [Int]) -> [Money] {
        let count = weights.count
        guard count > 0 else { return [] }
        let safeWeights = weights.map { Int64(max(0, $0)) }
        let weightSum = safeWeights.reduce(0, +)
        guard weightSum > 0 else { return evenSplitMinor(total: total, count: count) }

        let currency = total.currency
        let totalMinor = total.amountMinor
        // Provisional floor shares + each one's fractional remainder (kept as an integer numerator).
        var base: [Int64] = []
        var remainders: [(index: Int, numerator: Int64)] = []
        var allocated: Int64 = 0
        for (i, w) in safeWeights.enumerated() {
            // share = totalMinor*w/weightSum. `totalMinor*w` can overflow Int64, but the TRUE quotient is
            // ≤ |totalMinor| and always fits. Decompose totalMinor = q*weightSum + r so the share is
            // q*w + (r*w)/weightSum without the overflowing intermediate: q*w ≤ totalMinor (safe), and the
            // fractional term is < weightSum (compute it in Double only if r*w itself would overflow — the
            // largest-remainder pass below corrects any ±few-unit drift). Sign-correct for refunds too.
            let q = totalMinor / weightSum                // truncates toward zero
            let r = totalMinor % weightSum                // keeps sign of totalMinor
            let qTerm = q * w                             // ≤ totalMinor in magnitude ⇒ no overflow
            let (rProduct, rOverflow) = r.multipliedReportingOverflow(by: w)
            let rTerm = rOverflow
                ? Int64((Double(r) * Double(w) / Double(weightSum)).rounded(.towardZero))
                : rProduct / weightSum
            let floorShare = qTerm + rTerm                // ≤ totalMinor in magnitude ⇒ no overflow
            base.append(floorShare)
            allocated += floorShare
            let rem = rOverflow ? 0 : rProduct % weightSum
            remainders.append((i, rem))
        }
        var leftover = totalMinor - allocated   // signed minor units still to distribute
        let step: Int64 = leftover >= 0 ? 1 : -1
        // Hand the leftover to the largest remainders first; stable index tie-break for determinism.
        let order = remainders.sorted {
            $0.numerator != $1.numerator
                ? (step > 0 ? $0.numerator > $1.numerator : $0.numerator < $1.numerator)
                : $0.index < $1.index
        }
        for entry in order where leftover != 0 {
            base[entry.index] += step
            leftover -= step
        }
        return base.map { Money(amountMinor: $0, currency: currency) }
    }

    /// Add a `tipPercent` (e.g. 10 for 10%) to `total`, then split evenly into `count`. Returns the
    /// grand total (bill + tip) and the reconciling shares. Tip is computed on the minor-unit total so
    /// there is no float rounding: `tip = total * pct / 100` (integer), shares sum to the grand total.
    public func splitWithTip(total: Money, count: Int, tipPercent: Int) -> (grandTotal: Money, shares: [Money]) {
        let pct = Int64(max(0, tipPercent))
        let totalMinor = total.amountMinor
        // tip = totalMinor * pct / 100, rounded to nearest (HALF_UP by magnitude) so a 15% tip doesn't
        // silently truncate fractional baisa. `totalMinor * pct` can overflow Int64 for an extreme total,
        // so guard the multiply and fall back to Double only in that rare case (drift ≤ 1 minor unit).
        let (product, overflow) = totalMinor.multipliedReportingOverflow(by: pct)
        let tipMinor: Int64
        if overflow {
            tipMinor = Int64((Double(totalMinor) * Double(pct) / 100).rounded(.toNearestOrAwayFromZero))
        } else {
            let bias: Int64 = product >= 0 ? 50 : -50   // round half away from zero, sign-symmetric
            tipMinor = (product + bias) / 100
        }
        let grand = Money(amountMinor: totalMinor + tipMinor, currency: total.currency)
        return (grand, evenSplitMinor(total: grand, count: count))
    }
}
