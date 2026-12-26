// [comp pilot] merge target: iOS App/Ghawazi/Services/BudgetRunwayService.swift — implemented
//
// Feature #6 — Budget Runway (premium). The pace half of budgeting: is this period's spend running
// AHEAD of, ON, or FASTER-than the straight cap-paced "ideal" line?
//
// DETERMINISTIC and PURE — no `Double` money, no FX, no AI, no store reads. Inputs are plain scalars
// (effective cap, spent-to-date, the period window, `now`, the currency) so it composes with the
// persisted budget base (NF-060) once that lands without a signature change — exactly the discipline of
// `BudgetEngine` / `MonthEndProjectionService`. Every amount stays integer minor units of ONE currency;
// presentation converts via `Money.displayString`. The premium gate is the CALLER's; this stays a
// testable value type.
//
// The "ideal line" is the straight line from (periodStart, 0) to (periodEnd, effectiveCap): the pace at
// which the cap is spent evenly across the period. `idealAtToday` is that line linearly interpolated at
// `now`. Spending strictly above it is `overspending`; comfortably below it is `aheadOfBudget`; at or
// near it is `onTrack`. `projectedEndMinor` extrapolates the current run-rate to the period end (a
// transparent straight-line projection the user can reason about, like `MonthEndProjectionService`).
import Foundation

/// How this period's spend is pacing against the straight cap-paced ideal line.
///
/// `overspending` is, by definition, `spentToDate > idealAtToday` (strictly). `aheadOfBudget` is
/// COMFORTABLY under the line (more than a small tolerance band below it). Everything between — on the
/// line or a hair under it — is `onTrack`. String raw values are stable for tests/diffing.
public enum RunwayPace: String, CaseIterable, Hashable, Sendable {
    /// Spend is at or just under the ideal line — pacing to finish within cap.
    case onTrack
    /// Spend is comfortably below the ideal line — pacing to finish well under cap.
    case aheadOfBudget
    /// Spend is above the ideal line — pacing to blow the cap if the rate holds.
    case overspending

    /// The only pace that warrants the calm warning banner.
    public var isOverspending: Bool { self == .overspending }
}

/// One plotted point on a runway series: a date and the cumulative minor-unit amount at that date.
///
/// Maps the described `(Date, Money)` pair to a value type (chart-friendly, `Hashable`, no tuple-array
/// awkwardness). `amount` rehydrates the `Money` on demand so the point stays a pure scalar carrier.
public struct RunwayPoint: Hashable, Sendable {
    public let date: Date
    public let amountMinor: Int64
    public let currency: Currency

    public init(date: Date, amountMinor: Int64, currency: Currency) {
        self.date = date
        self.amountMinor = amountMinor
        self.currency = currency
    }

    public var amount: Money { Money(amountMinor: amountMinor, currency: currency) }
}

/// The derived runway for one budget period (feature #6). Every amount is in `currency`; a degenerate
/// window (end ≤ start) or a zero cap yields a guarded, non-crashing result the UI can render calmly.
public struct RunwayModel: Hashable, Sendable {
    public let currency: Currency
    /// First instant of the period.
    public let periodStart: Date
    /// Last instant of the period.
    public let periodEnd: Date
    /// The reference "now", clamped into `[periodStart, periodEnd]` for plotting.
    public let now: Date

    /// The effective per-period cap (base cap plus any rollover carry — the CALLER passes
    /// `Budget.effectiveCapMinor`). Always ≥ 0.
    public let effectiveCapMinor: Int64
    /// Spend booked so far this period (debits, in `currency`), as computed by the caller.
    public let spentToDateMinor: Int64
    /// The ideal line interpolated at `now`: `effectiveCap × elapsedFraction`, clamped `[0, cap]`.
    public let idealAtTodayMinor: Int64
    /// Straight-line projection of the whole-period spend if the current run-rate holds
    /// (`spentToDate ÷ elapsedFraction`). Equals `spentToDate` at (or past) period end.
    public let projectedEndMinor: Int64
    public let pace: RunwayPace

    /// The ideal line as two points: `(periodStart, 0)` → `(periodEnd, effectiveCap)`. Charts draws the
    /// straight cap-paced line between them.
    public let idealLine: [RunwayPoint]
    /// The single "you are here" point: `(now-clamped, spentToDate)`.
    public let actualPoint: RunwayPoint
    /// Cumulative actual spend per day, when the caller supplies a per-day series (else empty). Anchored
    /// at `(periodStart, 0)` and monotonically summed — the solid actual curve to plot against `idealLine`.
    public let cumulativeActual: [RunwayPoint]

