// Foreign-transaction-fee tracker: estimate the FX markup/fee baked into foreign-currency spend.
import Foundation

/// A summary of foreign-currency spending and the fee/markup it likely carried, per quote currency.
///
/// "Foreign" = any debit whose currency differs from the user's `homeCurrencyCode`. For each foreign
/// currency we report the total spent (in that currency) and an **estimated fee** in the HOME currency,
/// derived from a user-set fee rate (basis points) applied to the home-converted amount. Everything is
/// integer minor units; the home conversion is explicit via `FXConverter` + the FX book, never implicit.
public struct ForeignFeeSummary: Hashable, Sendable, Identifiable {
    /// The foreign currency this row summarizes.
    public let foreignCurrency: Currency
    public let homeCurrency: Currency
    /// Total foreign spend in the foreign currency.
    public let foreignTotal: Money
    /// Confirmed home debits plus estimates for any unbooked remainder (nil if a rate is missing).
    public let homeEquivalent: Money?
    /// Estimated fee in home currency = homeEquivalent × feeBasisPoints / 10000 (nil if no rate).
    public let estimatedFee: Money?
    /// Number of foreign debits in this currency.
    public let count: Int

    public var id: String { foreignCurrency.code }
}

/// Computes foreign-spend + fee estimates. Pure & Sendable; integer minor units; no implicit FX.
public struct ForeignFeeService: Sendable {

    public init() {}

    /// FX-02: `date` is within `range` compared on **day** boundaries (report calendar), so a range whose
    /// upper bound is stored at midnight still includes every transaction on that last day.
    static func dayInclusiveContains(_ range: ClosedRange<Date>, _ date: Date) -> Bool {
        let cal = ReportingService.reportCalendar
        let lo = cal.startOfDay(for: range.lowerBound)
        let hi = cal.startOfDay(for: range.upperBound)
        let d = cal.startOfDay(for: date)
        return d >= lo && d <= hi
    }

    /// Default foreign-transaction fee assumption: 3.00% (300 basis points), a common card markup. The
    /// user can override per their card in the UI; this is just the seed.
    public static let defaultFeeBasisPoints = 300

