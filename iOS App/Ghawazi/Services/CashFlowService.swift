// Cash-flow & calendar analytics (FB#38/#39/#40/#42/#44): daily net flow, a money-in/out timeline,
// a deterministic month-end projection, a days-of-runway indicator, and a recurring-vs-one-off split.
//
// Pure, Sendable, per-currency, integer-minor-units — the same discipline as `ReportingService`. The
// caller passes the data, this service does the arithmetic, so it is trivially unit-testable and
// reusable on Android. Unlike `ReportingService` (which is "spend" = debits only), cash flow needs
// BOTH directions: net flow = credits (in) − debits (out). Everything stays in one currency; no
// implicit FX. All date bucketing uses `ReportingService.reportCalendar` (Gregorian / Asia-Muscat) so
// calendars, trends, and projections all agree (ACC-22).
import Foundation

/// One calendar day's money movement, in one currency. `net = inflow − outflow` in minor units.
public struct DailyCashFlow: Hashable, Sendable, Identifiable {
    /// Start of the day (Asia/Muscat), the bucket key.
    public let day: Date
    /// Credits that landed this day (always ≥ 0).
    public let inflow: Money
    /// Debits that left this day (always ≥ 0).
    public let outflow: Money
    /// Number of transactions (debit + credit) on this day.
    public let count: Int

    public var id: Date { day }

    /// Signed net for the day: positive when more came in than went out, negative otherwise.
    public var netMinor: Int64 { inflow.amountMinor - outflow.amountMinor }
    /// Signed net for the day, in the day's currency (inferred from the inflow bucket).
    public var net: Money { Money(amountMinor: netMinor, currency: inflow.currency) }
    public var isPositive: Bool { netMinor > 0 }
    public var isNegative: Bool { netMinor < 0 }
    public var isFlat: Bool { netMinor == 0 }

    public init(day: Date, inflow: Money, outflow: Money, count: Int) {
        self.day = day
        self.inflow = inflow
        self.outflow = outflow
        self.count = count
    }
}

/// A deterministic projection of where the month's net cash flow lands by month-end (FB#40).
///
/// "Deterministic" is the product rule: this is straight-line extrapolation of the month-to-date net
/// from elapsed days onto the full month — NO AI, no opaque model. `actualNetMinor` is what has
/// happened so far; `projectedNetMinor` is the simple run-rate estimate for the whole month.
public struct MonthEndProjection: Hashable, Sendable {
    public let currency: Currency
    /// First day of the month being projected (Asia/Muscat).
    public let monthStart: Date
    public let daysElapsed: Int
    public let daysInMonth: Int
    public let actualNetMinor: Int64
    public let projectedNetMinor: Int64

    public var daysRemaining: Int { Swift.max(0, daysInMonth - daysElapsed) }
    public var actualNet: Money { Money(amountMinor: actualNetMinor, currency: currency) }
    public var projectedNet: Money { Money(amountMinor: projectedNetMinor, currency: currency) }
    /// The additional net expected over the remaining days (projected − actual).
    public var remainingNet: Money { Money(amountMinor: projectedNetMinor - actualNetMinor, currency: currency) }
    /// True once the whole month has elapsed (projection equals the actual figure).
    public var isComplete: Bool { daysRemaining == 0 }
}

/// How many days the current balance lasts at the recent average daily burn (FB#42).
///
/// Deterministic: `runway = balance / averageDailyNetOutflow`, where the burn is the average of the
/// **net-negative** days over a trailing window (days that consumed cash). When the user is net
/// positive over the window (saving, not burning) there is no finite runway — `days == nil`.
public struct RunwayEstimate: Hashable, Sendable {
    public let currency: Currency
    public let balance: Money
    /// Average net OUTFLOW per day over the window (positive minor units), or 0 when not burning.
    public let averageDailyBurnMinor: Int64
    /// Whole days of runway, or `nil` when the user isn't burning (no finite runway).
    public let days: Int?
    /// The trailing window (days) the burn was averaged over.
    public let windowDays: Int

    public var averageDailyBurn: Money { Money(amountMinor: averageDailyBurnMinor, currency: currency) }
    /// True when balance ≤ 0 — already out of runway regardless of burn.
    public var isDepleted: Bool { balance.amountMinor <= 0 }
}

/// Spend split by cadence (FB#44): money that recurs (rent, salary, subscriptions) vs one-off spend.
///
/// "Recurring" is detected **deterministically** — a merchant whose debits appear in `minOccurrences`
/// or more DISTINCT months is treated as recurring; everything else is one-off. No AI. Both buckets
/// are debits only (this is a spend-cadence view), in one currency.
public struct RecurringSplit: Hashable, Sendable {
    public let currency: Currency
    public let recurringTotal: Money
    public let recurringCount: Int
    public let oneOffTotal: Money
    public let oneOffCount: Int
    /// Merchants classified as recurring, sorted by total spend descending (deterministic id tie-break).
    public let recurringMerchants: [RecurringMerchant]

    public var totalMinor: Int64 { ReportingService.saturatingAdd(recurringTotal.amountMinor, oneOffTotal.amountMinor) }
    public var isEmpty: Bool { recurringCount == 0 && oneOffCount == 0 }
    /// Fraction of total spend that is recurring (0…1), 0 when there is no spend.
    public var recurringFraction: Double {
        totalMinor > 0 ? Double(recurringTotal.amountMinor) / Double(totalMinor) : 0
    }
}

