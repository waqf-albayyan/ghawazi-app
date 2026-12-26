// [comp pilot] merge target: iOS App/Ghawazi/Services/SubscriptionSummaryService.swift — implemented
//
// Feature #9 — Subscriptions as a first-class (free) surface. PURE, Sendable summary math over the
// EXISTING `RecurringItem` model (no new store). Mirrors the discipline of `BillIntelligenceService`
// and `RecurringCalculator`: stateless value type, money stays in **integer minor units** (never
// assumes 2 decimals — OMR is 3), no implicit FX (one dominant currency, others noted and skipped),
// Gregorian / Asia-Muscat report calendar by default. Zero Apple-UI / persistence dependencies so it
// is trivially testable and reusable on Android. Nothing here touches the network or AI.
//
// "Subscription" here means a `RecurringItem` with `.debit` direction and `isActive == true`; recurring
// income (`.credit`) and paused items are never counted.
import Foundation

/// Headline totals for the Subscriptions surface, all in one `currency` (integer minor units).
///
/// One currency only — there is no implicit FX. When active subscriptions span several currencies the
/// summary keeps the **dominant** (most-common) one and reports the rest in `skippedCurrencies` so the
/// UI can disclose "N other currencies not shown".
public struct SubscriptionSummary: Hashable, Sendable {
    /// Sum of every counted item's amount normalized to a monthly figure (see
    /// `SubscriptionSummaryService.monthlyEquivalentMinor`).
    public let monthlyAverageMinor: Int64
    /// Sum of the raw amounts of counted items whose `nextDueDate` falls inside the calendar month that
    /// contains `now` — the actual cash leaving this month.
    public let dueThisMonthMinor: Int64
    /// Annual run-rate = `monthlyAverageMinor * 12`. Chosen over "sum of due dates in the year" because
    /// it always reconciles exactly with the headline monthly figure (year = 12 × month), which is the
    /// clearer story for a user; occurrence-counting would drift against the monthly number.
    public let totalThisYearMinor: Int64
    /// The dominant currency the figures above are expressed in.
    public let currency: Currency
    /// Number of active debit items **counted** — i.e. those in `currency`. Items in other currencies
    /// are excluded (see `skippedCurrencies`), never blended.
    public let activeCount: Int
    /// Currencies present among active debit items but NOT the dominant one — excluded from every figure
    /// above (no FX). Empty in the common single-currency case. Sorted by ISO code.
    public let skippedCurrencies: [Currency]

    public init(
        monthlyAverageMinor: Int64,
        dueThisMonthMinor: Int64,
        totalThisYearMinor: Int64,
        currency: Currency,
        activeCount: Int,
        skippedCurrencies: [Currency]
    ) {
        self.monthlyAverageMinor = monthlyAverageMinor
        self.dueThisMonthMinor = dueThisMonthMinor
        self.totalThisYearMinor = totalThisYearMinor
        self.currency = currency
        self.activeCount = activeCount
        self.skippedCurrencies = skippedCurrencies
    }

    // Money accessors — always format via `Money.displayString`, never hand-rolled.
    public var monthlyAverage: Money { Money(amountMinor: monthlyAverageMinor, currency: currency) }
    public var dueThisMonth: Money { Money(amountMinor: dueThisMonthMinor, currency: currency) }
    public var totalThisYear: Money { Money(amountMinor: totalThisYearMinor, currency: currency) }

    /// `true` when there is nothing to summarize (no active debit subscriptions).
    public var isEmpty: Bool { activeCount == 0 }
    /// `true` when at least one active subscription was skipped for being in another currency.
    public var hasSkippedCurrencies: Bool { !skippedCurrencies.isEmpty }

    /// An empty summary (no active subscriptions) in `currency` (defaults to OMR).
    public static func empty(currency: Currency = .omr) -> SubscriptionSummary {
        SubscriptionSummary(
            monthlyAverageMinor: 0, dueThisMonthMinor: 0, totalThisYearMinor: 0,
            currency: currency, activeCount: 0, skippedCurrencies: []
        )
    }
}

/// Pure summary math for the Subscriptions surface. Stateless — pass the recurring set, get the totals.
public struct SubscriptionSummaryService: Sendable {

    public init() {}

