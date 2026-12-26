// [comp pilot] merge target: iOS App/Ghawazi/Services/MonthEndProjectionService.swift — implemented
//
// Feature #5 — End-of-Month spend projection + weekly/monthly/yearly projection rows.
//
// DETERMINISTIC and FREE: a transparent straight-line run-rate the user can reason about, no AI, no
// opaque model. "Spend" is debits only (credits are income; transfers/ATM moves are excluded), in the
// single dominant spending currency — never any implicit FX, exactly like `ReportingService` /
// `InsightsService` / `CashFlowService`. All figures are integer minor units; presentation converts via
// `Money.displayString`. All bucketing uses `ReportingService.reportCalendar` (Gregorian / Asia-Muscat)
// so a travelling device never shifts a boundary transaction into the wrong month (ACC-22).
//
// This is spend-focused (debits), distinct from `CashFlowService.monthEndProjection` (NET = credits −
// debits) and adds the weekly/monthly/yearly extrapolation ROWS that neither existing service exposes.
// See the file-level note in the merge PR for the reuse relationship with
// `InsightsService.restOfMonthForecast` (item 66), which projects the same month-end spend total.
import Foundation

/// The derived end-of-month spend projection for one currency (feature #5).
///
/// Every amount is in `currency`; an empty / no-spend month yields a fully zeroed result (never a
/// crash) so the UI can render a calm "nothing to project yet" state instead of special-casing nil.
public struct ProjectionResult: Hashable, Sendable {
    /// The dominant spending currency the projection was computed in.
    public let currency: Currency
    /// First instant of the projected month, in the report calendar.
    public let monthStart: Date
    /// Spend so far this month (debits only, `[monthStart, now]`), the run-rate numerator.
    public let monthToDateSpend: Money
    /// Whole days elapsed this month through `now`, inclusive of the current day (so day 1 == 1, never 0).
    public let daysElapsed: Int
    /// Total days in the projected month (28–31).
    public let daysInMonth: Int
    /// Days left in the month (`daysInMonth − daysElapsed`, floored at 0).
    public let daysLeft: Int
    /// Mean spend per elapsed day (`MTD / daysElapsed`, rounds toward zero). The transparent run-rate the
    /// weekly/monthly/yearly rows and the month-total all extrapolate from.
    public let dailyAverage: Money
    /// Projected spend for the whole month at the current run-rate (`dailyAverage × daysInMonth`), never
    /// below what's already been spent (integer rounding can otherwise dip the estimate under `MTD`).
    public let projectedMonthTotal: Money
    /// Expected remaining spend over the days left (`projectedMonthTotal − monthToDateSpend`, ≥ 0).
    public let projectedRemaining: Money
    /// Weekly / monthly / yearly extrapolation of the run-rate (see `ProjectionRow`).
    public let rows: [ProjectionRow]

    /// `true` once there is any spend this month — the UI shows the projection; otherwise an empty state.
    public var hasSpend: Bool { monthToDateSpend.amountMinor > 0 }
    /// `true` on the final day of the month, when the projection has converged onto the actual figure.
    public var isComplete: Bool { daysLeft == 0 }
}

/// One extrapolation row: "at this rate you'd spend `amount` per `label` (`days` days)". Pure data; the
/// `label` is a localized display string and `days` is the canonical period length the run-rate scales by.
public struct ProjectionRow: Hashable, Sendable, Identifiable {
    /// Stable, locale-independent key ("week" / "month" / "year") for SwiftUI diffing and tests.
    public let id: String
    /// Localized display label (e.g. "Per week"). Resolved via `String(localized:)` at compute time.
    public let label: String
    /// The canonical number of days this period spans (week = 7, month = 30, year = 365). Deliberately
    /// canonical, not the real `daysInMonth`, so the three rows stay exactly proportional to each other.
    public let days: Int
    /// The run-rate scaled to this period (`dailyAverage × days`), in the projection's currency.
    public let amount: Money
}

/// Pure analytics for the end-of-month projection (feature #5). Stateless; construct freely
/// (`MonthEndProjectionService()`). Mirrors the currency discipline of `ReportingService` — one currency
/// per result, chosen the same way Reports/Insights pick their default (the first `spendingCurrencies`).
public struct MonthEndProjectionService: Sendable {

    public init() {}

    private let reporting = ReportingService()

    /// Canonical period lengths for the extrapolation rows. Fixed (7 / 30 / 365) so the rows are exactly
    /// proportional regardless of the real month length.
    private enum Period {
        static let week = 7
        static let month = 30
        static let year = 365
    }