    /// Summaries for every foreign currency that appears among `transactions`' debits, largest
    /// home-equivalent (or foreign total when no rate) first. Home-currency debits are excluded.
    ///
    /// - homeCurrency: the user's base currency for the fee estimate.
    /// - feeBasisPoints: the assumed markup (e.g. 300 == 3%).
    /// - book: the FX book used to convert foreign totals back home; a missing pair yields a nil
    ///   `homeEquivalent`/`estimatedFee` rather than a guessed conversion.
    public func summaries(
        transactions: [Transaction],
        homeCurrency: Currency,
        feeBasisPoints: Int = ForeignFeeService.defaultFeeBasisPoints,
        book: FXRateBook = FXRateBook(),
        in dateRange: ClosedRange<Date>? = nil,
        now: Date = Date()
    ) -> [ForeignFeeSummary] {
        let canonicalHome = Currency(code: homeCurrency.code)
        var minorByCode: [String: Int64] = [:]
        var confirmedHome: [String: Int64] = [:]
        var needsConversion: [String: Int64] = [:]
        var countByCode: [String: Int] = [:]
        var currencyByCode: [String: Currency] = [:]
        // FX-02: day-inclusive date filter — a raw `range.contains` drops spending later on the last day
        // when `dateRange.upperBound` is stored at midnight. Compare on day boundaries in the report calendar.
        for tx in transactions where TripBudgetService.includesDebit(tx)
            && (dateRange.map { Self.dayInclusiveContains($0, tx.date) } ?? true) {
            let receipt = tx.originalAmount ?? tx.amount
            let code = receipt.currency.code
            guard code != homeCurrency.code else { continue }
            minorByCode[code] = ReportingService.saturatingAdd(minorByCode[code, default: 0], receipt.amountMinor)
            if tx.amount.currency == canonicalHome {
                confirmedHome[code] = ReportingService.saturatingAdd(confirmedHome[code, default: 0], tx.amount.amountMinor)
            } else {
                needsConversion[code] = ReportingService.saturatingAdd(needsConversion[code, default: 0], receipt.amountMinor)
            }
            countByCode[code, default: 0] += 1
            currencyByCode[code] = receipt.currency
        }

        // FX-31: derive the home currency from its code so the conversion `quoteScale` and the resulting
        // home Money carry the CANONICAL scale (OMR=3, USD=2, …). A passed-in `homeCurrency` may have been
        // resolved with a wrong/decoded scale, which would put every home equivalent/fee off by a power of
        // ten. Compare foreign vs home by code only (scale-agnostic); build home Money from canonicalHome.
        let bp = max(0, feeBasisPoints)
        let summaries: [ForeignFeeSummary] = minorByCode.map { code, minor in
            let foreignCurrency = currencyByCode[code] ?? Currency(code: code)
            let foreignTotal = Money(amountMinor: minor, currency: foreignCurrency)
            var homeEquivalent: Money?
            var estimatedFee: Money?
            let booked = confirmedHome[code, default: 0]
            if let remainder = needsConversion[code] {
                let foreign = Money(amountMinor: remainder, currency: foreignCurrency)
                if let rate = book.resolvedRate(base: code, quote: canonicalHome.code, asOf: now),
                   let estimate = FXConverter.convert(foreign, using: rate, quoteScale: canonicalHome.minorUnitScale) {
                    homeEquivalent = Money(amountMinor: ReportingService.saturatingAdd(booked, estimate.amountMinor),
                                           currency: canonicalHome)
                }
            } else {
                homeEquivalent = Money(amountMinor: booked, currency: canonicalHome)
            }
            if let converted = homeEquivalent {
                // Fee = converted × bp / 10000, rounded half-up. `converted` (a sum of positive debit
                // amounts) and `bp` are both non-negative. FX-12: `converted.amountMinor * bp` can overflow
                // Int64 for very large home totals, which would trap. Guard the multiply and fall back to a
                // 128-bit numerator on overflow so the estimate stays correct instead of crashing.
                let (product, overflow) = converted.amountMinor.multipliedReportingOverflow(by: Int64(bp))
                let feeMinor: Int64
                if !overflow {
                    feeMinor = FXConverter.roundedDivide(product, by: 10_000)
                } else {
                    let (hi, lo) = converted.amountMinor.magnitude.multipliedFullWidth(by: UInt64(bp))
                    if let q = FXConverter.roundedDivide128(high: hi, low: lo, by: 10_000),
                       q <= UInt64(Int64.max) {
                        feeMinor = Int64(q)
                    } else {
                        feeMinor = Int64.max
                    }
                }
                estimatedFee = Money(amountMinor: feeMinor, currency: canonicalHome)
            }
            return ForeignFeeSummary(
                foreignCurrency: foreignCurrency,
                homeCurrency: canonicalHome,
                foreignTotal: foreignTotal,
                homeEquivalent: homeEquivalent,
                estimatedFee: estimatedFee,
                count: countByCode[code] ?? 0
            )
        }

        return summaries.sorted { lhs, rhs in
            let l = lhs.homeEquivalent?.amountMinor ?? lhs.foreignTotal.amountMinor
            let r = rhs.homeEquivalent?.amountMinor ?? rhs.foreignTotal.amountMinor
            return l != r ? l > r : lhs.foreignCurrency.code < rhs.foreignCurrency.code
        }
    }