    /// Summarize the active debit subscriptions in `items`.
    ///
    /// - Keeps a single **dominant** currency (the one carried by the most active debit items; ties
    ///   prefer OMR, then the lexicographically-smaller ISO code). Items in any other currency are not
    ///   blended — they are returned in `SubscriptionSummary.skippedCurrencies`.
    /// - `monthlyAverage` sums each counted item's monthly-normalized amount.
    /// - `dueThisMonth` sums the raw amounts of counted items whose `nextDueDate` is in the month
    ///   containing `now`.
    /// - `totalThisYear` is `monthlyAverage × 12` (annual run-rate that reconciles with the monthly).
    ///
    /// `calendar` defaults to the app's Asia-Muscat report calendar so month bucketing agrees with
    /// Home/Reports; tests pass an explicit calendar for determinism.
    public func summarize(
        _ items: [RecurringItem],
        now: Date = Date(),
        // merge-dep: ReportingService.reportCalendar (app Service) — pins Gulf zone for month bucketing.
        calendar: Calendar = ReportingService.reportCalendar
    ) -> SubscriptionSummary {
        let active = items.filter { $0.isActive && $0.direction == .debit }
        guard !active.isEmpty else { return .empty() }

        let dominant = Self.dominantCurrency(of: active)
        let counted = active.filter { $0.amount.currency == dominant }
        let skipped = Set(active.map { $0.amount.currency })
            .subtracting([dominant])
            .sorted { $0.code < $1.code }

        // Monthly average — sum of per-item monthly-equivalents, clamped against Int64 overflow.
        var monthlyMinor: Int64 = 0
        for item in counted {
            monthlyMinor = Self.clampedAdd(monthlyMinor, Self.monthlyEquivalentMinor(of: item))
        }

        // Due this month — sum EVERY occurrence of each item that lands inside the current month, not just
        // whether the single stored `nextDueDate` happens to fall in it (C-01). That naive check undercounts
        // a weekly/biweekly item (only its next single date was counted, not the 4-5 times it actually
        // recurs this month) and zeroes out a monthly+ item the moment `nextDueDate` rolls into next month
        // even though it already had (or still has) an occurrence THIS month. `occurrenceDates` walks the
        // cadence backward/forward from `nextDueDate` to find every true occurrence in the interval.
        var dueMinor: Int64 = 0
        if let month = calendar.dateInterval(of: .month, for: now) {
            for item in counted {
                let occurrences = Self.occurrenceDates(of: item, in: month, calendar: calendar)
                for _ in occurrences {
                    dueMinor = Self.clampedAdd(dueMinor, item.amount.amountMinor)
                }
            }
        }

        let yearMinor = Self.clampedMultiply(monthlyMinor, 12)

        return SubscriptionSummary(
            monthlyAverageMinor: monthlyMinor,
            dueThisMonthMinor: dueMinor,
            totalThisYearMinor: yearMinor,
            currency: dominant,
            activeCount: counted.count,
            skippedCurrencies: skipped
        )
    }

    // MARK: - Normalization

    /// One item's amount normalized to a **monthly** figure in minor units, rounded to nearest:
    /// weekly ×52⁄12, biweekly ×26⁄12, monthly ×1, quarterly ÷3, yearly ÷12. Integer math throughout
    /// (no float money); the `× numerator` step is overflow-clamped like `Money`/`BillIntelligenceService`.
    public static func monthlyEquivalentMinor(of item: RecurringItem) -> Int64 {
        let amount = item.amount.amountMinor
        let num: Int64
        let den: Int64
        switch item.frequency {
        case .weekly:    num = 52; den = 12
        case .biweekly:  num = 26; den = 12
        case .monthly:   num = 1;  den = 1
        case .quarterly: num = 1;  den = 3
        case .yearly:    num = 1;  den = 12
        }
        let (product, overflowed) = amount.multipliedReportingOverflow(by: num)
        let scaled = overflowed ? (amount < 0 ? Int64.min : Int64.max) : product
        return roundedDivide(scaled, by: den)
    }

    // MARK: - Occurrence iteration (C-01)

    /// Upper bound on the backward/forward steps `occurrenceDates` will take. Far more than any realistic
    /// single calendar month could contain even at the shortest (weekly) cadence, so a pathological or
    /// non-advancing calendar can never hang — the walk just stops finding further occurrences.
    static let maxOccurrenceSteps = 400

