// Phase 8 insights & "wrapped" analytics: monthly money story, year-in-review, category trends,
// growing/shrinking movers, rest-of-month forecast, savings rate, and personal-baseline comparison.
//
// Pure, Sendable, per-currency, integer-minor-units — the exact discipline `ReportingService` uses.
// The caller passes the data, this struct does the arithmetic, so every figure is trivially unit-
// testable and reusable on Android. "Spend" means debits only; credits are income. All bucketing
// agrees on `ReportingService.reportCalendar` (Gregorian / Asia-Muscat / week starts Saturday) so a
// travelling device never shifts a boundary transaction into the wrong month (ACC-22).
import Foundation

/// One month's worth of derived facts for the "Monthly money story" (item 62), in **one currency**.
///
/// Everything is integer minor units; presentation converts. `monthStart` is the first instant of the
/// month in the report calendar. A month with no spend yields zeros (never a crash) so the UI can show
/// a calm empty story rather than special-casing nil.
public struct MonthlyStory: Hashable, Sendable {
    public let currency: Currency
    /// First instant of the covered month, in the report calendar.
    public let monthStart: Date
    public let totalSpent: Money
    public let totalIncome: Money
    /// Net = income − spend (can be negative). The headline "you saved / overspent" figure.
    public let net: Money
    public let transactionCount: Int
    /// Distinct calendar days that had any debit — the "you spent on N days" line.
    public let activeSpendingDays: Int
    /// Mean spend per active day (0 when no active days).
    public let averagePerActiveDay: Money
    /// The category the user spent the most in this month, with its total (nil when no spend).
    public let topCategory: CategorySpend?
    /// The single biggest debit this month (nil when no spend) — drives the "biggest purchase" line.
    public let biggestPurchase: Money?
    /// Savings rate for the month (see `SavingsRate`). Nil when there was no income.
    public let savingsRate: SavingsRate?
    /// % change in spend vs the same figure last month (nil when last month had no spend).
    public let spendChangeVsPreviousMonth: Double?

    public var isEmpty: Bool { transactionCount == 0 }
}

/// Savings-rate indicator (item 67): `(income − spend) / income`, clamped sensibly.
///
/// Computed in integer minor units then expressed as a `Double` in 0…1 for display. A negative rate
/// (spent more than earned) is preserved (not clamped to 0) so the UI can warn honestly; only the
/// "no income" case is modelled as `nil` upstream, because a rate over zero income is undefined.
public struct SavingsRate: Hashable, Sendable {
    public let currency: Currency
    public let income: Money
    public let spend: Money
    /// income − spend (may be negative).
    public let saved: Money
    /// saved / income, in fractional form (e.g. 0.25 == 25%). May be negative when overspending.
    public let rate: Double

    /// `true` when the user spent more than they earned in the window.
    public var isNegative: Bool { saved.amountMinor < 0 }
}

/// A single category's movement between two windows (items 64/65): its spend now, its spend in the
/// comparison window, the signed delta, and a fractional change for ranking growers/shrinkers.
public struct CategoryMovement: Hashable, Sendable, Identifiable {
    public let categoryId: UUID?
    public let currency: Currency
    /// Spend in the recent (current) window.
    public let current: Money
    /// Spend in the comparison (previous) window.
    public let previous: Money
    /// current − previous (positive == growing, negative == shrinking).
    public let delta: Money
    /// delta / previous as a fraction (e.g. +0.5 == +50%). `nil` when `previous` is zero (a brand-new
    /// category has no finite % change — the UI shows "new" instead of a misleading ∞%).
    public let changeFraction: Double?

    public var id: String { categoryId?.uuidString ?? "uncategorized" }
    public var isNew: Bool { previous.amountMinor == 0 && current.amountMinor > 0 }
    public var isGrowing: Bool { delta.amountMinor > 0 }
    public var isShrinking: Bool { delta.amountMinor < 0 }
}