    /// Combined estimated fee across all foreign currencies, in the home currency (sums the per-currency
    /// estimates that had a rate). Returns zero when nothing could be converted.
    public func totalEstimatedFee(
        transactions: [Transaction],
        homeCurrency: Currency,
        feeBasisPoints: Int = ForeignFeeService.defaultFeeBasisPoints,
        book: FXRateBook = FXRateBook(),
        in dateRange: ClosedRange<Date>? = nil,
        now: Date = Date()
    ) -> Money {
        let total = summaries(transactions: transactions, homeCurrency: homeCurrency,
                              feeBasisPoints: feeBasisPoints, book: book, in: dateRange, now: now)
            .compactMap(\.estimatedFee)
            .reduce(Int64(0)) { $0 + $1.amountMinor }
        return Money(amountMinor: total, currency: homeCurrency)
    }

    // MARK: - NF-074: "Cost of spending abroad" FX report + insight card

    /// A consolidated "cost of spending abroad" report: the per-currency `summaries` rolled up into a
    /// single home-currency view a Reports surface (and a Home insight card) can render directly.
    ///
    /// Everything is integer minor units in the HOME currency; foreign totals are converted via the FX
    /// book only — never an implicit guess. The FX-fee figure is a **heuristic estimate** (a flat
    /// basis-point markup), so `estimatedFee`/`leakageRatio` MUST be presented to the user as an
    /// estimate, and `hasEstimateGaps` flags currencies that had no rate (excluded from the home totals).
    public struct ForeignSpendReport: Hashable, Sendable {
        public let homeCurrency: Currency
        /// The assumed markup used for the estimate, in basis points (e.g. 300 == 3.00%).
        public let feeBasisPoints: Int
        /// Per-currency rows (already sorted largest-first by `summaries`).
        public let perCurrency: [ForeignFeeSummary]
        /// Total foreign spend converted to the home currency (rows without a rate are excluded).
        public let totalSpentHome: Money
        /// Estimated FX markup paid across all foreign spend, in the home currency. HEURISTIC.
        public let estimatedFee: Money
        /// Total foreign debit count across all currencies.
        public let totalCount: Int
        /// True when ≥1 currency had no FX rate, so its spend is NOT reflected in the home totals.
        /// The UI should disclose that the figures are a partial, rate-limited view.
        public let hasEstimateGaps: Bool

        /// Distinct foreign currencies represented.
        public var currencyCount: Int { perCurrency.count }

        /// True when there is anything worth surfacing (any foreign debit at all).
        public var hasForeignSpend: Bool { totalCount > 0 }

        /// Estimated leakage as a fraction of home-converted foreign spend (0...). Returns 0 when nothing
        /// converted. Multiply by 100 for a percentage; this is a derived estimate, label it as such.
        public var leakageRatio: Double {
            let spent = totalSpentHome.amountMinor
            guard spent > 0 else { return 0 }
            return Double(estimatedFee.amountMinor) / Double(spent)
        }
    }

    /// Builds a `ForeignSpendReport` over `transactions` (optionally windowed by `dateRange`).
    /// Reuses `summaries` so the per-currency rows and the rollup never disagree.
    public func report(
        transactions: [Transaction],
        homeCurrency: Currency,
        feeBasisPoints: Int = ForeignFeeService.defaultFeeBasisPoints,
        book: FXRateBook = FXRateBook(),
        in dateRange: ClosedRange<Date>? = nil,
        now: Date = Date()
    ) -> ForeignSpendReport {
        let rows = summaries(transactions: transactions, homeCurrency: homeCurrency,
                             feeBasisPoints: feeBasisPoints, book: book, in: dateRange, now: now)
        // FX-31: rows carry the canonical-scale home currency; the rollup totals must match it so the
        // home-currency scale is consistent between the per-currency view and the summary figures.
        let canonicalHome = Currency(code: homeCurrency.code)

        var spentMinor: Int64 = 0
        var feeMinor: Int64 = 0
        var count = 0
        var hasGaps = false
        for row in rows {
            count += row.count
            if let home = row.homeEquivalent { spentMinor += home.amountMinor } else { hasGaps = true }
            if let fee = row.estimatedFee { feeMinor += fee.amountMinor }
        }

        return ForeignSpendReport(
            homeCurrency: canonicalHome,
            feeBasisPoints: max(0, feeBasisPoints),
            perCurrency: rows,
            totalSpentHome: Money(amountMinor: spentMinor, currency: canonicalHome),
            estimatedFee: Money(amountMinor: feeMinor, currency: canonicalHome),
            totalCount: count,
            hasEstimateGaps: hasGaps
        )
    }