/// One recurring merchant in a `RecurringSplit`.
public struct RecurringMerchant: Hashable, Sendable, Identifiable {
    public let name: String
    public let total: Money
    public let count: Int
    /// Number of distinct months this merchant was charged in (the recurrence signal).
    public let monthsSeen: Int

    public var id: String { name }

    public init(name: String, total: Money, count: Int, monthsSeen: Int) {
        self.name = name
        self.total = total
        self.count = count
        self.monthsSeen = monthsSeen
    }
}

/// One calendar day's signed net, in one currency (PE-055). The single bucket that the projection,
/// runway, and calendar grids all derive from, so the per-currency table is bucketed **once** instead
/// of independently by each method when several cash-flow views render together.
public struct DailyNet: Hashable, Sendable, Identifiable {
    public let day: Date
    public let inflowMinor: Int64
    public let outflowMinor: Int64
    public let count: Int

    public var id: Date { day }
    public var netMinor: Int64 { inflowMinor - outflowMinor }

    public init(day: Date, inflowMinor: Int64, outflowMinor: Int64, count: Int) {
        self.day = day
        self.inflowMinor = inflowMinor
        self.outflowMinor = outflowMinor
        self.count = count
    }
}

/// The shared per-day series for one currency (PE-055): a sparse, day-keyed bucket table plus the
/// currency. Build it once with `CashFlowService.dailyNetSeries(...)`, then pass it to the `…(from:)`
/// overloads of `dailyCashFlow`, `monthlyCalendar`, `monthEndProjection`, and `runway` so the
/// cash-flow screen (which shows several at once) re-buckets the transaction table only one time.
public struct DailyNetSeries: Sendable {
    public let currency: Currency
    /// startOfDay → (inflowMinor, outflowMinor, count). Only active (non-zero-touched) days present.
    public let byDay: [Date: DailyNet]

    public init(currency: Currency, byDay: [Date: DailyNet]) {
        self.currency = currency
        self.byDay = byDay
    }

    /// All active days, oldest → newest.
    public var sortedDays: [Date] { byDay.keys.sorted() }
}

/// The "is there enough history to forecast?" gate (NF-059), generalized across safe-to-spend, runway,
/// and budget pacing. AN-89 named this for STS only; this makes one deterministic state every forecast
/// view consults so day-one users see an explicit "not enough data yet" instead of a misleading number.
public struct ForecastDataGate: Hashable, Sendable {
    /// Distinct days that had at least one qualifying debit in the window.
    public let spendDays: Int
    /// The minimum distinct spend-days required before a forecast is shown.
    public let requiredDays: Int

    /// `true` once there is enough history — callers show the figure; otherwise show the empty state.
    public var hasEnoughData: Bool { spendDays >= requiredDays }
    public var remainingDays: Int { Swift.max(0, requiredDays - spendDays) }

    public init(spendDays: Int, requiredDays: Int) {
        self.spendDays = spendDays
        self.requiredDays = Swift.max(1, requiredDays)
    }
}

/// A deterministic safe-to-spend figure for the rest of the month (NF-053 base), in one currency.
///
/// `plainMinor` is the classic STS = balance − projected remaining outflow this month. `committedMinor`
/// is the sum of active `.debit` recurring obligations falling due before the period ends (rent, subs)
/// — `billAwareMinor = plainMinor − committedMinor` is the headline "free after rent/subs" number.
public struct SafeToSpend: Hashable, Sendable {
    public let currency: Currency
    public let plainMinor: Int64
    public let committedMinor: Int64

    public let projectedRemainingOutflow: Money
    public let commitments: [BillCalendarEntry]

    /// Plain STS minus known committed future bills, floored at zero (never show a negative allowance).
    public var billAwareMinor: Int64 { plainMinor > committedMinor ? plainMinor - committedMinor : 0 }
    public var plain: Money { Money(amountMinor: Swift.max(0, plainMinor), currency: currency) }
    public var committed: Money { Money(amountMinor: committedMinor, currency: currency) }
    public var billAware: Money { Money(amountMinor: billAwareMinor, currency: currency) }

    public init(currency: Currency, plainMinor: Int64, committedMinor: Int64,
                projectedMinor: Int64 = 0, commitments: [BillCalendarEntry] = []) {
        self.projectedRemainingOutflow = Money(amountMinor: projectedMinor, currency: currency)
        self.commitments = commitments
        self.currency = currency
        self.plainMinor = plainMinor
        self.committedMinor = Swift.max(0, committedMinor)
    }
}

/// A deterministic "earmark your surplus into a goal" suggestion (NF-062): produced only when the
/// month-end net has projected positive for several consecutive months. Suggestion-only — it never
/// moves money; the UI confirms before any `GoalEntry`/`GoalAutoFundRule` is created.
public struct SurplusGoalSuggestion: Hashable, Sendable {
    public let currency: Currency
    /// The smallest positive projected-net across the streak (a conservative recommended amount).
    public let suggestedMinor: Int64
    /// How many consecutive recent months projected positive.
    public let positiveMonths: Int