/// A category's spend over a run of consecutive months — the data behind a trend sparkline (item 64).
/// `points` are chronological (oldest → newest) and contiguous (zero-filled gaps), so a sparkline is
/// honest and comparable across categories.
public struct CategoryTrend: Hashable, Sendable, Identifiable {
    public let categoryId: UUID?
    public let currency: Currency
    /// Per-month spend in minor units, oldest first. Always `months` long.
    public let points: [Int64]

    public var id: String { categoryId?.uuidString ?? "uncategorized" }
    public var peak: Int64 { points.max() ?? 0 }
    public var latest: Int64 { points.last ?? 0 }
    public var total: Int64 { points.reduce(0, +) }
}

/// Rest-of-month forecast (item 66): projects month-end spend from the run-rate so far.
///
/// `projected = spentSoFar / elapsedDays * daysInMonth`, all in integer minor units (the division is
/// the only lossy step and it rounds toward zero, which is conservative). It is a deliberately simple,
/// transparent linear extrapolation — no opaque modelling — so the user can reason about it.
public struct MonthForecast: Hashable, Sendable {
    public let currency: Currency
    public let spentSoFar: Money
    /// Projected total for the whole month (≥ spentSoFar).
    public let projectedTotal: Money
    /// projectedTotal − spentSoFar — the expected remaining spend.
    public let projectedRemaining: Money
    public let elapsedDays: Int
    public let daysInMonth: Int
    /// `nil` unless a baseline (e.g. a prior-months average) was supplied: projected − baseline, so the
    /// UI can say "on track" / "heading over by X".
    public let vsBaseline: Money?

    public var daysRemaining: Int { Swift.max(0, daysInMonth - elapsedDays) }
}

/// Personal-baseline comparison (item 68): this window vs the user's own historical average.
public struct BaselineComparison: Hashable, Sendable {
    public let currency: Currency
    /// Spend in the window being judged.
    public let current: Money
    /// The user's own average spend per comparable window (the baseline).
    public let baseline: Money
    /// current − baseline (positive == above your norm).
    public let delta: Money
    /// delta / baseline as a fraction (nil when baseline is zero).
    public let changeFraction: Double?

    public var isAboveBaseline: Bool { delta.amountMinor > 0 }
}

/// One headline card in the year-in-review / "wrapped" (item 63).
public struct WrappedHighlight: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        case totalSpent, totalIncome, busiestMonth, topCategory, biggestPurchase, savedThisYear, transactionCount
    }
    public let kind: Kind
    /// A money value when the highlight is monetary; nil for count-only highlights.
    public let money: Money?
    /// An integer payload for count highlights (e.g. transaction count), else nil.
    public let count: Int?
    /// An optional category id (for the top-category highlight).
    public let categoryId: UUID?
    /// An optional month start (for the busiest-month highlight).
    public let monthStart: Date?

    public var id: String { kind.rawValue }
}

/// Year-in-review summary for one currency (item 63).
public struct YearWrapped: Hashable, Sendable {
    public let currency: Currency
    public let year: Int
    public let totalSpent: Money
    public let totalIncome: Money
    public let net: Money
    public let transactionCount: Int
    /// Spend per month, Jan→Dec (index 0 == January), in minor units. Always 12 long.
    public let monthlySpend: [Int64]
    public let busiestMonthIndex: Int?      // 0-based, nil when no spend
    public let topCategory: CategorySpend?
    public let biggestPurchase: Money?
    public let highlights: [WrappedHighlight]

    public var isEmpty: Bool { transactionCount == 0 }
}

/// Pure analytics for the insights & wrapped surfaces. Stateless; construct freely. Mirrors
/// `ReportingService`'s currency discipline (one currency per result, never any implicit FX).
public struct InsightsService: Sendable {

    public init() {}

    private let reporting = ReportingService()

    // MARK: - Item 62: Monthly money story

