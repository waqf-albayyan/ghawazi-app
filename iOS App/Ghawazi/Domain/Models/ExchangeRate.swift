// A lightweight, manual/optional FX-rate store: one rate per (base→quote) at a point in time.
import Foundation

/// A single exchange-rate observation: how many minor units of `quote` one MAJOR unit of `base` buys,
/// expressed as an **integer rate in basis-of-1e6** so no `Double` ever enters the money path.
///
/// Money in this app is integer minor units; FX must be just as exact. We store the rate as
/// `rateMicros` = round(rate × 1_000_000). For example USD→OMR ≈ 0.385 ⇒ `rateMicros = 385000`.
/// Conversion is then pure integer arithmetic (see `FXConverter`), with one explicit rounding step
/// the caller can see, never a hidden floating-point drift.
///
/// Rates are **manual or optional**: the user types them, or an optional refresh fills them — the app
/// never *requires* a network to function. An unset pair simply means "no conversion available", which
/// the UI surfaces honestly rather than guessing.
public struct ExchangeRate: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// ISO code of the currency being priced (1 major unit of this).
    public let base: String
    /// ISO code the price is expressed in.
    public let quote: String
    /// rate × 1_000_000, as an integer. `385000` == 0.385 quote per 1 base.
    public let rateMicros: Int64
    /// When this rate was observed/entered. Lets `FXRateStore` pick the freshest, and the history chart
    /// plot a series.
    public let asOf: Date
    /// Where the rate came from — manual entry vs an optional refresh. Display + trust signal only.
    public let source: Source

    public enum Source: String, Codable, Sendable {
        case manual
        case refreshed
    }

    public static let microsPerUnit: Int64 = 1_000_000

    public init(
        id: UUID = UUID(),
        base: String,
        quote: String,
        rateMicros: Int64,
        asOf: Date = Date(),
        source: Source = .manual
    ) {
        self.id = id
        self.base = base.uppercased()
        self.quote = quote.uppercased()
        self.rateMicros = rateMicros
        self.asOf = asOf
        self.source = source
    }

    /// Build a rate from a human decimal string (e.g. "0.385"), folding Arabic-Indic digits and
    /// rejecting malformed input. Returns `nil` on a non-numeric or negative value — the caller routes
    /// that to a validation message rather than storing a garbage rate.
    public init?(base: String, quote: String, decimalRate: String, asOf: Date = Date(), source: Source = .manual) {
        guard let micros = ExchangeRate.parseMicros(decimalRate), micros > 0 else { return nil }
        self.init(id: UUID(), base: base, quote: quote, rateMicros: micros, asOf: asOf, source: source)
    }

    /// The pair as a canonical "BASE/QUOTE" key, used to group history and dedupe.
    public var pairKey: String { "\(base)/\(quote)" }

    /// The rate as a `Double` — for DISPLAY/charting only, never for converting money (use `FXConverter`).
    public var displayRate: Double { Double(rateMicros) / Double(ExchangeRate.microsPerUnit) }

    /// Parse a decimal string into micros (rate × 1e6) with exact integer scaling. Folds Arabic-Indic /
    /// Persian digits first (reusing `Money.foldDigitsToASCII`), accepts at most 6 fractional digits, and
    /// rejects anything else. Returns `nil` for malformed/negative input.
    public static func parseMicros(_ s: String) -> Int64? {
        let trimmed = Money.foldDigitsToASCII(s).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }
        var body = trimmed
        if body.hasPrefix("+") { body.removeFirst() }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let intPart = String(parts.first ?? "")
        let fracPart = parts.count == 2 ? String(parts[1]) : ""
        // Require at least one digit somewhere: a lone ".", "+", "+." or "" would otherwise parse to 0
        // (both parts vacuously satisfy `.isNumber`), masking malformed input as a valid "zero rate".
        guard !(intPart.isEmpty && fracPart.isEmpty) else { return nil }
        guard intPart.allSatisfy(\.isNumber), fracPart.allSatisfy(\.isNumber) else { return nil }
        guard fracPart.count <= 6 else { return nil }
        guard let major = Int64(intPart.isEmpty ? "0" : intPart) else { return nil }
        let padded = fracPart.padding(toLength: 6, withPad: "0", startingAt: 0)
        guard let frac = Int64(padded.isEmpty ? "0" : padded) else { return nil }
        let (scaled, mul) = major.multipliedReportingOverflow(by: microsPerUnit)
        guard !mul else { return nil }
        let (total, add) = scaled.addingReportingOverflow(frac)
        guard !add else { return nil }
        // M-05: bound the parsed rate to a sane maximum. Without this, an absurd-but-`Int64`-safe entry
        // (e.g. a rate literal like "5000000000000") produces a `rateMicros` large enough that
        // `FXRateBook.resolve`'s inverse-derivation path (or `roundedDivide`) can trap. No real FX rate
        // is remotely close to 1e9 (micros 1e15); reject rather than silently accept.
        let maxMicros: Int64 = 1_000_000_000_000_000   // 1e15 micros == a rate of 1e9 per unit
        guard total <= maxMicros else { return nil }
        return total
    }
}

/// Converts `Money` between currencies using an `ExchangeRate`, in exact integer arithmetic.
///
/// There is **no implicit FX** anywhere else in the app (Money/ReportingService refuse cross-currency
/// math); conversion is always a deliberate call through this type, so the rounding is visible and the
/// rate that produced a figure is auditable. Pure & Sendable.
public enum FXConverter {