    public var suggested: Money { Money(amountMinor: suggestedMinor, currency: currency) }

    public init(currency: Currency, suggestedMinor: Int64, positiveMonths: Int) {
        self.currency = currency
        self.suggestedMinor = Swift.max(0, suggestedMinor)
        self.positiveMonths = positiveMonths
    }
}

/// Committed (fixed obligations) vs discretionary spend for one currency (NF-071), with a fixed-cost
/// ratio — the budgeting-literacy framing of the existing `recurringSplit`. "Committed" reuses the
/// deterministic recurring classification (a merchant charged across ≥N distinct months); everything
/// else is discretionary.
public struct CommittedSplit: Hashable, Sendable {
    public let currency: Currency
    public let committedMinor: Int64
    public let discretionaryMinor: Int64

    public var committed: Money { Money(amountMinor: committedMinor, currency: currency) }
    public var discretionary: Money { Money(amountMinor: discretionaryMinor, currency: currency) }
    public var totalMinor: Int64 { ReportingService.saturatingAdd(committedMinor, discretionaryMinor) }
    public var total: Money { Money(amountMinor: totalMinor, currency: currency) }
    public var isEmpty: Bool { totalMinor == 0 }
    /// Fraction of spend that is fixed/committed (0…1); 0 when there is no spend.
    public var fixedCostRatio: Double {
        totalMinor > 0 ? Double(committedMinor) / Double(totalMinor) : 0
    }

    public init(currency: Currency, committedMinor: Int64, discretionaryMinor: Int64) {
        self.currency = currency
        self.committedMinor = Swift.max(0, committedMinor)
        self.discretionaryMinor = Swift.max(0, discretionaryMinor)
    }
}

/// One month's committed-vs-discretionary point for the NF-071 trend (oldest → newest by `monthStart`).
public struct CommittedTrendPoint: Hashable, Sendable, Identifiable {
    public let monthStart: Date
    public let split: CommittedSplit
    public var id: Date { monthStart }

    public init(monthStart: Date, split: CommittedSplit) {
        self.monthStart = monthStart
        self.split = split
    }
}

/// Pure cash-flow analytics. Construct cheaply (`CashFlowService()`); every method takes the data and
/// the currency, filters to that currency, and returns integer-minor-unit results.
public struct CashFlowService: Sendable {

    private let transferCategoryIds: Set<UUID>
    private let accountCurrencies: [UUID: Currency]

    public init(transferCategoryIds: Set<UUID> = [], accountCurrencies: [UUID: Currency] = [:]) {
        self.transferCategoryIds = transferCategoryIds
        self.accountCurrencies = accountCurrencies
    }

    private func movement(_ tx: Transaction) -> ReportingService.Movement {
        ReportingService.movement(tx, transferCategoryIds: transferCategoryIds, accountCurrencies: accountCurrencies)
    }

    /// Whole days elapsed in the month `[monthStart, …]` through `now`, inclusive of the current day
    /// (so `now` on the month's first day = 1). Measured from `monthStart` to `startOfDay(now)` rather
    /// than reading `now`'s day-of-month, so a `now` outside the projected month (e.g. a pay-cycle
    /// anchor) can't scale the run-rate by the wrong denominator. Clamped to `[1, daysInMonth]`.
    private func elapsedDays(monthStart: Date, now: Date, daysInMonth: Int, calendar: Calendar) -> Int {
        let today = calendar.startOfDay(for: now)
        let delta = calendar.dateComponents([.day], from: monthStart, to: today).day ?? 0
        return Swift.min(Swift.max(1, delta + 1), daysInMonth)
    }

    /// Scale a month-to-date figure to a full-month run-rate: `value × daysInMonth / daysElapsed`,
    /// guarding Int64 overflow (a large baisa net × ≤31 can wrap). Tries the exact multiply-then-divide
    /// first (no precision loss); only on overflow falls back to a Double estimate clamped to Int64.
    /// `daysElapsed` must be ≥ 1 (callers clamp before calling).
    private func scaledRunRate(value: Int64, daysInMonth: Int, daysElapsed: Int) -> Int64 {
        let elapsed = Int64(Swift.max(1, daysElapsed))
        let full = Int64(daysInMonth)
        let (product, overflow) = value.multipliedReportingOverflow(by: full)
        if !overflow {
            return product / elapsed
        }
        // Overflow: fall back to a Double estimate, clamped into the representable Int64 range.
        let estimate = (Double(value) / Double(elapsed)) * Double(full)
        if estimate >= Double(Int64.max) { return Int64.max }
        if estimate <= Double(Int64.min) { return Int64.min }
        return Int64(estimate)
    }

    // MARK: - FB#38 Daily net-flow calendar / FB#39 Cash-flow timeline

