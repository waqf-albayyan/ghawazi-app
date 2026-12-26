// Currency-safe money value type storing integer minor units; aware that OMR has 3 decimal places.
import Foundation

/// Errors raised by `Money` operations.
public enum MoneyError: Error, Equatable {
    /// An arithmetic op was attempted across two different currencies.
    case currencyMismatch(expected: String, found: String)
    /// A string could not be parsed into a valid amount for the currency.
    case invalidAmountString(String)
    /// An arithmetic operation (add / subtract / parse) overflowed `Int64`.
    /// Money's premise is safe finance arithmetic, so overflow fails gracefully rather than
    /// trapping the process (ACC-20).
    case overflow
}

/// An amount of money stored as **integer minor units** in a specific currency.
///
/// Money is never stored as a floating-point value: `0.1 + 0.2 != 0.3` in `Double`, and finance
/// cannot tolerate that. Instead we store the smallest unit (baisa for OMR, cents for USD) as an
/// `Int64`, and the `Currency` tells us how to interpret it (OMR `1250` minor == `1.250`).
public struct Money: Hashable, Codable, Sendable {
    public let amountMinor: Int64
    public let currency: Currency

    public init(amountMinor: Int64, currency: Currency) {
        // SEC-361: debug-only invariant. A negative minor-unit scale corrupts every
        // scale-dependent path (decimalString padding, major/minor split, direction sign math),
        // which can silently misrepresent an amount. Formatting code already clamps at call
        // sites; this catches a bad Currency at the source in debug/test. Release builds are
        // unchanged — assertions compile out.
        assert(currency.minorUnitScale >= 0, "Currency \(currency.code) has a negative minorUnitScale (\(currency.minorUnitScale))")
        self.amountMinor = amountMinor
        self.currency = currency
    }

    public static func zero(in currency: Currency) -> Money {
        Money(amountMinor: 0, currency: currency)
    }

    public var isZero: Bool { amountMinor == 0 }
    public var isNegative: Bool { amountMinor < 0 }

    /// M-02: `-amountMinor` traps when `amountMinor == Int64.min` (its magnitude has no positive
    /// representation in `Int64`). `BalanceService.saturatingAdd` (ACC-20) can deliberately produce a
    /// saturated `Int64.min`/`.max` balance, and this negation would then crash the moment the UI tried
    /// to render/negate it. Saturate at `Int64.max` instead of trapping, matching ACC-20's philosophy.
    public var negated: Money {
        guard amountMinor != Int64.min else { return Money(amountMinor: Int64.max, currency: currency) }
        return Money(amountMinor: -amountMinor, currency: currency)
    }

    // MARK: - Arithmetic (same-currency only)

    /// Cross-currency arithmetic is a guarded error: converting between currencies needs an FX
    /// rate, which is a deliberate decision, never an implicit one.
    public func adding(_ other: Money) throws -> Money {
        try requireSameCurrency(as: other)
        // ACC-20: report overflow instead of trapping on a long running-balance sum or a
        // malformed oversized amount.
        let (sum, overflowed) = amountMinor.addingReportingOverflow(other.amountMinor)
        guard !overflowed else { throw MoneyError.overflow }
        return Money(amountMinor: sum, currency: currency)
    }

    public func subtracting(_ other: Money) throws -> Money {
        try requireSameCurrency(as: other)
        let (diff, overflowed) = amountMinor.subtractingReportingOverflow(other.amountMinor)
        guard !overflowed else { throw MoneyError.overflow }
        return Money(amountMinor: diff, currency: currency)
    }

    private func requireSameCurrency(as other: Money) throws {
        guard other.currency == currency else {
            throw MoneyError.currencyMismatch(expected: currency.code, found: other.currency.code)
        }
    }

    // MARK: - Parsing

    /// Parse a plain decimal string (e.g. "1.250") into minor units for `currency`.
    ///
    /// Accepts an optional leading sign and up to `currency.minorUnitScale` fractional digits.
    /// More fractional digits than the currency allows is rejected rather than silently rounded —
    /// rounding decisions must be explicit in finance.
    public init(decimalString: String, currency: Currency) throws {
        self = try Money.parse(decimalString, currency: currency).money
    }

    /// Outcome of parsing a decimal string, exposing whether the fractional part was *shorter*
    /// than the currency's scale and therefore right-padded with zeros (ACC-13).
    ///
    /// For OMR (scale 3) a 2-decimal "25.50" parses to 25.500 — which is correct ONLY if the
    /// sender truly meant whole baisa. Because a forwarded SMS can drop the last digit ("7.18"
    /// for "7.186"), callers (bank templates) should treat `fractionWasPadded == true` (with a
    /// non-empty, non-full fraction) as a signal to demote confidence / route to review rather
    /// than storing the padded value as exact.
    public struct ParseResult: Sendable {
        public let money: Money
        /// `true` when a non-empty fraction was given but with fewer digits than `minorUnitScale`,
        /// so it was zero-padded (a potential silent-rounding hazard). A whole-number amount with
        /// no fraction at all (e.g. Alizz "OMR 0") is *not* flagged.
        public let fractionWasPadded: Bool
    }