    /// The end-of-month spend projection for the month containing `now`, in the dominant spending
    /// currency. Returns `nil` only when there is **no** reportable debit in any currency (nothing to
    /// project); a month with a currency but no spend *this* month yields a zeroed (guarded) result.
    ///
    /// - Parameters:
    ///   - transactions: the full ledger; filtered internally to the dominant currency's debits.
    ///   - now: the reference instant (defaults to the real clock). Determines the month and elapsed days.
    ///   - calendar: the report calendar (pinned Gulf zone) — do not pass `.current`.
    ///   - transferCategoryIds: category ids treated as internal transfers (ATM/CDM/moves), excluded from
    ///     spend so the projection reflects real purchases, not cash movement.
    /// - Note: The "dominant currency" is `spendingCurrencies(in:).first` — the ISO-code-first currency Reports/Home use, not the most-spent currency.
    public func project(
        transactions: [Transaction],
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,
        transferCategoryIds: Set<UUID> = []
    ) -> ProjectionResult? {
        // Dominant currency, picked exactly the way `InsightCards` / Reports pick their default.
        guard let currency = reporting.spendingCurrencies(in: transactions).first,
              let monthInterval = calendar.dateInterval(of: .month, for: now) else {
            return nil
        }
        let monthStart = monthInterval.start
        let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count ?? 30

        // Elapsed days = the calendar day-of-month of `now`, clamped to [1, daysInMonth]. Always ≥ 1, so
        // the run-rate divide can never hit zero (the day-1 guard).
        let dayOfMonth = calendar.component(.day, from: now)
        let daysElapsed = Swift.min(Swift.max(1, dayOfMonth), daysInMonth)
        let daysLeft = Swift.max(0, daysInMonth - daysElapsed)

        // Month-to-date spend: debits only, dominant currency, not excluded/declined/transfer, dated in
        // [monthStart, now] (a future-dated row later in this month is not "spent so far").
        var mtdMinor: Int64 = 0
        for tx in transactions where tx.direction == .debit
            && tx.amount.currency == currency
            && !tx.excludedFromReports
            && tx.status.affectsBalance
            && !ReportingService.isTransfer(tx, transferCategoryIds) {
            guard tx.date >= monthStart, tx.date <= now else { continue }
            // C-03: saturating add, matching the sibling services' overflow discipline (RPT-41) — a plain
            // `+=` traps on Int64 overflow instead of clamping.
            mtdMinor = clampedAdd(mtdMinor, tx.amount.amountMinor)
        }

        // Run-rate. daysElapsed ≥ 1 (guarded above) so this never divides by zero.
        let dailyAverageMinor = mtdMinor / Int64(daysElapsed)
        // Projected month total from the run-rate, floored at what's already spent: integer rounding on
        // `dailyAverage` can otherwise put `dailyAverage × daysInMonth` below `mtdMinor` late in the month.
        let projectedTotalMinor = Swift.max(mtdMinor, scaled(dailyAverageMinor, byDays: daysInMonth))
        let projectedRemainingMinor = projectedTotalMinor - mtdMinor

        let dailyAverage = Money(amountMinor: dailyAverageMinor, currency: currency)

        return ProjectionResult(
            currency: currency,
            monthStart: monthStart,
            monthToDateSpend: Money(amountMinor: mtdMinor, currency: currency),
            daysElapsed: daysElapsed,
            daysInMonth: daysInMonth,
            daysLeft: daysLeft,
            dailyAverage: dailyAverage,
            projectedMonthTotal: Money(amountMinor: projectedTotalMinor, currency: currency),
            projectedRemaining: Money(amountMinor: projectedRemainingMinor, currency: currency),
            rows: projections(dailyAverage: dailyAverage)
        )
    }

    /// Weekly / monthly / yearly extrapolation of a per-day run-rate (feature #5). Each row is
    /// `dailyAverage × days` for the canonical period length, so the three rows stay exactly proportional
    /// (monthly = weekly × 30⁄7, yearly = monthly × 365⁄30). Pure and independent of any month, so a UI
    /// can render these rows from a run-rate alone. Localized labels resolve via `String(localized:)`.
    public func projections(dailyAverage: Money) -> [ProjectionRow] {
        let currency = dailyAverage.currency
        let perDay = dailyAverage.amountMinor
        func row(_ id: String, _ label: String, _ days: Int) -> ProjectionRow {
            ProjectionRow(
                id: id,
                label: label,
                days: days,
                amount: Money(amountMinor: scaled(perDay, byDays: days), currency: currency)
            )
        }
        return [
            row("week", String(localized: "Per week"), Period.week),
            row("month", String(localized: "Per month"), Period.month),
            row("year", String(localized: "Per year"), Period.year),
        ]
    }

    // MARK: - Private

    /// `perDay × days` with an overflow guard (a large baisa run-rate × 365 could in theory wrap Int64);
    /// clamps to the Int64 bound rather than trapping. `days` is always positive, so on overflow the
    /// product's sign matches `perDay` — clamp to `Int64.min` when negative, else `Int64.max` (mirroring
    /// `SpendConcentrationService.sumMinor`). Realistic amounts never reach this — it's belt-and-braces.
    private func scaled(_ perDay: Int64, byDays days: Int) -> Int64 {
        let (product, overflow) = perDay.multipliedReportingOverflow(by: Int64(days))
        guard overflow else { return product }
        return perDay < 0 ? Int64.min : Int64.max
    }

    /// C-03: `a + b` clamped to the Int64 boundary instead of trapping, matching `scaled(_:byDays:)` above
    /// and `SubscriptionSummaryService`/`SpendConcentrationService`'s identical overflow posture.
    private func clampedAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflowed) = a.addingReportingOverflow(b)
        return overflowed ? (b > 0 ? Int64.max : Int64.min) : sum
    }
}
