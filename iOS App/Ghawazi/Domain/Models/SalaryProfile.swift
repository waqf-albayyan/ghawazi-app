// F17 — the user's expected salary/income, used to anchor the pay cycle and to seed %-of-income
// budgeting. A lightweight, on-device value type (no PII leaves the phone): the gross monthly amount, the
// currency, the payday day-of-month, an optional income-tax deduction (S17), and an optional safety buffer.
import Foundation

/// S17 — one progressive income-tax bracket, applied to GROSS monthly salary. A bracket taxes the portion
/// of gross from `lowerBoundMinor` up to the next bracket's lower bound at `rateBps` basis points. Brackets
/// are OPTIONAL — a flat `taxRateBps` is the simple default. Apple-free (Foundation only), integer minor
/// units, deterministic.
public struct TaxBracket: Hashable, Codable, Sendable {
    /// Inclusive lower bound of the bracket in minor units (always ≥ 0). The first bracket is 0.
    public var lowerBoundMinor: Int64
    /// Marginal rate in basis points (0…10000 = 0%…100%) applied to gross in this band.
    public var rateBps: Int

    public init(lowerBoundMinor: Int64, rateBps: Int) {
        self.lowerBoundMinor = max(0, lowerBoundMinor)
        self.rateBps = min(10_000, max(0, rateBps))
    }

    // Route decode through the validating init so a corrupt/older persisted bracket (negative bound,
    // out-of-range rate) gets the same clamps as a constructed one.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            lowerBoundMinor: try c.decode(Int64.self, forKey: .lowerBoundMinor),
            rateBps: try c.decode(Int.self, forKey: .rateBps)
        )
    }
}