    /// Trip-linked variant: the same report restricted to a trip's date window, so the user sees the
    /// FX cost of one journey. The trip's home currency seeds the rollup unless `homeCurrency` overrides
    /// it. (Trips are linked to transactions by their date window, matching `TripBook.trip(covering:)`.)
    public func report(
        forTrip trip: Trip,
        transactions: [Transaction],
        homeCurrency: Currency? = nil,
        feeBasisPoints: Int = ForeignFeeService.defaultFeeBasisPoints,
        book: FXRateBook = FXRateBook(),
        now: Date = Date()
    ) -> ForeignSpendReport {
        report(
            transactions: transactions,
            homeCurrency: homeCurrency ?? trip.homeCurrency,
            feeBasisPoints: feeBasisPoints,
            book: book,
            in: trip.dateRange,
            now: now
        )
    }

    // MARK: Home insight card text (deterministic; FREE tier — no AI)

    /// Title + detail strings for a Home "≈ Y went to FX markup" insight card, plus a stable id and an
    /// SF Symbol, so the dashboard can build its own card type without importing this service's models.
    /// Returns `nil` when there is no foreign spend or nothing could be converted to a home figure
    /// (a card must never show a placeholder or a guess). The detail is always estimate-labelled.
    public struct InsightCardContent: Hashable, Sendable {
        /// Stable id per insight kind (calm SwiftUI diffing).
        public let id: String
        /// SF Symbol name.
        public let icon: String
        public let title: String
        public let detail: String
    }

    /// Convenience over `report(...)` that yields ready-to-render Home insight-card text, or `nil`.
    public func insightCardContent(
        transactions: [Transaction],
        homeCurrency: Currency,
        feeBasisPoints: Int = ForeignFeeService.defaultFeeBasisPoints,
        book: FXRateBook = FXRateBook(),
        in dateRange: ClosedRange<Date>? = nil,
        now: Date = Date(),
        locale: Locale = .current
    ) -> InsightCardContent? {
        let r = report(transactions: transactions, homeCurrency: homeCurrency,
                       feeBasisPoints: feeBasisPoints, book: book, in: dateRange, now: now)
        return insightCardContent(for: r, locale: locale)
    }

    /// Builds insight-card text from an already-computed report (no recompute). `nil` when there is no
    /// foreign spend or no positive estimated fee to surface. The fee is rendered with
    /// `displayString(locale:)` so Arabic locales get Arabic-Indic digits and correct code placement.
    public func insightCardContent(for report: ForeignSpendReport, locale: Locale = .current) -> InsightCardContent? {
        guard report.hasForeignSpend, report.estimatedFee.amountMinor > 0 else { return nil }
        let feeText = report.estimatedFee.displayString(locale: locale)
        // "≈ {fee} went to FX markup" — the ≈ and "est." make the heuristic nature explicit.
        let titleKey = String(localized: "insight.fx_markup.title")
        let title = titleKey == "insight.fx_markup.title" ? "Cost of spending abroad" : titleKey
        // Format the fee into the localized template; if the key is absent (renders as the raw key,
        // i.e. no "%@") fall back to a literal estimate string so the fee is never dropped.
        let template = String(localized: "insight.fx_markup.detail")
        let detail: String
        if template.contains("%@") {
            detail = String(format: template, feeText)
        } else {
            detail = "≈ \(feeText) est. went to FX markup"
        }
        return InsightCardContent(
            id: "fx_markup_leakage",
            icon: "airplane.departure",
            title: title,
            detail: detail
        )
    }
}
