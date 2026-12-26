// Task 125 — Mileage / per-diem reimbursement maths. Pure, deterministic, integer-only: given a per-km
// rate and a per-day rate (both integer minor units), compute the reimbursable amount for a `MileageEntry`
// or total a log. No Double money anywhere — distance is integer metres, rates are integer minor units.
import Foundation

/// Reimbursement rates for mileage and per-diem, in integer minor units of one currency.
public struct ReimbursementRates: Hashable, Sendable, Codable {
    /// Rate per kilometre, in minor units (e.g. OMR 0.150/km == 150 baisa == `150`).
    public let perKilometreMinor: Int64
    /// Rate per per-diem day, in minor units (e.g. OMR 20.000/day == `20000`).
    public let perDiemDayMinor: Int64
    public let currencyCode: String

    public init(perKilometreMinor: Int64, perDiemDayMinor: Int64, currencyCode: String) {
        self.perKilometreMinor = Swift.max(0, perKilometreMinor)
        self.perDiemDayMinor = Swift.max(0, perDiemDayMinor)
        self.currencyCode = currencyCode.uppercased()
    }

    public var currency: Currency { Currency(code: currencyCode) }
}

/// Pure mileage / per-diem reimbursement calculator.
public struct MileagePerDiemCalculator: Sendable {

    public init() {}

    /// Round-half-up integer division (reused convention from `VATCalculator`).
    static func divideRoundingHalfUp(_ a: Int64, _ b: Int64) -> Int64 {
        guard b != 0 else { return 0 }
        let negative = (a < 0) != (b < 0)
        let absA = Swift.abs(a), absB = Swift.abs(b)
        // Quotient/remainder separately so the round-half-up bump never overflows near Int64.max
        // (avoids the pre-division `absA + absB/2` add). Mirrors FXConverter.roundedDivide.
        var q = absA / absB
        let r = absA % absB
        if r * 2 >= absB { q += 1 }
        return negative ? -q : q
    }

    /// The reimbursable amount for a distance + per-diem days at `rates`:
    ///   mileage = round(metres * perKmRate / 1000)   (rate is per KM; distance is in metres)
    ///   perDiem = days * perDiemDayRate
    /// Returns `Money` in the rates' currency. Does not mutate the entry — the caller decides whether to
    /// store the result into `MileageEntry.amountMinor`.
    public func reimbursement(distanceMetres: Int64, perDiemDays: Int, rates: ReimbursementRates) -> Money {
        // All operands are non-negative (distance/days clamped here, rates clamped in init), so overflow
        // saturates to Int64.max rather than trapping on extreme input.
        let mileageProduct = Self.saturatingMultiply(Swift.max(0, distanceMetres), rates.perKilometreMinor)
        let mileageMinor = Self.divideRoundingHalfUp(mileageProduct, 1000)
        let perDiemMinor = Self.saturatingMultiply(Int64(Swift.max(0, perDiemDays)), rates.perDiemDayMinor)
        let sum = mileageMinor.addingReportingOverflow(perDiemMinor)
        return Money(amountMinor: sum.overflow ? Int64.max : sum.partialValue, currency: rates.currency)
    }

    /// Non-negative Int64 multiply that saturates to `Int64.max` on overflow instead of trapping.
    static func saturatingMultiply(_ a: Int64, _ b: Int64) -> Int64 {
        let product = a.multipliedReportingOverflow(by: b)
        return product.overflow ? Int64.max : product.partialValue
    }

    /// Convenience over an entry (uses the entry's own distance + days).
    public func reimbursement(for entry: MileageEntry, rates: ReimbursementRates) -> Money {
        reimbursement(distanceMetres: entry.distanceMetres, perDiemDays: entry.perDiemDays, rates: rates)
    }

    /// Totals for a mileage log in ONE currency (entries in other currencies are ignored — no implicit FX).
    /// Sums the entries' STORED `amountMinor` (the claim of record), plus total distance and per-diem days.
    public func totals(for entries: [MileageEntry], currency: Currency) -> MileageTotals {
        var amountMinor: Int64 = 0
        var metres: Int64 = 0
        var perDiemDays = 0
        var count = 0
        var otherCurrencyCount = 0
        for e in entries {
            guard e.currencyCode == currency.code else {
                otherCurrencyCount += 1
                continue
            }
            amountMinor += e.amountMinor
            metres += e.distanceMetres
            perDiemDays += e.perDiemDays
            count += 1
        }
        return MileageTotals(
            currency: currency,
            total: Money(amountMinor: amountMinor, currency: currency),
            totalDistanceMetres: metres,
            totalPerDiemDays: perDiemDays,
            entryCount: count,
            otherCurrencyEntryCount: otherCurrencyCount
        )
    }
}

/// Aggregated mileage-log totals for one currency.
public struct MileageTotals: Hashable, Sendable {
    public let currency: Currency
    public let total: Money
    public let totalDistanceMetres: Int64
    public let totalPerDiemDays: Int
    public let entryCount: Int
    /// Entries whose currency differs from `currency` and were therefore excluded from `total`.
    /// The UI can disclose these so the header total doesn't silently under-report the log.
    public let otherCurrencyEntryCount: Int

    public init(
        currency: Currency,
        total: Money,
        totalDistanceMetres: Int64,
        totalPerDiemDays: Int,
        entryCount: Int,
        otherCurrencyEntryCount: Int = 0
    ) {
        self.currency = currency
        self.total = total
        self.totalDistanceMetres = totalDistanceMetres
        self.totalPerDiemDays = totalPerDiemDays
        self.entryCount = entryCount
        self.otherCurrencyEntryCount = otherCurrencyEntryCount
    }

    public var totalDistanceKilometres: Double { Double(totalDistanceMetres) / 1000 }
    public var isEmpty: Bool { entryCount == 0 }
    /// True when the log contains entries in currencies other than `currency` that are excluded from `total`.
    public var hasOtherCurrencies: Bool { otherCurrencyEntryCount > 0 }
}