public struct SalaryProfile: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// Stated GROSS pay per month, in minor units (always ≥ 0). When no income tax is set this also
    /// equals net take-home. (S17 re-frames this from "take-home" to "gross"; with `taxRateBps`/
    /// `taxBrackets` nil it is numerically unchanged.)
    public var amountMinor: Int64
    public var currency: Currency
    /// Day of month the salary lands (1…31, clamped). Days 29–31 resolve to the actual last valid day in
    /// short months at the pay-cycle computation (`ReportingService.payCycleStart`); 31 ⇒ "last day".
    public var payday: Int
    /// Optional safety margin in basis points (e.g. 1000 = "plan on 10% less than stated"). nil = none.
    public var bufferBps: Int?
    /// S17 — optional FLAT income-tax rate in basis points (0…10000) applied to gross → net. nil = no tax.
    /// Ignored when `taxBrackets` is non-empty (brackets take precedence).
    public var taxRateBps: Int?
    /// S17 — optional PROGRESSIVE income-tax brackets applied to gross → net. Empty/nil = use the flat
    /// `taxRateBps` instead. Kept sorted ascending by lower bound at construction.
    public var taxBrackets: [TaxBracket]?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        amountMinor: Int64,
        currency: Currency = .omr,
        payday: Int,
        bufferBps: Int? = nil,
        taxRateBps: Int? = nil,
        taxBrackets: [TaxBracket]? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.amountMinor = max(0, amountMinor)
        self.currency = currency
        self.payday = min(31, max(1, payday))
        self.bufferBps = bufferBps.map { min(10_000, max(0, $0)) }
        self.taxRateBps = taxRateBps.map { min(10_000, max(0, $0)) }
        // Keep brackets sorted ascending and drop an empty array to nil so "has brackets" is unambiguous.
        self.taxBrackets = taxBrackets.flatMap { $0.isEmpty ? nil : $0.sorted { $0.lowerBoundMinor < $1.lowerBoundMinor } }
        self.createdAt = createdAt
    }

    // Route decode through the validating memberwise init so a persisted blob from a corrupt sync or an
    // older build (out-of-range payday, negative amount, unsorted brackets) gets the same invariants as a
    // freshly constructed profile. The synthesized decoder would skip every clamp above.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            amountMinor: try c.decode(Int64.self, forKey: .amountMinor),
            currency: try c.decode(Currency.self, forKey: .currency),
            payday: try c.decode(Int.self, forKey: .payday),
            bufferBps: try c.decodeIfPresent(Int.self, forKey: .bufferBps),
            taxRateBps: try c.decodeIfPresent(Int.self, forKey: .taxRateBps),
            taxBrackets: try c.decodeIfPresent([TaxBracket].self, forKey: .taxBrackets),
            createdAt: try c.decode(Date.self, forKey: .createdAt)
        )
    }

    /// The stated GROSS monthly amount as money.
    public var amount: Money { Money(amountMinor: amountMinor, currency: currency) }

    /// S17 — total income tax deducted from GROSS this month, in minor units (always ≥ 0). Uses the
    /// progressive brackets when present, otherwise the flat `taxRateBps`; zero when neither is set.
    /// Pure integer math, deterministic, round-half-up — no Double, no Apple frameworks beyond Foundation.
    public var taxMinor: Int64 {
        if let brackets = taxBrackets, !brackets.isEmpty {
            return Self.progressiveTaxMinor(grossMinor: amountMinor, brackets: brackets)
        }
        guard let taxRateBps, taxRateBps > 0, amountMinor > 0 else { return 0 }
        // M-07: mirror `plannableMinor` — overflow-checked multiply so a huge (corrupt/imported)
        // `amountMinor` can't trap. On overflow clamp tax to the whole gross (the rate is ≤ 100%, so
        // the true tax never exceeds gross; the clamp fails safe and keeps `netMinor` at 0, not negative).
        let (product, overflow) = amountMinor.multipliedReportingOverflow(by: Int64(taxRateBps))
        return overflow ? amountMinor : Self.divideRoundingHalfUp(product, 10_000)
    }

    /// S17 — income tax as money.
    public var tax: Money { Money(amountMinor: taxMinor, currency: currency) }

    /// S17 — NET take-home this month = gross − income tax (≥ 0). With no tax set this equals `amount`.
    public var netMinor: Int64 { max(0, amountMinor - taxMinor) }

    /// S17 — net take-home as money.
    public var netTakeHome: Money { Money(amountMinor: netMinor, currency: currency) }

    /// What budgeting should plan against: NET take-home (after income tax) reduced by the optional safety
    /// buffer. Tax is applied first, then the buffer, so the buffer cushions real take-home. With neither
    /// tax nor buffer set this equals `amount`.
    public var plannableMinor: Int64 {
        let afterTax = netMinor
        guard let bufferBps, bufferBps > 0, afterTax > 0 else { return afterTax }
        // Mirror the tax path: overflow-checked multiply + round-half-up (not truncating) so the buffer
        // rounds consistently with tax and a large `afterTax` can't trap the multiply.
        let (product, overflow) = afterTax.multipliedReportingOverflow(by: Int64(bufferBps))
        let reduction = overflow ? afterTax : Self.divideRoundingHalfUp(product, 10_000)
        return max(0, afterTax - reduction)
    }

    public var plannable: Money { Money(amountMinor: plannableMinor, currency: currency) }

    // MARK: - S17 tax math (pure, integer, deterministic)

    /// Sum the per-band marginal tax on `grossMinor` across ascending `brackets`. Each band taxes the gross
    /// from its lower bound up to the next bracket's lower bound (or gross) at its `rateBps`.
    static func progressiveTaxMinor(grossMinor: Int64, brackets: [TaxBracket]) -> Int64 {
        guard grossMinor > 0 else { return 0 }
        let sorted = brackets.sorted { $0.lowerBoundMinor < $1.lowerBoundMinor }
        var tax: Int64 = 0
        for (i, bracket) in sorted.enumerated() {
            let lower = bracket.lowerBoundMinor
            guard grossMinor > lower else { break }
            let upper = (i + 1 < sorted.count) ? sorted[i + 1].lowerBoundMinor : grossMinor
            let band = min(grossMinor, upper) - lower
            if band > 0 {
                // M-07: mirror `plannableMinor`/`taxMinor` — checked multiply; on overflow clamp the
                // band's tax to the band itself (marginal rate ≤ 100%), and saturate the running sum.
                let (product, mulOverflow) = band.multipliedReportingOverflow(by: Int64(bracket.rateBps))
                let bandTax = mulOverflow ? band : divideRoundingHalfUp(product, 10_000)
                let (sum, addOverflow) = tax.addingReportingOverflow(bandTax)
                tax = addOverflow ? Int64.max : sum
            }
        }
        return tax
    }

    /// Integer divide, rounding halves up (so 0.5 minor rounds to 1). Guards a zero denominator.
    static func divideRoundingHalfUp(_ numerator: Int64, _ denominator: Int64) -> Int64 {
        guard denominator != 0 else { return 0 }
        return (numerator + denominator / 2) / denominator
    }
}