    /// Every occurrence of `item`'s cadence that falls inside `interval` — zero, one, or several (a
    /// weekly/biweekly item can recur multiple times in one month). Walks `nextDueDate` backward one period
    /// at a time until it can no longer be inside `interval` (never earlier than `item.createdAt` — the
    /// item didn't exist yet before that, so no phantom pre-creation occurrence is invented), then walks
    /// forward from there collecting every date that lands in `interval`.
    static func occurrenceDates(of item: RecurringItem, in interval: DateInterval, calendar: Calendar) -> [Date] {
        guard interval.start < interval.end else { return [] }
        // Preserve the stored anchor after walking backwards across a short month.
        var history: [Date] = []
        var previous = item.nextDueDate
        while previous > interval.start && history.count < maxOccurrenceSteps {
            let earlier: Date
            if let hijri = item.hijriRecurrence {
                earlier = HawlClock.hijriCalendar.date(byAdding: hijri == .hijriMonthly ? .month : .year,
                                                      value: -1, to: previous) ?? previous
            } else {
                earlier = previousOccurrence(before: previous, frequency: item.frequency, calendar: calendar)
            }
            guard earlier < previous, earlier >= item.createdAt else { break }
            history.append(earlier)
            previous = earlier
        }
        let upcoming = item.occurrences(through: interval.end, calendar: calendar, limit: maxOccurrenceSteps)
        return (Array(history.reversed()) + upcoming).filter { $0 >= interval.start && $0 < interval.end }
    }

    /// Steps `date` back by one period of `frequency` — the inverse of `RecurrenceFrequency.nextDate`,
    /// using the identical calendar-component mapping so walking back then forward lands exactly on the
    /// original date. Duplicated locally rather than added to `RecurrenceFrequency` in the Domain layer,
    /// which comp/ does not own (see the file-level merge note) — this is a private, comp-local mirror.
    private static func previousOccurrence(before date: Date, frequency: RecurrenceFrequency, calendar: Calendar) -> Date {
        let component: Calendar.Component
        let value: Int
        switch frequency {
        case .weekly:    component = .day;   value = 7
        case .biweekly:  component = .day;   value = 14
        case .monthly:   component = .month; value = 1
        case .quarterly: component = .month; value = 3
        case .yearly:    component = .year;  value = 1
        }
        return calendar.date(byAdding: component, value: -value, to: date) ?? date
    }

    // MARK: - Helpers

    /// The currency carried by the most active items; ties prefer OMR, then the smaller ISO code.
    /// Assumes `items` is non-empty (callers guard) — falls back to OMR defensively.
    static func dominantCurrency(of items: [RecurringItem]) -> Currency {
        var counts: [String: (currency: Currency, count: Int)] = [:]
        for item in items {
            let cur = item.amount.currency
            counts[cur.code, default: (cur, 0)].count += 1
        }
        let winner = counts.values.max { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count < rhs.count }
            // Equal counts: OMR wins; otherwise the *smaller* code wins (so return the "larger" as max=false).
            if lhs.currency.code == "OMR" { return false }
            if rhs.currency.code == "OMR" { return true }
            return lhs.currency.code > rhs.currency.code
        }
        return winner?.currency ?? .omr
    }

    /// Round `value / divisor` to the nearest integer, half away from zero. Overflow-safe.
    static func roundedDivide(_ value: Int64, by divisor: Int64) -> Int64 {
        guard divisor > 1 else { return value }   // ÷1 (and defensive ÷0/negative) — nothing to round
        let half = divisor / 2
        if value >= 0 {
            let (bumped, overflowed) = value.addingReportingOverflow(half)
            return overflowed ? value / divisor : bumped / divisor
        } else {
            let (bumped, overflowed) = value.subtractingReportingOverflow(half)
            return overflowed ? value / divisor : bumped / divisor
        }
    }

    /// `a + b` clamped to the Int64 boundary instead of trapping (matches Money's overflow posture).
    static func clampedAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflowed) = a.addingReportingOverflow(b)
        return overflowed ? (b > 0 ? Int64.max : Int64.min) : sum
    }

    /// `a * b` clamped to the Int64 boundary instead of trapping.
    static func clampedMultiply(_ a: Int64, _ b: Int64) -> Int64 {
        let (product, overflowed) = a.multipliedReportingOverflow(by: b)
        return overflowed ? (a < 0 ? Int64.min : Int64.max) : product
    }
}