    /// The derived "money story" for the calendar month containing `reference`, in `currency`.
    ///
    /// Pass `now` only in tests (defaults to the real clock — unused here but kept for symmetry with the
    /// forecast). All amounts are integer minor units; an empty month yields a zeroed story.
    public func monthlyStory(
        currency: Currency,
        transactions: [Transaction],
        reference: Date,
        calendar: Calendar = ReportingService.reportCalendar,
        transferCategoryIds: Set<UUID> = []
    ) -> MonthlyStory {
        let monthStart = startOfMonth(for: reference, calendar: calendar)
        let monthRange = monthInterval(for: reference, calendar: calendar)
        // F4: a transfer is neither income nor spending — exclude transfer-category transactions in both
        // directions so the month story's spent/income/net reflect real money in and out, not cash moves.
        // J3-01: also exclude `.declined` — the prior-month comparison a few lines down and every other
        // spend aggregation in the app (ReportingService.report, categoryBreakdown, …) already drop
        // declined attempts; the story's own current-month total didn't, so it disagreed with Reports for
        // the same month and inflated the MoM % whenever a decline occurred.
        let inMonth = transactions.filter {
            $0.amount.currency == currency && !$0.excludedFromReports && $0.status.affectsBalance
                && monthRange.containsHalfOpen($0.date)
                && !ReportingService.isTransfer($0, transferCategoryIds)
        }
        // Single-pass direction bucketing: partition into debits and accumulate spent/income minor units
        // in one traversal instead of two `filter` passes plus two `reduce` passes over `inMonth`.
        var debits: [Transaction] = []
        debits.reserveCapacity(inMonth.count)
        var spentMinor: Int64 = 0
        var incomeMinor: Int64 = 0
        for tx in inMonth {
            switch tx.direction {
            case .debit:
                debits.append(tx)
                spentMinor += tx.amount.amountMinor
            case .credit:
                incomeMinor += tx.amount.amountMinor
            case .transfer:
                // A transfer-direction leg is neither spending nor income — matches the prior
                // behavior where it fell out of both the debit and credit filters.
                break
            }
        }
        let spent = Money(amountMinor: spentMinor, currency: currency)
        let income = Money(amountMinor: incomeMinor, currency: currency)
        let net = Money(amountMinor: incomeMinor - spentMinor, currency: currency)

        let activeDays = Set(debits.map { calendar.startOfDay(for: $0.date) }).count
        let avgPerDay = Money(
            amountMinor: activeDays == 0 ? 0 : spentMinor / Int64(activeDays),
            currency: currency
        )

        // RPT-42: thread transferCategoryIds through (belt-and-braces) so the transfer exclusion is
        // enforced at the point of computation, not only via `debits` having been pre-filtered upstream.
        let breakdown = reporting.categoryBreakdown(
            currency: currency,
            transactions: debits,
            transferCategoryIds: transferCategoryIds
        )
        // The headline "top category" is the largest *named* category — an uncategorized bucket isn't a
        // meaningful category to surface in the story.
        let topCategory = breakdown.first { $0.categoryId != nil } ?? breakdown.first
        let biggest = reporting.largestDebit(
            currency: currency,
            transactions: debits,
            transferCategoryIds: transferCategoryIds
        )?.amount

        let savings = incomeMinor > 0
            ? savingsRate(currency: currency, income: income, spend: spent)
            : nil

        // % change vs the previous month's spend.
        let prevRef = calendar.date(byAdding: .month, value: -1, to: monthStart) ?? monthStart
        let prevRange = monthInterval(for: prevRef, calendar: calendar)
        // RPT-28: exclude transfer-category debits from prior-month spend too, so the MoM % compares
        // like-for-like bases (current-month `debits` already excludes transfers via `inMonth`).
        let prevSpent = transactions
            .filter { $0.direction == .debit && $0.amount.currency == currency && !$0.excludedFromReports && $0.status.affectsBalance && prevRange.containsHalfOpen($0.date)
                && !ReportingService.isTransfer($0, transferCategoryIds) }
            .reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let change = prevSpent > 0 ? Double(spentMinor - prevSpent) / Double(prevSpent) : nil

        return MonthlyStory(
            currency: currency,
            monthStart: monthStart,
            totalSpent: spent,
            totalIncome: income,
            net: net,
            transactionCount: inMonth.count,
            activeSpendingDays: activeDays,
            averagePerActiveDay: avgPerDay,
            topCategory: topCategory,
            biggestPurchase: biggest,
            savingsRate: savings,
            spendChangeVsPreviousMonth: change
        )
    }