    /// Normalize Eastern Arabic-Indic (U+0660–0669) and Persian/Urdu (U+06F0–06F9) digits to
    /// ASCII 0-9 (ACC-06). `Character.isNumber` is true for these, but `Int64(_:)` parses ASCII
    /// only — so an Arabic-numeral amount from manual entry or CSV import would pass validation
    /// then fail the parse. Fold them up front, then keep the strict ASCII checks below.
    static func foldDigitsToASCII(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v >= 0x0660, v <= 0x0669 {          // Arabic-Indic ٠..٩
                out.append(Unicode.Scalar(0x0030 + (v - 0x0660))!)
            } else if v >= 0x06F0, v <= 0x06F9 {   // Extended (Persian/Urdu) ۰..۹
                out.append(Unicode.Scalar(0x0030 + (v - 0x06F0))!)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Normalize Arabic decimal / thousands separators and ASCII grouping commas so an
    /// Arabic-native numeric entry ("٢٥٫٥٠٠" or "25٬000٫500") parses (CALC-04). Maps the Arabic
    /// decimal separator U+066B (٫) to `.`, and strips the Arabic thousands separator U+066C (٬)
    /// and the ASCII grouping comma. Digit folding runs first, so only separators remain here.
    /// Confined to the parse path (not `foldDigitsToASCII`) to keep that shared helper digit-only.
    private static func normalizeSeparators(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x066B:                       // Arabic decimal separator ٫ -> "."
                out.append(Unicode.Scalar(0x002E)!)
            case 0x066C, 0x002C:               // Arabic thousands ٬ / ASCII "," grouping -> drop
                continue
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Parse a plain decimal string into minor units, reporting whether the fraction was padded.
    public static func parse(_ decimalString: String, currency: Currency) throws -> ParseResult {
        // ACC-06: fold Arabic-Indic / Persian digits to ASCII before the strict ASCII validation.
        // CALC-04: then normalize Arabic decimal/thousands separators and grouping commas.
        let folded = normalizeSeparators(foldDigitsToASCII(decimalString))
        let trimmed = folded.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw MoneyError.invalidAmountString(decimalString) }

        var body = trimmed
        var negative = false
        if body.hasPrefix("-") { negative = true; body.removeFirst() }
        else if body.hasPrefix("+") { body.removeFirst() }

        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { throw MoneyError.invalidAmountString(decimalString) }

        let intPart = String(parts.first ?? "")
        let fracPart = parts.count == 2 ? String(parts[1]) : ""

        // PARSE-17 / CALC-03: require a non-empty integer part. `"".allSatisfy` is vacuously true,
        // so ".500", ".", "+", "-", and whitespace-only would otherwise parse to a silent 0/0.500
        // instead of being rejected. A leading-dot / bare-sign token is malformed input.
        guard !intPart.isEmpty else { throw MoneyError.invalidAmountString(decimalString) }
        guard intPart.allSatisfy(\.isNumber), fracPart.allSatisfy(\.isNumber) else {
            throw MoneyError.invalidAmountString(decimalString)
        }

        // DOM-30: for a 0-decimal currency (JPY/KRW/…) a source often writes an explicit ".0"/".00".
        // Reject only a fraction that carries a real (non-zero) value; an all-zero fraction is a
        // harmless format artifact and its value (0) is preserved. For non-zero-scale currencies,
        // keep the strict "no more digits than the scale" rule.
        if currency.minorUnitScale == 0 {
            guard fracPart.allSatisfy({ $0 == "0" }) else {
                throw MoneyError.invalidAmountString(decimalString)
            }
        } else {
            guard fracPart.count <= currency.minorUnitScale else {
                throw MoneyError.invalidAmountString(decimalString)
            }
        }

        guard let major = Int64(intPart), major >= 0 else {
            throw MoneyError.invalidAmountString(decimalString)
        }

        let minor: Int64
        var fractionWasPadded = false
        if currency.minorUnitScale == 0 {
            minor = 0
        } else {
            // ACC-13: flag a non-empty fraction shorter than the scale (it gets zero-padded).
            if !fracPart.isEmpty, fracPart.count < currency.minorUnitScale {
                fractionWasPadded = true
            }
            let padded = fracPart.padding(toLength: currency.minorUnitScale, withPad: "0", startingAt: 0)
            guard let value = Int64(padded), value >= 0 else {
                throw MoneyError.invalidAmountString(decimalString)
            }
            minor = value
        }

        // ACC-20: report overflow on the major→minor scale-up and the final add instead of trapping.
        let (scaled, mulOverflow) = major.multipliedReportingOverflow(by: currency.minorUnitsPerMajor)
        guard !mulOverflow else { throw MoneyError.overflow }
        let (total, addOverflow) = scaled.addingReportingOverflow(minor)
        guard !addOverflow else { throw MoneyError.overflow }

        let money = Money(amountMinor: negative ? -total : total, currency: currency)
        return ParseResult(money: money, fractionWasPadded: fractionWasPadded)
    }

    // MARK: - Formatting

    /// The numeric value as a fixed-decimal string: OMR `1250` -> "1.250", USD `1234` -> "12.34".
    ///
    /// This is the **canonical machine value** — always ASCII digits, a `.` separator, no grouping,
    /// no locale. Use `displayString(locale:showCode:)` for anything shown to the user (ACC-08).
    public var decimalString: String {
        let scale = Swift.max(0, currency.minorUnitScale)   // clamped at construction; belt-and-braces
        let factor = currency.minorUnitsPerMajor
        // M-02: `Swift.abs(amountMinor)` traps for `amountMinor == Int64.min` (no positive Int64 can
        // represent its magnitude) — reachable via a saturated balance (`BalanceService.saturatingAdd`,
        // ACC-20) rendered through CSV/VAT exports or the display fallback. `.magnitude` (UInt64) never
        // traps; do the div/mod in UInt64 and only re-sign the final rendered string.
        let absMinor = amountMinor.magnitude
        let factorMagnitude = UInt64(factor)   // factor is 10^scale (scale 0...4), always fits and is > 0
        let major = factorMagnitude > 0 ? absMinor / factorMagnitude : absMinor
        let body: String
        if scale == 0 {
            body = "\(major)"
        } else {
            let minorStr = String(absMinor % factorMagnitude)
            // ACC-19: never pass a negative count to String(repeating:) — guard the pad width so a
            // malformed (decoded) scale can't trap the formatter.
            let padCount = Swift.max(0, scale - minorStr.count)
            let padded = String(repeating: "0", count: padCount) + minorStr
            body = "\(major).\(padded)"
        }
        return amountMinor < 0 ? "-\(body)" : body
    }

    /// The value prefixed with its currency code, e.g. "OMR 1.250".
    ///
    /// NOTE: this is the canonical, non-localized form. For user-facing display prefer
    /// `displayString(locale:showCode:)`, which applies grouping, the locale decimal separator,
    /// Arabic-Indic digits, and correct currency-code placement (ACC-08).
    public func formatted(showCode: Bool = true) -> String {
        showCode ? "\(currency.code) \(decimalString)" : decimalString
    }

    // MARK: - Localized display (ACC-08)

    /// Locale-aware display string for UI surfaces.
    ///
    /// Built on `NumberFormatter` so grouping, the decimal separator, Arabic-Indic numeral
    /// rendering, and currency-code placement follow `locale` — instead of the hand-rolled
    /// Western-digit string above. `minimumFractionDigits == minorUnitScale` so OMR keeps its
    /// three baisa digits regardless of the locale's default.
    ///
    /// - Parameters:
    ///   - locale: target locale (defaults to `.current`).
    ///   - showCode: when `true`, render with the ISO currency code; otherwise plain decimal.
    public func displayString(locale: Locale = .current, showCode: Bool = true) -> String {
        let scale = Swift.max(0, currency.minorUnitScale)
        // The value as a Decimal, exact (no Double rounding): minor / 10^scale.
        let amount = Decimal(amountMinor) / Decimal(sign: .plus, exponent: scale, significand: 1)

        if let s = LRUNumberFormatterCache.shared.format(
            amount: amount,
            locale: locale,
            showCode: showCode,
            currencyCode: currency.code,
            scale: scale
        ) {
            return s
        }
        // Fallback to the canonical machine value if the formatter ever fails.
        return formatted(showCode: showCode)
    }
}

extension Money: Comparable {
    /// Ordering is only meaningful within one currency (there is no implicit FX). Cross-currency
    /// ordering is arbitrary but must be **total and non-trapping**: a single foreign-currency row
    /// in a list that gets `sorted()`/`min()`/`max()` must not crash the process (CALC-02, DOM-16).
    ///
    /// For same-currency operands this is exactly `amountMinor < amountMinor`. For mismatched
    /// currencies we break the tie deterministically on the ISO code, giving a stable, if
    /// financially meaningless, order (callers that need meaningful ordering must partition by
    /// currency first). A debug-only assert still flags cross-currency comparisons at development
    /// time without trapping release builds.
    public static func < (lhs: Money, rhs: Money) -> Bool {
        guard lhs.currency == rhs.currency else {
            assertionFailure(
                "Comparing Money across currencies (\(lhs.currency.code) vs \(rhs.currency.code)); ordering falls back to a currency-code tiebreak — partition by currency for meaningful order."
            )
            return lhs.currency.code < rhs.currency.code
        }
        return lhs.amountMinor < rhs.amountMinor
    }
}