    // MARK: - Derived money conveniences (all same-currency, integer minor units)

    public var effectiveCap: Money { Money(amountMinor: effectiveCapMinor, currency: currency) }
    public var spentToDate: Money { Money(amountMinor: spentToDateMinor, currency: currency) }
    public var idealAtToday: Money { Money(amountMinor: idealAtTodayMinor, currency: currency) }
    public var projectedEnd: Money { Money(amountMinor: projectedEndMinor, currency: currency) }

    /// Signed remaining (`cap − spent`); negative once overspent.
    public var remainingMinor: Int64 { effectiveCapMinor - spentToDateMinor }
    public var remaining: Money { Money(amountMinor: remainingMinor, currency: currency) }
    /// Room still under the cap, floored at 0 (the "Left" stat).
    public var leftMinor: Int64 { Swift.max(0, remainingMinor) }
    public var left: Money { Money(amountMinor: leftMinor, currency: currency) }
    /// Spend already beyond the cap, floored at 0 (the "Over" stat).
    public var overMinor: Int64 { Swift.max(0, spentToDateMinor - effectiveCapMinor) }
    public var over: Money { Money(amountMinor: overMinor, currency: currency) }

    /// `true` once spend has passed the cap (distinct from `pace == .overspending`, which compares to the
    /// ideal line at `now`, not the whole-period cap).
    public var isOverBudget: Bool { spentToDateMinor > effectiveCapMinor }
    /// `true` when the projected whole-period spend would exceed the cap if the current rate holds.
    public var projectedToExceedCap: Bool { projectedEndMinor > effectiveCapMinor }
}

/// Pure analytics for the budget runway (feature #6). Stateless; construct freely
/// (`BudgetRunwayService()`). All arithmetic is integer minor units of the passed `currency`.
public struct BudgetRunwayService: Sendable {

    public init() {}

    /// Tolerance band (as a fraction of the cap) under the ideal line within which spend still reads as
    /// `onTrack` rather than `aheadOfBudget`. 1/20 == 5% of cap. Kept ≥ 1 baisa so a zero-cap budget can
    /// never spuriously report "ahead".
    private static let aheadBandDivisor: Int64 = 20

    /// Build the runway for one budget period.
    ///
    /// - Parameters:
    ///   - effectiveCapMinor: the effective per-period cap (base + carry); negatives are floored to 0.
    ///   - spentToDateMinor: spend booked so far this period, in `currency` (the caller computes this,
    ///     e.g. via `BudgetEngine.spent(in:currency:transactions:)`).
    ///   - periodStart / periodEnd: the period window (from `BudgetEngine.periodWindow`). A degenerate
    ///     window (`end ≤ start`) is treated as already complete (elapsed fraction = 1).
    ///   - now: the reference instant; clamped into `[periodStart, periodEnd]` for the plotted point.
    ///   - currency: the single budget currency (no implicit FX).
    ///   - perDaySpendMinor: optional per-day spend `(date, minor)`; when given, a cumulative actual
    ///     series is produced (anchored at `(start, 0)`), otherwise `cumulativeActual` is empty.
    public func runway(
        effectiveCapMinor: Int64,
        spentToDateMinor: Int64,
        periodStart: Date,
        periodEnd: Date,
        now: Date = Date(),
        currency: Currency = .omr,
        perDaySpendMinor: [(date: Date, amountMinor: Int64)]? = nil
    ) -> RunwayModel {
        let cap = Swift.max(0, effectiveCapMinor)
        let spent = spentToDateMinor

        // Elapsed fraction of the period, clamped to [0, 1]. A degenerate/backwards window reads as
        // complete (frac = 1) so a bad boundary never divides by zero or plots outside the axis.
        let total = periodEnd.timeIntervalSince(periodStart)
        let elapsed = now.timeIntervalSince(periodStart)
        let frac: Double = total > 0 ? Swift.min(1, Swift.max(0, elapsed / total)) : 1

        // The ideal line at `now`: cap × frac, rounded, clamped to [0, cap]. Guard the Double→Int64 cast
        // (a `cap` near `Int64.max` would otherwise trap on the conversion) the same way `safeDivide` does.
        let idealRaw = (Double(cap) * frac).rounded()
        let idealScaled: Int64 = idealRaw >= Double(Int64.max) ? Int64.max
            : idealRaw <= Double(Int64.min) ? Int64.min : Int64(idealRaw)
        let idealAtToday = Swift.min(cap, Swift.max(0, idealScaled))

        // Run-rate projection to period end. frac == 0 (now ≤ start) → can't extrapolate, so the projected
        // total is just what's been spent; frac == 1 (now ≥ end) → spent already IS the whole period.
        let projectedEnd = frac > 0 ? Self.safeDivide(spent, by: frac) : spent

        let pace = Self.pace(spent: spent, ideal: idealAtToday, cap: cap)

        let nowClamped = Self.clamp(now, low: periodStart, high: periodEnd)
        let idealLine = [
            RunwayPoint(date: periodStart, amountMinor: 0, currency: currency),
            RunwayPoint(date: periodEnd, amountMinor: cap, currency: currency),
        ]
        let actualPoint = RunwayPoint(date: nowClamped, amountMinor: spent, currency: currency)
        let cumulative = Self.cumulativeSeries(
            perDaySpendMinor, periodStart: periodStart, currency: currency
        )

        return RunwayModel(
            currency: currency,
            periodStart: periodStart,
            periodEnd: periodEnd,
            now: nowClamped,
            effectiveCapMinor: cap,
            spentToDateMinor: spent,
            idealAtTodayMinor: idealAtToday,
            projectedEndMinor: projectedEnd,
            pace: pace,
            idealLine: idealLine,
            actualPoint: actualPoint,
            cumulativeActual: cumulative
        )
    }