    /// Convert `amount` (in `rate.base`) into `rate.quote`. Returns `nil` if `amount`'s currency doesn't
    /// match the rate's base — refusing to silently convert the wrong pair.
    ///
    /// Math (all integer): minorQuote = round( amountMinorBase × rateMicros × 10^quoteScale
    ///                                          ÷ (10^baseScale × microsPerUnit) ).
    /// We compute the numerator, then a single round-half-up division, so the only rounding is explicit.
    public static func convert(_ amount: Money, using rate: ExchangeRate, quoteScale: Int) -> Money? {
        guard rate.rateMicros > 0, amount.currency.code == rate.base else { return nil }
        // Clamp both scales into the valid ISO range before any 10^scale math: a decoded/corrupt
        // `quoteScale` far above 4 would otherwise overflow `pow10`. `Currency` re-clamps too, but we
        // must clamp the value that feeds `pow10` here, not rely on the constructed currency's copy.
        let safeQuoteScale = Currency.clampScale(quoteScale)
        let quoteCurrency = Currency(code: rate.quote, minorUnitScale: safeQuoteScale)
        let baseScale = Currency.clampScale(amount.currency.minorUnitScale)

        // numerator = amountMinor × rateMicros × 10^quoteScale
        guard let pow10Quote = pow10(safeQuoteScale), let pow10Base = pow10(baseScale) else { return nil }
        // denominator = 10^baseScale × microsPerUnit
        let denom = pow10Base.multipliedReportingOverflow(by: ExchangeRate.microsPerUnit)
        guard !denom.overflow, denom.partialValue != 0 else { return nil }

        // Compute in a 128-bit intermediate so realistic large balances (e.g. ~100M rial ⇒
        // amountMinor ≈ 1e11) don't silently overflow Int64 mid-multiply and return nil.
        let magnitude = amount.amountMinor.magnitude
        let (hi1, lo1) = magnitude.multipliedFullWidth(by: rate.rateMicros.magnitude)
        let (hi2, loLow) = lo1.multipliedFullWidth(by: pow10Quote.magnitude)
        // Accumulate high partials: total = hi1·2^64·pow10Quote + hi2·2^64 + loLow.
        // hi1·pow10Quote contributes to the high word; guard its overflow up front.
        let (hiCross, hiCrossOv) = hi1.multipliedReportingOverflow(by: pow10Quote.magnitude)
        guard !hiCrossOv else { return nil }
        let (numHi, numHiOv) = hiCross.addingReportingOverflow(hi2)
        guard !numHiOv else { return nil }

        guard let quotient = roundedDivide128(high: numHi, low: loLow, by: denom.partialValue.magnitude) else { return nil }
        guard quotient <= UInt64(Int64.max) else { return nil }
        let signed = Int64(quotient)
        let result = amount.amountMinor < 0 ? -signed : signed
        return Money(amountMinor: result, currency: quoteCurrency)
    }

    /// Round-half-up integer division that handles negatives symmetrically (away from zero on .5).
    static func roundedDivide(_ numerator: Int64, by denominator: Int64) -> Int64 {
        guard denominator != 0 else { return 0 }
        let neg = (numerator < 0) != (denominator < 0)
        let n = abs(numerator), d = abs(denominator)
        let q = n / d
        let r = n % d
        // M-05: `r * 2` traps once `r > Int64.max / 2` — reachable from `FXRateBook.resolve`'s inverse
        // path with a large user-entered `rateMicros` (`d` here). `r >= d - r` is the same "round up on
        // r ≥ d/2" test (2r ≥ d ⟺ r ≥ d − r) computed without ever doubling `r`, so it can't overflow.
        let rounded = (r >= d - r) ? q + 1 : q
        return neg ? -rounded : rounded
    }

    /// Round-half-up division of a 128-bit unsigned numerator (`high`·2^64 + `low`) by a 64-bit
    /// divisor. Returns `nil` if the quotient doesn't fit in 64 bits (divisor 0 or genuine overflow).
    /// Used by `convert` so large conversions don't overflow the Int64 numerator.
    static func roundedDivide128(high: UInt64, low: UInt64, by divisor: UInt64) -> UInt64? {
        guard divisor != 0 else { return nil }
        // Quotient must fit in 64 bits: requires high < divisor.
        guard high < divisor else { return nil }
        let (q, r) = divisor.dividingFullWidth((high: high, low: low))
        // Round half-up: bump when remainder·2 >= divisor. Compare r vs divisor/2 to avoid overflow.
        let half = divisor / 2
        let roundUp = r > half || (r == half && divisor % 2 == 0)
        if roundUp {
            let (bumped, ov) = q.addingReportingOverflow(1)
            guard !ov else { return nil }
            return bumped
        }
        return q
    }

    /// 10^exp as an `Int64`, or `nil` on overflow. The multiply is guarded so a large (corrupt) `exp`
    /// fails the conversion instead of trapping/wrapping.
    static func pow10(_ exp: Int) -> Int64? {
        guard exp > 0 else { return 1 }
        var acc: Int64 = 1
        for _ in 0..<exp {
            let (next, overflow) = acc.multipliedReportingOverflow(by: 10)
            guard !overflow else { return nil }
            acc = next
        }
        return acc
    }
}