    /// Per-day inflow / outflow / net, for one currency, **contiguous** across the covered span:
    /// gaps between active days are filled with zero days so a calendar grid and a timeline both stay
    /// honest (no skipped days). Oldest → newest. An empty input yields an empty array.
    ///
    /// Both `.calendar` (FB#38) and the timeline (FB#39) read this same series — the calendar colors
    /// each day by `net`, the timeline plots inflow vs outflow bars per day.
    public func dailyCashFlow(
        currency: Currency,
        transactions: [Transaction],
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [DailyCashFlow] {
        dailyCashFlow(from: dailyNetSeries(currency: currency, transactions: transactions, calendar: calendar),
                      calendar: calendar)
    }

    /// The days of a single calendar month, one `DailyCashFlow` per day (zero on quiet days) — the
    /// backing grid for the month calendar (FB#38). `monthContaining` picks the month; defaults to the
    /// month of `now`. Always returns every day of that month, in order.
    public func monthlyCalendar(
        currency: Currency,
        transactions: [Transaction],
        monthContaining now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [DailyCashFlow] {
        guard let monthInterval = calendar.dateInterval(of: .month, for: now) else { return [] }
        let monthStart = monthInterval.start
        let scoped = transactions.filter { tx in
            tx.amount.currency == currency && movement(tx).contributesToFlow && tx.date >= monthInterval.start && tx.date < monthInterval.end
        }

        var inByDay: [Date: Int64] = [:]
        var outByDay: [Date: Int64] = [:]
        var countByDay: [Date: Int] = [:]
        for tx in scoped {
            let day = calendar.startOfDay(for: tx.date)
            switch tx.direction {
            case .credit: inByDay[day] = ReportingService.saturatingAdd(inByDay[day] ?? 0, tx.amount.amountMinor)
            case .debit:  outByDay[day] = ReportingService.saturatingAdd(outByDay[day] ?? 0, tx.amount.amountMinor)
            case .transfer: break   // internal move — excluded from cash-flow in/out
            }
            countByDay[day, default: 0] += 1
        }

        let dayCount = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 0
        var result: [DailyCashFlow] = []
        for offset in 0..<dayCount {
            guard let day = calendar.date(byAdding: .day, value: offset, to: monthStart) else { break }
            let start = calendar.startOfDay(for: day)
            result.append(DailyCashFlow(
                day: start,
                inflow: Money(amountMinor: inByDay[start] ?? 0, currency: currency),
                outflow: Money(amountMinor: outByDay[start] ?? 0, currency: currency),
                count: countByDay[start] ?? 0
            ))
        }
        return result
    }

    // MARK: - FB#40 Month-end projection (deterministic)

    /// Straight-line projection of the month's net cash flow to month-end (FB#40), for one currency.
    ///
    /// Deterministic run-rate: `projected = actualMTD / daysElapsed × daysInMonth`. `daysElapsed`
    /// counts whole days from the month's first day through `now` inclusive (so day 1 = 1 elapsed day).
    /// On the last day of the month the projection equals the actual figure. Returns `nil` only when the
    /// calendar can't resolve the month interval (never for empty data — that projects a flat zero).
    public func monthEndProjection(
        currency: Currency,
        transactions: [Transaction],
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> MonthEndProjection? {
        guard let monthInterval = calendar.dateInterval(of: .month, for: now),
              let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count else { return nil }
        let monthStart = monthInterval.start

        // Net month-to-date (credits − debits), this currency, within [monthStart, now].
        var actualNet: Int64 = 0
        for tx in transactions where tx.amount.currency == currency && movement(tx).contributesToFlow {
            guard tx.date >= monthStart, tx.date <= now else { continue }
            actualNet = ReportingService.saturatingAdd(actualNet, tx.signedAmountMinor)
        }

        // Whole days elapsed, inclusive of the current day, measured from monthStart to startOfDay(now)
        // (not `now`'s raw day-of-month), clamped to [1, daysInMonth] so we never divide by zero,
        // over-count, or mis-scale when `now` falls outside the projected month.
        let daysElapsed = elapsedDays(monthStart: monthStart, now: now, daysInMonth: daysInMonth, calendar: calendar)

        // Integer run-rate scaled to the full month: (net × daysInMonth) / daysElapsed. Use the actual
        // figure verbatim once the month is fully elapsed so projection == actual on the last day.
        let projected: Int64
        if daysElapsed >= daysInMonth {
            projected = actualNet
        } else {
            projected = scaledRunRate(value: actualNet, daysInMonth: daysInMonth, daysElapsed: daysElapsed)
        }

        return MonthEndProjection(
            currency: currency,
            monthStart: monthStart,
            daysElapsed: daysElapsed,
            daysInMonth: daysInMonth,
            actualNetMinor: actualNet,
            projectedNetMinor: projected
        )
    }

    // MARK: - FB#42 Days-of-runway indicator

    /// How many days `balance` lasts at the recent average daily burn (FB#42), deterministically.
    ///
    /// The burn is the average net OUTFLOW over the trailing `windowDays` ending at `now`: sum the
    /// net-negative days' shortfall and divide by `windowDays` (not by the count of burning days), so a
    /// few quiet days correctly lower the daily burn. When the window is net-positive (the user saved),
    /// `days == nil` — there is no finite runway. When `balance ≤ 0`, runway is `0`.
    public func runway(
        balance: Money,
        transactions: [Transaction],
        now: Date = Date(),
        windowDays: Int = 30,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> RunwayEstimate {
        let currency = balance.currency
        let window = Swift.max(1, windowDays)
        // Window start = startOfDay(now) − (window − 1) days, so the window is `window` whole days.
        let today = calendar.startOfDay(for: now)
        let windowStart = calendar.date(byAdding: .day, value: -(window - 1), to: today) ?? today

        // Net per day over the window, then sum the negative days' shortfall (the burn).
        var netByDay: [Date: Int64] = [:]
        for tx in transactions where tx.amount.currency == currency && movement(tx).contributesToFlow {
            let day = calendar.startOfDay(for: tx.date)
            guard day >= windowStart, day <= today else { continue }
            netByDay[day] = ReportingService.saturatingAdd(netByDay[day] ?? 0, tx.signedAmountMinor)
        }
        // Sum the net-negative days' shortfall in a single pass (no intermediate filtered array).
        let burnTotal = netByDay.values.reduce(Int64(0)) { $1 < 0 ? $0 - $1 : $0 }
        let averageDailyBurn = burnTotal / Int64(window)

        let days: Int?
        if balance.amountMinor <= 0 {
            days = 0
        } else if averageDailyBurn <= 0 {
            days = nil   // not burning → no finite runway
        } else {
            days = Int(balance.amountMinor / averageDailyBurn)
        }

        return RunwayEstimate(
            currency: currency,
            balance: balance,
            averageDailyBurnMinor: averageDailyBurn,
            days: days,
            windowDays: window
        )
    }

    // MARK: - FB#44 Recurring-vs-one-off cash view

    /// Split debit spend into recurring vs one-off (FB#44), for one currency, deterministically.
    ///
    /// A merchant is "recurring" when its debits appear in `minOccurrences` or more DISTINCT months
    /// (default 2) — rent, salary deductions, subscriptions repeat month over month, while a one-off
    /// purchase touches a single month. Transactions with no merchant name are always one-off (no
    /// recurrence signal). Recurring merchants are returned sorted by total spend descending, with a
    /// deterministic name tie-break so the order is stable across recomputes.
    public func recurringSplit(
        currency: Currency,
        transactions: [Transaction],
        minOccurrences: Int = 2,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> RecurringSplit {
        let debits = transactions.filter { $0.amount.currency == currency && movement($0) == .spend }

        // Per merchant: total, count, and the set of distinct months it was charged in.
        struct Agg { var total: Int64 = 0; var count = 0; var months = Set<Date>() }
        var byMerchant: [String: Agg] = [:]
        var unnamedTotal: Int64 = 0
        var unnamedCount = 0

        for tx in debits {
            guard let name = tx.merchantName, !name.isEmpty else {
                unnamedTotal = ReportingService.saturatingAdd(unnamedTotal, tx.amount.amountMinor)
                unnamedCount += 1
                continue
            }
            // A year-month key. The fallback normalizes to (year, month) — never a day-granular date —
            // so two debits in the same real month can't count as two distinct months and wrongly
            // promote a one-off merchant to "recurring".
            let monthStart = calendar.dateInterval(of: .month, for: tx.date)?.start
                ?? calendar.date(from: calendar.dateComponents([.year, .month], from: tx.date))
                ?? tx.date
            var agg = byMerchant[name] ?? Agg()
            agg.total = ReportingService.saturatingAdd(agg.total, tx.amount.amountMinor)
            agg.count += 1
            agg.months.insert(monthStart)
            byMerchant[name] = agg
        }

        let threshold = Swift.max(1, minOccurrences)
        var recurringTotal: Int64 = 0, recurringCount = 0
        var oneOffTotal: Int64 = unnamedTotal, oneOffCount = unnamedCount
        var recurringMerchants: [RecurringMerchant] = []

        for (name, agg) in byMerchant {
            if agg.months.count >= threshold {
                recurringTotal = ReportingService.saturatingAdd(recurringTotal, agg.total)
                recurringCount += agg.count
                recurringMerchants.append(RecurringMerchant(
                    name: name,
                    total: Money(amountMinor: agg.total, currency: currency),
                    count: agg.count,
                    monthsSeen: agg.months.count
                ))
            } else {
                oneOffTotal = ReportingService.saturatingAdd(oneOffTotal, agg.total)
                oneOffCount += agg.count
            }
        }

        recurringMerchants.sort {
            $0.total.amountMinor != $1.total.amountMinor
                ? $0.total.amountMinor > $1.total.amountMinor
                : $0.name < $1.name
        }

        return RecurringSplit(
            currency: currency,
            recurringTotal: Money(amountMinor: recurringTotal, currency: currency),
            recurringCount: recurringCount,
            oneOffTotal: Money(amountMinor: oneOffTotal, currency: currency),
            oneOffCount: oneOffCount,
            recurringMerchants: recurringMerchants
        )
    }

    // MARK: - PE-055 Shared per-day net series (bucket once, derive everything)

    /// Bucket the per-day inflow/outflow/count for one currency **once** (PE-055). Pass the result to
    /// the `…(from:)` overloads below so the cash-flow screen — which renders the projection, runway,
    /// and calendar together — re-walks the transaction table a single time instead of three+ times.
    /// Purely additive: the original methods that take `transactions:` are unchanged.
    public func dailyNetSeries(
        currency: Currency,
        transactions: [Transaction],
        calendar: Calendar = ReportingService.reportCalendar
    ) -> DailyNetSeries {
        var byDay: [Date: DailyNet] = [:]
        var inByDay: [Date: Int64] = [:]
        var outByDay: [Date: Int64] = [:]
        var countByDay: [Date: Int] = [:]
        for tx in transactions where tx.amount.currency == currency && movement(tx).contributesToFlow {
            let day = calendar.startOfDay(for: tx.date)
            switch tx.direction {
            case .credit: inByDay[day] = ReportingService.saturatingAdd(inByDay[day] ?? 0, tx.amount.amountMinor)
            case .debit:  outByDay[day] = ReportingService.saturatingAdd(outByDay[day] ?? 0, tx.amount.amountMinor)
            case .transfer: break   // internal move — excluded from cash-flow in/out
            }
            countByDay[day, default: 0] += 1
        }
        for day in Set(inByDay.keys).union(outByDay.keys) {
            byDay[day] = DailyNet(
                day: day,
                inflowMinor: inByDay[day] ?? 0,
                outflowMinor: outByDay[day] ?? 0,
                count: countByDay[day] ?? 0
            )
        }
        return DailyNetSeries(currency: currency, byDay: byDay)
    }

    /// Contiguous per-day cash flow derived from a precomputed series (PE-055) — same contract as
    /// `dailyCashFlow(currency:transactions:)` but reuses the shared buckets.
    public func dailyCashFlow(
        from series: DailyNetSeries,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [DailyCashFlow] {
        let active = series.byDay.keys
        guard let earliest = active.min(), let latest = active.max() else { return [] }
        var result: [DailyCashFlow] = []
        // Retain all active dates across anomalously large spans without
        // materializing centuries of empty daily buckets.
        if (calendar.dateComponents([.day], from: earliest, to: latest).day ?? Int.max) > 3660 {
            return series.sortedDays.compactMap { day in
                guard let entry = series.byDay[day] else { return nil }
                return DailyCashFlow(day: day, inflow: Money(amountMinor: entry.inflowMinor, currency: series.currency),
                                     outflow: Money(amountMinor: entry.outflowMinor, currency: series.currency), count: entry.count)
            }
        }
        var cursor = calendar.startOfDay(for: earliest)
        while cursor <= latest {
            let bucket = series.byDay[cursor]
            result.append(DailyCashFlow(
                day: cursor,
                inflow: Money(amountMinor: bucket?.inflowMinor ?? 0, currency: series.currency),
                outflow: Money(amountMinor: bucket?.outflowMinor ?? 0, currency: series.currency),
                count: bucket?.count ?? 0
            ))
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            guard calendar.startOfDay(for: next) > cursor else { break }
            cursor = calendar.startOfDay(for: next)
        }
        return result
    }

    /// A single month's calendar grid derived from a precomputed series (PE-055) — same contract as
    /// `monthlyCalendar(currency:transactions:monthContaining:)`.
    public func monthlyCalendar(
        from series: DailyNetSeries,
        monthContaining now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [DailyCashFlow] {
        guard let monthInterval = calendar.dateInterval(of: .month, for: now) else { return [] }
        let monthStart = monthInterval.start
        let dayCount = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 0
        var result: [DailyCashFlow] = []
        for offset in 0..<dayCount {
            guard let day = calendar.date(byAdding: .day, value: offset, to: monthStart) else { break }
            let start = calendar.startOfDay(for: day)
            let bucket = series.byDay[start]
            result.append(DailyCashFlow(
                day: start,
                inflow: Money(amountMinor: bucket?.inflowMinor ?? 0, currency: series.currency),
                outflow: Money(amountMinor: bucket?.outflowMinor ?? 0, currency: series.currency),
                count: bucket?.count ?? 0
            ))
        }
        return result
    }

    /// Month-end projection derived from a precomputed series (PE-055) — same run-rate math as
    /// `monthEndProjection(currency:transactions:now:)`.
    public func monthEndProjection(
        from series: DailyNetSeries,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> MonthEndProjection? {
        guard let monthInterval = calendar.dateInterval(of: .month, for: now),
              let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count else { return nil }
        let monthStart = monthInterval.start
        let today = calendar.startOfDay(for: now)

        var actualNet: Int64 = 0
        for (day, bucket) in series.byDay where day >= monthStart && day <= today {
            actualNet = ReportingService.saturatingAdd(actualNet, bucket.netMinor)
        }

        let daysElapsed = elapsedDays(monthStart: monthStart, now: now, daysInMonth: daysInMonth, calendar: calendar)
        let projected: Int64 = daysElapsed >= daysInMonth
            ? actualNet
            : scaledRunRate(value: actualNet, daysInMonth: daysInMonth, daysElapsed: daysElapsed)

        return MonthEndProjection(
            currency: series.currency,
            monthStart: monthStart,
            daysElapsed: daysElapsed,
            daysInMonth: daysInMonth,
            actualNetMinor: actualNet,
            projectedNetMinor: projected
        )
    }

    /// Runway derived from a precomputed series (PE-055) — same burn math as
    /// `runway(balance:transactions:now:windowDays:)`.
    public func runway(
        from series: DailyNetSeries,
        balance: Money,
        now: Date = Date(),
        windowDays: Int = 30,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> RunwayEstimate {
        let window = Swift.max(1, windowDays)
        let today = calendar.startOfDay(for: now)
        let windowStart = calendar.date(byAdding: .day, value: -(window - 1), to: today) ?? today

        var burnTotal: Int64 = 0
        for (day, bucket) in series.byDay where day >= windowStart && day <= today {
            if bucket.netMinor < 0 { burnTotal += -bucket.netMinor }
        }
        let averageDailyBurn = burnTotal / Int64(window)

        let days: Int?
        if balance.amountMinor <= 0 {
            days = 0
        } else if averageDailyBurn <= 0 {
            days = nil
        } else {
            days = Int(balance.amountMinor / averageDailyBurn)
        }

        return RunwayEstimate(
            currency: series.currency,
            balance: balance,
            averageDailyBurnMinor: averageDailyBurn,
            days: days,
            windowDays: window
        )
    }

    // MARK: - NF-059 Forecast min-data gate (STS / runway / budget)

    /// The shared "enough history to forecast?" gate (NF-059). Counts the distinct days that had a
    /// qualifying debit within the trailing `windowDays`; a forecast view (safe-to-spend, runway,
    /// budget pacing) shows its figure only when `hasEnoughData`, otherwise renders an explicit
    /// "not enough data yet" state. Deterministic and free.
    public func forecastGate(
        currency: Currency,
        transactions: [Transaction],
        now: Date = Date(),
        windowDays: Int = 30,
        requiredSpendDays: Int = 5,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> ForecastDataGate {
        let window = Swift.max(1, windowDays)
        let today = calendar.startOfDay(for: now)
        let windowStart = calendar.date(byAdding: .day, value: -(window - 1), to: today) ?? today
        var activeDays = Set<Date>()
        for tx in transactions where tx.amount.currency == currency && movement(tx) == .spend {
            let day = calendar.startOfDay(for: tx.date)
            guard day >= windowStart, day <= today else { continue }
            activeDays.insert(day)
        }
        return ForecastDataGate(spendDays: activeDays.count, requiredDays: requiredSpendDays)
    }

    /// Gate computed from a precomputed series (PE-055) — same contract as `forecastGate(currency:…)`.
    public func forecastGate(
        from series: DailyNetSeries,
        now: Date = Date(),
        windowDays: Int = 30,
        requiredSpendDays: Int = 5,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> ForecastDataGate {
        let window = Swift.max(1, windowDays)
        let today = calendar.startOfDay(for: now)
        let windowStart = calendar.date(byAdding: .day, value: -(window - 1), to: today) ?? today
        let count = series.byDay.values.filter { $0.day >= windowStart && $0.day <= today && $0.outflowMinor > 0 }.count
        return ForecastDataGate(spendDays: count, requiredDays: requiredSpendDays)
    }

    // MARK: - NF-053 Bill-aware safe-to-spend

    /// Deterministic safe-to-spend for the rest of the current month (NF-053), in one currency.
    ///
    /// `plainMinor` = `balance − projected remaining outflow this month`, where the remaining outflow is
    /// the straight-line run-rate of this month's outflow over the days left (same discipline as the
    /// month-end projection). `committedMinor` = the sum of active `.debit` `RecurringItem` occurrences
    /// due from `now` through period end (reuses `BillIntelligenceService.billCalendar`), so
    /// `billAwareMinor` is the headline "free after rent/subs" figure. No AI, integer minor units.
    public func safeToSpend(
        currency: Currency,
        balance: Money,
        transactions: [Transaction],
        recurringItems: [RecurringItem] = [],
        now: Date = Date(),
        billIntelligence: BillIntelligenceService = BillIntelligenceService(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> SafeToSpend? {
        guard balance.currency == currency else { return nil }
        guard let monthInterval = calendar.dateInterval(of: .month, for: now),
              let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count else { return nil }
        let monthStart = monthInterval.start
        let today = calendar.startOfDay(for: now)

        // Outflow month-to-date (debits only), this currency.
        var outflowMTD: Int64 = 0
        for tx in transactions
        where tx.amount.currency == currency && movement(tx) == .spend {
            guard tx.date >= monthStart, tx.date <= now else { continue }
            outflowMTD = ReportingService.saturatingAdd(outflowMTD, tx.amount.amountMinor)
        }

        let daysElapsed = elapsedDays(monthStart: monthStart, now: now, daysInMonth: daysInMonth, calendar: calendar)
        let daysRemaining = Swift.max(0, daysInMonth - daysElapsed)
        // Straight-line projected outflow over the remaining days at the MTD daily burn rate.
        // (`scaledRunRate` scales by its second argument — here the remaining days — with overflow guard.)
        let projectedRemainingOutflow = scaledRunRate(value: outflowMTD, daysInMonth: daysRemaining, daysElapsed: daysElapsed)
        let plain = ReportingService.saturatingAdd(balance.amountMinor, -projectedRemainingOutflow)

        // Committed: active debit recurring obligations due from today through period end.
        let daysToPeriodEnd = Swift.max(0, calendar.dateComponents(
            [.day], from: today, to: calendar.startOfDay(for: monthInterval.end)
        ).day ?? daysRemaining)
        let scopedItems = recurringItems.filter { $0.amount.currency == currency }
        let bills = billIntelligence.billCalendar(
            items: scopedItems, within: max(0, daysToPeriodEnd - 1), from: now, calendar: calendar
        )
        // Overdue occurrences stay in the calendar. Reserve only occurrences
        // from today to the exclusive boundary of this report month.
        let commitments = bills.filter { $0.dueDate >= today && $0.dueDate < monthInterval.end }
        let committed = ReportingService.saturatingSum(commitments.map(\.amount.amountMinor))
        return SafeToSpend(currency: currency, plainMinor: plain, committedMinor: committed,
                           projectedMinor: projectedRemainingOutflow, commitments: commitments)
    }

    // MARK: - NF-062 Goal-from-surplus suggestion

    /// Suggest earmarking the recent monthly surplus into a goal (NF-062), when the month-end net has
    /// projected **positive** for at least `minPositiveMonths` consecutive recent months (this month
    /// inclusive). Deterministic trigger; returns `nil` when the streak isn't met. Suggestion only — it
    /// never creates a `GoalEntry`/`GoalAutoFundRule`; the UI confirms before any money is earmarked.
    /// The suggested amount is the **smallest** positive projected-net across the streak (conservative).
    public func surplusGoalSuggestion(
        currency: Currency,
        transactions: [Transaction],
        now: Date = Date(),
        minPositiveMonths: Int = 3,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> SurplusGoalSuggestion? {
        let required = Swift.max(1, minPositiveMonths)
        var streak = 0
        var smallestPositive = Int64.max
        var cursor = now
        // Walk back month by month; the current month uses the run-rate projection, prior whole months
        // use their actual net (a fully-elapsed month's projection equals its actual).
        for _ in 0..<(required + 2) {
            guard let proj = monthEndProjection(
                currency: currency, transactions: transactions, now: cursor, calendar: calendar
            ) else { break }
            guard proj.projectedNetMinor > 0 else { break }
            streak += 1
            smallestPositive = Swift.min(smallestPositive, proj.projectedNetMinor)
            guard let prevMonth = calendar.date(byAdding: .month, value: -1, to: cursor) else { break }
            cursor = prevMonth
            if streak >= required + 2 { break }
        }
        guard streak >= required, smallestPositive != Int64.max else { return nil }
        return SurplusGoalSuggestion(
            currency: currency, suggestedMinor: smallestPositive, positiveMonths: streak
        )
    }

    // MARK: - NF-071 Committed-vs-discretionary

    /// Committed (fixed) vs discretionary spend for one currency (NF-071), reusing the deterministic
    /// recurring classification from `recurringSplit`: a merchant charged across ≥`minOccurrences`
    /// distinct months is "committed", everything else (including unnamed debits) is discretionary.
    /// The budgeting-literacy framing — surfaces a fixed-cost ratio, not just a cadence split.
    public func committedSplit(
        currency: Currency,
        transactions: [Transaction],
        minOccurrences: Int = 2,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> CommittedSplit {
        let split = recurringSplit(
            currency: currency, transactions: transactions,
            minOccurrences: minOccurrences, calendar: calendar
        )
        return CommittedSplit(
            currency: currency,
            committedMinor: split.recurringTotal.amountMinor,
            discretionaryMinor: split.oneOffTotal.amountMinor
        )
    }

    /// The committed-vs-discretionary trend over the last `months` calendar months (NF-071), oldest →
    /// newest, so a report can chart the fixed-cost ratio over time. Each point classifies recurrence
    /// using the **full** transaction history (so a merchant's monthly cadence is visible) but sums only
    /// that month's debits into the point.
    public func committedTrend(
        currency: Currency,
        transactions: [Transaction],
        months: Int = 6,
        now: Date = Date(),
        minOccurrences: Int = 2,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [CommittedTrendPoint] {
        let count = Swift.max(1, months)
        // Classify recurrence once over all history → the set of "committed" merchant names.
        let full = recurringSplit(
            currency: currency, transactions: transactions,
            minOccurrences: minOccurrences, calendar: calendar
        )
        let committedNames = Set(full.recurringMerchants.map { $0.name })

        // Bucket every scoped debit into its month once (single O(T) pass) so the per-month loop below
        // reads a small map instead of re-scanning the full transaction list per point.
        var committedByMonth: [Date: Int64] = [:]
        var discretionaryByMonth: [Date: Int64] = [:]
        for tx in transactions
        where tx.amount.currency == currency && movement(tx) == .spend {
            guard let monthStart = calendar.dateInterval(of: .month, for: tx.date)?.start else { continue }
            if let name = tx.merchantName, !name.isEmpty, committedNames.contains(name) {
                committedByMonth[monthStart] = ReportingService.saturatingAdd(committedByMonth[monthStart] ?? 0, tx.amount.amountMinor)
            } else {
                discretionaryByMonth[monthStart] = ReportingService.saturatingAdd(discretionaryByMonth[monthStart] ?? 0, tx.amount.amountMinor)
            }
        }

        var points: [CommittedTrendPoint] = []
        for offset in stride(from: count - 1, through: 0, by: -1) {
            guard let monthDate = calendar.date(byAdding: .month, value: -offset, to: now),
                  let interval = calendar.dateInterval(of: .month, for: monthDate) else { continue }
            points.append(CommittedTrendPoint(
                monthStart: interval.start,
                split: CommittedSplit(
                    currency: currency,
                    committedMinor: committedByMonth[interval.start] ?? 0,
                    discretionaryMinor: discretionaryByMonth[interval.start] ?? 0
                )
            ))
        }
        return points
    }
}