    // MARK: - Pace

    /// The pace bucket for `spent` vs the ideal-at-today `ideal`, given the period `cap`.
    ///
    /// - `spent > ideal`  → `.overspending` (strict, per the feature definition).
    /// - `ideal − spent ≥ band` → `.aheadOfBudget` (comfortably under the line).
    /// - otherwise (on the line, or a hair under it) → `.onTrack`.
    static func pace(spent: Int64, ideal: Int64, cap: Int64) -> RunwayPace {
        if spent > ideal { return .overspending }
        let band = Swift.max(1, Swift.max(0, cap) / aheadBandDivisor)
        return (ideal - spent) >= band ? .aheadOfBudget : .onTrack
    }

    // MARK: - Cumulative series

    /// Running-sum the optional per-day spend into a cumulative `[RunwayPoint]`, in date order, anchored
    /// at `(periodStart, 0)` (the anchor is dropped when a day already sits on `periodStart`, so the
    /// series never carries two points at the same x). Empty when no per-day data is supplied.
    static func cumulativeSeries(
        _ perDay: [(date: Date, amountMinor: Int64)]?,
        periodStart: Date,
        currency: Currency
    ) -> [RunwayPoint] {
        guard let perDay, !perDay.isEmpty else { return [] }
        let sorted = perDay.sorted { $0.date < $1.date }
        var running: Int64 = 0
        var points: [RunwayPoint] = []
        points.reserveCapacity(sorted.count + 1)
        for day in sorted {
            let (sum, overflow) = running.addingReportingOverflow(day.amountMinor)
            running = overflow ? (day.amountMinor >= 0 ? Int64.max : Int64.min) : sum
            points.append(RunwayPoint(date: day.date, amountMinor: running, currency: currency))
        }
        // Anchor the curve at the period start so it visibly climbs from zero — unless the first day is
        // already at (or before) the start, in which case an anchor would duplicate the x.
        if let first = points.first, first.date > periodStart {
            points.insert(RunwayPoint(date: periodStart, amountMinor: 0, currency: currency), at: 0)
        }
        return points
    }

    // MARK: - Numeric helpers

    /// `value ÷ fraction` rounded to `Int64`, clamped instead of trapping on overflow (a tiny fraction
    /// early in the period can otherwise scale a large spend past `Int64`). `fraction` is > 0 at call sites.
    static func safeDivide(_ value: Int64, by fraction: Double) -> Int64 {
        guard fraction > 0 else { return value }
        let raw = (Double(value) / fraction).rounded()
        if raw >= Double(Int64.max) { return Int64.max }
        if raw <= Double(Int64.min) { return Int64.min }
        return Int64(raw)
    }

    /// Clamp `date` into `[low, high]`; if the window is backwards (`high < low`) fall back to `low`.
    static func clamp(_ date: Date, low: Date, high: Date) -> Date {
        guard high >= low else { return low }
        if date < low { return low }
        if date > high { return high }
        return date
    }
}