    // MARK: - Item 67: Savings rate

    /// Savings rate for explicit income/spend figures (same currency required).
    public func savingsRate(currency: Currency, income: Money, spend: Money) -> SavingsRate {
        let savedMinor = income.amountMinor - spend.amountMinor
        let rate = income.amountMinor > 0 ? Double(savedMinor) / Double(income.amountMinor) : 0
        return SavingsRate(
            currency: currency,
            income: income,
            spend: spend,
            saved: Money(amountMinor: savedMinor, currency: currency),
            rate: rate
        )
    }

    /// Savings rate derived from raw transactions over an optional date window.
    public func savingsRate(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil
    ) -> SavingsRate? {
        let scoped = transactions.filter { tx in
            tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance && (dateRange.map { $0.contains(tx.date) } ?? true)
        }
        let incomeMinor = scoped.filter { $0.direction == .credit }.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        guard incomeMinor > 0 else { return nil }
        let spendMinor = scoped.filter { $0.direction == .debit }.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        return savingsRate(
            currency: currency,
            income: Money(amountMinor: incomeMinor, currency: currency),
            spend: Money(amountMinor: spendMinor, currency: currency)
        )
    }

    // MARK: - Items 64/65: Category trends + movers

    /// Per-category spend across the most recent `months` calendar months ending at `reference`'s month,
    /// oldest first, contiguous and zero-filled — the data behind the trend sparklines (item 64).
    ///
    /// Only categories with non-zero spend in the window appear, sorted by total spend descending with a
    /// deterministic id tie-break (mirrors `categoryBreakdown`). `months` is clamped to ≥ 1.
    public func categoryTrends(
        currency: Currency,
        transactions: [Transaction],
        months: Int,
        reference: Date,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [CategoryTrend] {
        let monthCount = Swift.max(1, months)
        let starts = monthStarts(count: monthCount, endingAt: reference, calendar: calendar)
        guard let first = starts.first else { return [] }
        let windowStart = first
        // RPT-31: windowEnd is the exclusive end of the last (reference) month. Fall back to the month
        // interval's end — always at/after the last month — never to `reference`, which sits *inside*
        // the last month and would silently drop that month's later transactions.
        let windowEnd = calendar.date(byAdding: .month, value: 1, to: starts[starts.count - 1])
            ?? monthInterval(for: reference, calendar: calendar).end

        let debits = transactions.filter {
            $0.direction == .debit && $0.amount.currency == currency && !$0.excludedFromReports && $0.status.affectsBalance
                && $0.date >= windowStart && $0.date < windowEnd
        }
        // index of each month start → position in the points array.
        var indexOfStart: [Date: Int] = [:]
        for (i, s) in starts.enumerated() { indexOfStart[s] = i }

        var pointsById: [UUID?: [Int64]] = [:]
        for tx in debits {
            let monthStart = startOfMonth(for: tx.date, calendar: calendar)
            guard let idx = indexOfStart[monthStart] else { continue }
            pointsById[tx.categoryId, default: Array(repeating: 0, count: monthCount)][idx] += tx.amount.amountMinor
        }

        return pointsById
            .map { id, points in CategoryTrend(categoryId: id, currency: currency, points: points) }
            .sorted {
                $0.total != $1.total ? $0.total > $1.total : $0.id < $1.id
            }
    }

    // MARK: - NF-072: Per-category trend detail

    /// Derived stats for a single category's monthly trend, backing the per-category trend detail
    /// screen (NF-072). All figures come from a `CategoryTrend.points` series the caller already has
    /// from `categoryTrends` — this struct just turns the raw series into headline numbers so the
    /// detail view never re-derives arithmetic. Pure, integer minor units, presentation converts.
    public struct CategoryTrendStats: Hashable, Sendable, Identifiable {
        public let categoryId: UUID?
        public let currency: Currency
        /// The full chronological series (oldest → newest), echoed for the sparkline.
        public let points: [Int64]
        /// Spend in the most recent month of the window.
        public let latest: Money
        /// Highest single month in the window.
        public let peak: Money
        /// Lowest single month in the window.
        public let trough: Money
        /// Total spend across the whole window.
        public let total: Money
        /// Mean spend per month across the window (rounds toward zero).
        public let monthlyAverage: Money
        /// Number of months in the window that had any spend.
        public let activeMonths: Int
        /// latest − previous month (nil when the window has fewer than two months). The "up/down vs
        /// last month" arrow on the detail screen.
        public let momentum: Money?
        /// momentum / previous as a fraction (nil when previous is zero or unavailable).
        public let momentumFraction: Double?

        public var id: String { categoryId?.uuidString ?? "uncategorized" }
        public var isRising: Bool { (momentum?.amountMinor ?? 0) > 0 }
        public var isFalling: Bool { (momentum?.amountMinor ?? 0) < 0 }
    }

    /// Turn one category's `CategoryTrend` (from `categoryTrends`) into headline stats for the NF-072
    /// per-category trend detail screen. Deterministic, no re-scan of transactions — operates purely
    /// on the already-computed `points` series, so opening the detail is O(months), not O(T).
    public func categoryTrendStats(for trend: CategoryTrend) -> CategoryTrendStats {
        let pts = trend.points
        let currency = trend.currency
        func money(_ v: Int64) -> Money { Money(amountMinor: v, currency: currency) }

        let totalMinor = pts.reduce(0, +)
        let count = Swift.max(1, pts.count)
        let avgMinor = totalMinor / Int64(count)
        let latestMinor = pts.last ?? 0
        let peakMinor = pts.max() ?? 0
        let troughMinor = pts.min() ?? 0
        let active = pts.filter { $0 > 0 }.count

        var momentum: Money?
        var momentumFraction: Double?
        if pts.count >= 2 {
            let prevMinor = pts[pts.count - 2]
            let delta = latestMinor - prevMinor
            momentum = money(delta)
            momentumFraction = prevMinor > 0 ? Double(delta) / Double(prevMinor) : nil
        }

        return CategoryTrendStats(
            categoryId: trend.categoryId,
            currency: currency,
            points: pts,
            latest: money(latestMinor),
            peak: money(peakMinor),
            trough: money(troughMinor),
            total: money(totalMinor),
            monthlyAverage: money(avgMinor),
            activeMonths: active,
            momentum: momentum,
            momentumFraction: momentumFraction
        )
    }

    /// Convenience: compute the trend series for `categoryId` over the last `months` months and fold it
    /// into `CategoryTrendStats` in one call — the entry point a category drilldown taps into (NF-072).
    /// Returns `nil` when the category has no spend in the window (the detail screen shows an empty
    /// state rather than a flat zero trend).
    public func categoryTrendStats(
        categoryId: UUID?,
        currency: Currency,
        transactions: [Transaction],
        months: Int,
        reference: Date,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> CategoryTrendStats? {
        let trends = categoryTrends(
            currency: currency,
            transactions: transactions,
            months: months,
            reference: reference,
            calendar: calendar
        )
        guard let match = trends.first(where: { $0.categoryId == categoryId }) else { return nil }
        return categoryTrendStats(for: match)
    }

    /// Category movement between the recent window and the comparison window (items 64/65). Each window
    /// is a `[start, end)` half-open span; pass equal-length adjacent spans (e.g. this month vs last
    /// month) for a fair comparison. Includes categories present in *either* window (a category that
    /// vanished shows as fully shrinking; a brand-new one as `isNew`). Sorted by signed delta descending.
    public func categoryMovements(
        currency: Currency,
        transactions: [Transaction],
        current: Range<Date>,
        previous: Range<Date>
    ) -> [CategoryMovement] {
        // PE-054: single pass. The old code defined `sums(in:)` and called it for the current and
        // previous windows, walking the full array twice with near-identical predicates. Route each
        // qualifying txn into whichever window contains it in one O(T) scan instead of two. Output is
        // identical: each window's accumulator only ever sees txns inside that window (the windows are
        // disjoint half-open ranges, but even if they overlapped a txn would still be counted toward
        // every window it falls in — exactly as two independent scans would have done).
        var cur: [UUID?: Int64] = [:]
        var prev: [UUID?: Int64] = [:]
        for tx in transactions where tx.direction == .debit
            && tx.amount.currency == currency
            && !tx.excludedFromReports && tx.status.affectsBalance {
            if current.contains(tx.date) {
                cur[tx.categoryId, default: 0] += tx.amount.amountMinor
            }
            if previous.contains(tx.date) {
                prev[tx.categoryId, default: 0] += tx.amount.amountMinor
            }
        }
        let ids = Set(cur.keys).union(prev.keys)

        return ids.map { id -> CategoryMovement in
            let c = cur[id] ?? 0
            let p = prev[id] ?? 0
            let frac = p > 0 ? Double(c - p) / Double(p) : nil
            return CategoryMovement(
                categoryId: id,
                currency: currency,
                current: Money(amountMinor: c, currency: currency),
                previous: Money(amountMinor: p, currency: currency),
                delta: Money(amountMinor: c - p, currency: currency),
                changeFraction: frac
            )
        }
        .sorted {
            $0.delta.amountMinor != $1.delta.amountMinor
                ? $0.delta.amountMinor > $1.delta.amountMinor
                : $0.id < $1.id
        }
    }

    /// The `limit` fastest-growing categories (largest positive delta first). Excludes flat/shrinking.
    public func topGrowing(_ movements: [CategoryMovement], limit: Int = 3) -> [CategoryMovement] {
        Array(movements.filter { $0.isGrowing }.prefix(Swift.max(0, limit)))
    }

    /// The `limit` fastest-shrinking categories (largest negative delta first). Excludes flat/growing.
    public func topShrinking(_ movements: [CategoryMovement], limit: Int = 3) -> [CategoryMovement] {
        Array(movements.filter { $0.isShrinking }
            .sorted { $0.delta.amountMinor < $1.delta.amountMinor }
            .prefix(Swift.max(0, limit)))
    }

    // MARK: - Item 66: Rest-of-month forecast

    /// Linear run-rate projection of total spend for the month containing `now` (item 66).
    ///
    /// `elapsedDays` counts the current day (so day 1 of the month projects from one day of data, never
    /// dividing by zero). `baseline`, when supplied, is the figure to compare the projection against
    /// (e.g. the average of the prior N months) so the UI can say "heading over your usual by X".
    public func restOfMonthForecast(
        currency: Currency,
        transactions: [Transaction],
        now: Date,
        baseline: Money? = nil,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> MonthForecast {
        let monthRange = monthInterval(for: now, calendar: calendar)
        let spentMinor = transactions
            .filter { $0.direction == .debit && $0.amount.currency == currency && !$0.excludedFromReports && $0.status.affectsBalance && monthRange.containsHalfOpen($0.date) }
            .reduce(Int64(0)) { $0 + $1.amount.amountMinor }

        let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
        let dayOfMonth = calendar.component(.day, from: now)
        let elapsed = Swift.min(Swift.max(1, dayOfMonth), daysInMonth)

        // projected = spentSoFar / elapsed * daysInMonth, integer-safe (multiply before divide to keep
        // precision), then clamp so the projection is never below what's already spent.
        let projectedMinor = Swift.max(spentMinor, (spentMinor * Int64(daysInMonth)) / Int64(elapsed))
        let projected = Money(amountMinor: projectedMinor, currency: currency)
        let remaining = Money(amountMinor: projectedMinor - spentMinor, currency: currency)
        let vsBaseline = baseline.map { Money(amountMinor: projectedMinor - $0.amountMinor, currency: currency) }

        return MonthForecast(
            currency: currency,
            spentSoFar: Money(amountMinor: spentMinor, currency: currency),
            projectedTotal: projected,
            projectedRemaining: remaining,
            elapsedDays: elapsed,
            daysInMonth: daysInMonth,
            vsBaseline: vsBaseline
        )
    }

    // MARK: - Item 68: Personal-baseline comparison

    /// The user's average monthly spend over the `months` complete calendar months **before** the month
    /// containing `reference` — the personal baseline (item 68). Averages over *active* months only (a
    /// month with no spend doesn't dilute the norm), mirroring `TimeReport.average`'s ACC-27 rule.
    public func monthlySpendBaseline(
        currency: Currency,
        transactions: [Transaction],
        months: Int,
        reference: Date,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> Money {
        let monthCount = Swift.max(1, months)
        let currentMonthStart = startOfMonth(for: reference, calendar: calendar)
        // The N months ending the month *before* the reference month.
        guard let priorRef = calendar.date(byAdding: .month, value: -1, to: currentMonthStart) else {
            return .zero(in: currency)
        }
        let starts = monthStarts(count: monthCount, endingAt: priorRef, calendar: calendar)
        guard let windowStart = starts.first else { return .zero(in: currency) }

        var minorByMonth: [Date: Int64] = [:]
        for tx in transactions where tx.direction == .debit
            && tx.amount.currency == currency
            && !tx.excludedFromReports && tx.status.affectsBalance
            && tx.date >= windowStart && tx.date < currentMonthStart {
            minorByMonth[startOfMonth(for: tx.date, calendar: calendar), default: 0] += tx.amount.amountMinor
        }
        let activeMonths = minorByMonth.values.filter { $0 > 0 }.count
        guard activeMonths > 0 else { return .zero(in: currency) }
        let totalMinor = minorByMonth.values.reduce(Int64(0), +)
        return Money(amountMinor: totalMinor / Int64(activeMonths), currency: currency)
    }

    /// Compare the spend of the month containing `reference` against the personal baseline (item 68).
    public func baselineComparison(
        currency: Currency,
        transactions: [Transaction],
        baselineMonths: Int,
        reference: Date,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> BaselineComparison {
        let range = monthInterval(for: reference, calendar: calendar)
        let currentMinor = transactions
            .filter { $0.direction == .debit && $0.amount.currency == currency && !$0.excludedFromReports && $0.status.affectsBalance && range.containsHalfOpen($0.date) }
            .reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let baseline = monthlySpendBaseline(
            currency: currency, transactions: transactions,
            months: baselineMonths, reference: reference, calendar: calendar
        )
        let deltaMinor = currentMinor - baseline.amountMinor
        let frac = baseline.amountMinor > 0 ? Double(deltaMinor) / Double(baseline.amountMinor) : nil
        return BaselineComparison(
            currency: currency,
            current: Money(amountMinor: currentMinor, currency: currency),
            baseline: baseline,
            delta: Money(amountMinor: deltaMinor, currency: currency),
            changeFraction: frac
        )
    }

    // MARK: - Item 63: Year-in-review / wrapped

    /// The year-in-review summary for the Gregorian `year` (report calendar) in `currency` (item 63).
    public func yearWrapped(
        currency: Currency,
        transactions: [Transaction],
        year: Int,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> YearWrapped {
        var startComps = DateComponents(); startComps.year = year; startComps.month = 1; startComps.day = 1
        let yearStart = calendar.date(from: startComps) ?? Date()
        let yearEnd = calendar.date(byAdding: .year, value: 1, to: yearStart) ?? yearStart

        // J3-01: exclude `.declined` here too, matching `monthlyStory`'s `inMonth` fix — a year-in-review
        // built from a different "spend" definition than the monthly story (which already excluded
        // declines via its underlying `report`/`categoryBreakdown` calls) silently disagreed with it.
        let inYear = transactions.filter {
            $0.amount.currency == currency && !$0.excludedFromReports && $0.status.affectsBalance
                && $0.date >= yearStart && $0.date < yearEnd
        }
        let debits = inYear.filter { $0.direction == .debit }
        let credits = inYear.filter { $0.direction == .credit }

        var monthly = Array(repeating: Int64(0), count: 12)
        for tx in debits {
            let m = calendar.component(.month, from: tx.date)  // 1…12
            if (1...12).contains(m) { monthly[m - 1] += tx.amount.amountMinor }
        }
        let spentMinor = debits.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let incomeMinor = credits.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        // RPT-30: explicit tie-break — the *earliest* month wins when totals tie, so an all-equal year
        // highlights January (not the arbitrary last element `max(by:)` would keep). `nil` if no spend.
        let busiest = monthly.enumerated().reduce(nil as (offset: Int, element: Int64)?) { best, cur in
            guard let best else { return cur }
            return cur.element > best.element ? cur : best
        }.flatMap { $0.element > 0 ? $0.offset : nil }
        let topCategory = reporting.categoryBreakdown(currency: currency, transactions: debits).first
        let biggest = reporting.largestDebit(currency: currency, transactions: debits)?.amount

        let spent = Money(amountMinor: spentMinor, currency: currency)
        let income = Money(amountMinor: incomeMinor, currency: currency)
        let net = Money(amountMinor: incomeMinor - spentMinor, currency: currency)

        var highlights: [WrappedHighlight] = []
        highlights.append(WrappedHighlight(kind: .totalSpent, money: spent, count: nil, categoryId: nil, monthStart: nil))
        if incomeMinor > 0 {
            highlights.append(WrappedHighlight(kind: .totalIncome, money: income, count: nil, categoryId: nil, monthStart: nil))
            highlights.append(WrappedHighlight(kind: .savedThisYear, money: net, count: nil, categoryId: nil, monthStart: nil))
        }
        if let busiest {
            var c = DateComponents(); c.year = year; c.month = busiest + 1; c.day = 1
            let monthStart = calendar.date(from: c)
            highlights.append(WrappedHighlight(
                kind: .busiestMonth,
                money: Money(amountMinor: monthly[busiest], currency: currency),
                count: nil, categoryId: nil, monthStart: monthStart
            ))
        }
        if let topCategory {
            highlights.append(WrappedHighlight(
                kind: .topCategory, money: topCategory.total, count: nil,
                categoryId: topCategory.categoryId, monthStart: nil
            ))
        }
        if let biggest {
            highlights.append(WrappedHighlight(kind: .biggestPurchase, money: biggest, count: nil, categoryId: nil, monthStart: nil))
        }
        highlights.append(WrappedHighlight(kind: .transactionCount, money: nil, count: inYear.count, categoryId: nil, monthStart: nil))

        return YearWrapped(
            currency: currency,
            year: year,
            totalSpent: spent,
            totalIncome: income,
            net: net,
            transactionCount: inYear.count,
            monthlySpend: monthly,
            busiestMonthIndex: busiest,
            topCategory: topCategory,
            biggestPurchase: biggest,
            highlights: highlights
        )
    }

    // MARK: - Private date helpers (all on the report calendar)

    private func startOfMonth(for date: Date, calendar: Calendar) -> Date {
        calendar.dateInterval(of: .month, for: date)?.start ?? calendar.startOfDay(for: date)
    }

    /// The half-open `[monthStart, nextMonthStart)` interval as a `ClosedRange`-free `Range` is awkward
    /// for `.contains`, so we expose a `ClosedRange`-like `contains` via a small `DateInterval` wrapper.
    private func monthInterval(for date: Date, calendar: Calendar) -> DateInterval {
        calendar.dateInterval(of: .month, for: date)
            ?? DateInterval(start: calendar.startOfDay(for: date), duration: 0)
    }

    /// The `count` consecutive month starts ending at the month containing `reference`, oldest first.
    private func monthStarts(count: Int, endingAt reference: Date, calendar: Calendar) -> [Date] {
        let end = startOfMonth(for: reference, calendar: calendar)
        var result: [Date] = []
        var cursor = end
        for _ in 0..<Swift.max(1, count) {
            result.append(cursor)
            guard let prev = calendar.date(byAdding: .month, value: -1, to: cursor) else { break }
            cursor = prev
        }
        return result.reversed()
    }
}

extension DateInterval {
    /// Half-open membership: `start <= date < end`, matching how month/week buckets partition time so a
    /// transaction at exactly the next month's first instant belongs to that month, not this one.
    /// (Distinct from Foundation's inclusive `contains(_:)`, which would double-count a boundary instant.)
    func containsHalfOpen(_ date: Date) -> Bool {
        date >= start && date < end
    }
}
