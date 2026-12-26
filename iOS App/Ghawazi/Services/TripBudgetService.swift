// Per-trip budget & daily-allowance progress (Premium) — pure integer-minor-unit arithmetic.
import Foundation

/// Live progress of a trip against its budget and per-day allowance, in the TRIP currency.
///
/// All figures are integer minor units; "spent" is debits in the trip's currency that fall inside the
/// trip window (mirrors `ReportingService`/`EnvelopeProgress`: same-currency debits only, no implicit
/// FX). `progressBasisPoints` is integer 0…10000 so no `Double` enters the model.
public struct TripBudgetProgress: Hashable, Sendable {
    public let trip: Trip
    public let currency: Currency
    /// Total spent on the trip so far (trip-currency debits in window).
    public let spent: Money
    /// Resolved total budget (explicit `budgetMinor`, else `dailyAllowance × dayCount`, else nil).
    public let budget: Money?
    /// Remaining against the budget (budget − spent); nil when no budget is set.
    public let remaining: Money?
    /// Budget progress 0…10000 bp (capped for display); nil with no budget.
    public let progressBasisPoints: Int?
    public let isOverBudget: Bool

    /// Resolved per-day allowance (explicit, else budget ÷ dayCount); nil when neither is set.
    public let dailyAllowance: Money?
    /// What the user *should* have spent by `daysElapsed` to stay on pace (allowance × daysElapsed).
    public let pacedAllowance: Money?
    /// True when spend has exceeded the paced allowance (spending faster than the day-rate allows).
    public let isOverDailyPace: Bool
    /// Average spent per ELAPSED day so far (spent ÷ daysElapsed), for "you're averaging X/day".
    public let averagePerDay: Money

    public var hasBudget: Bool { budget != nil }
}

/// Computes trip spend + budget/allowance progress. Pure, Sendable, integer minor units. The premium
/// gate is applied by the CALLER (UI reads `env.entitlement`); this stays a testable value type.
public struct TripBudgetService: Sendable {

    public init() {}

    /// Preserve the travel ledger's balance-affecting debit rule (including reversals),
    /// while excluding both legs of internal transfers.
    static func includesDebit(_ tx: Transaction) -> Bool {
        tx.direction == .debit && tx.status.affectsBalance && !tx.excludedFromReports
            && !ReportingService.isTransfer(tx, [])
    }

    /// Total spent on `trip` from `transactions`: debits in the trip currency whose date is in the trip
    /// window. No implicit FX — foreign-currency rows are ignored here (they belong to other reports).
    public func spent(on trip: Trip, transactions: [Transaction]) -> Money {
        let currency = trip.tripCurrency
        var minor: Int64 = 0
        // FX-16: match on currency CODE, not the full `Currency` (code+scale). A row that arrived with a
        // mismatched `minorUnitScale` for the same code would otherwise be silently dropped from the total.
        for tx in transactions where TripBudgetService.includesDebit(tx) && trip.covers(tx.date) {
            // A settled foreign purchase retains both the receipt and the booked debit.
            // Count exactly one matching amount without using today's rate.
            let amount = tx.originalAmount.flatMap { $0.currency == currency ? $0 : nil } ?? tx.amount
            guard amount.currency.code == currency.code else { continue }
            // PERF-243/PERF-193: saturating add (mirrors `ReportingService`/`Money.adding` overflow
            // discipline) — a pathological dataset must not wrap `Int64` and poison the trip total with a
            // garbage negative figure. A clamped total reads as "impossibly large" instead.
            minor = ReportingService.saturatingAdd(minor, amount.amountMinor)
        }
        return Money(amountMinor: minor, currency: currency)
    }

    /// Full budget/allowance progress for `trip`.
    public func progress(
        for trip: Trip,
        transactions: [Transaction],
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> TripBudgetProgress {
        let spent = spent(on: trip, transactions: transactions)
        return progress(for: trip, spent: spent, now: now, calendar: calendar)
    }

    /// Progress from already-resolved trip-currency spend. Snapshot owners can cache the ledger
    /// aggregation while still refreshing elapsed-day pacing as `now` advances.
    public func progress(
        for trip: Trip,
        spent: Money,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> TripBudgetProgress {
        let currency = trip.tripCurrency
        let dayCount = trip.dayCount(calendar: calendar)
        let elapsed = trip.daysElapsed(now: now, calendar: calendar)

        // Resolve budget: explicit, else allowance × days.
        let budgetMinor: Int64? = trip.budgetMinor
            ?? trip.dailyAllowanceMinor.map { $0 * Int64(dayCount) }
        let budget = budgetMinor.map { Money(amountMinor: $0, currency: currency) }

        // Resolve daily allowance: explicit, else budget ÷ days.
        let allowanceMinor: Int64? = trip.dailyAllowanceMinor
            ?? trip.budgetMinor.map { $0 / Int64(max(1, dayCount)) }
        let dailyAllowance = allowanceMinor.map { Money(amountMinor: $0, currency: currency) }

        // Budget progress.
        let remaining: Money?
        let progressBP: Int?
        let isOverBudget: Bool
        if let b = budgetMinor {
            remaining = Money(amountMinor: b - spent.amountMinor, currency: currency)
            if b > 0 {
                let bp = Int((spent.amountMinor * 10_000) / b)
                progressBP = min(10_000, max(0, bp))
                isOverBudget = spent.amountMinor > b
            } else {
                progressBP = 0
                isOverBudget = spent.amountMinor > 0
            }
        } else {
            remaining = nil; progressBP = nil; isOverBudget = false
        }

        // Daily pacing. `elapsed` is 0 before departure (FX-17/FX-18: no day has elapsed), 1…dayCount
        // during, and frozen at dayCount after the trip ends. Paced allowance and average-per-day are
        // driven from that same `elapsed` so the not-started/finished states stay consistent (FX-18).
        //
        // FX-19/FX-20: a derived per-day allowance is `budget / dayCount` truncated, so multiplying it
        // back never reaches the full budget on the last day (paced 99.995 for a 100.000 budget), which
        // would flag `isOverDailyPace` on the final day for a user who spent exactly to budget. Cap paced
        // spend at the budget so the last elapsed day reaches the true budget, and keep the derived
        // allowance/budget pair from contradicting `remaining`.
        let pacedMinor: Int64? = allowanceMinor.map { allowance in
            let raw = allowance * Int64(elapsed)
            if let b = budgetMinor, elapsed >= dayCount { return b } // last day: hit the exact budget
            if let b = budgetMinor { return min(raw, b) }            // never pace above the budget
            return raw
        }
        let pacedAllowance = pacedMinor.map { Money(amountMinor: $0, currency: currency) }
        let isOverDailyPace = pacedMinor.map { spent.amountMinor > $0 } ?? false
        // FX-18: mirror the paced figure — before departure (elapsed 0) nothing has been spent "per day",
        // so the average is 0, not `spent / 1`.
        let averagePerDay = elapsed > 0
            ? Money(amountMinor: spent.amountMinor / Int64(elapsed), currency: currency)
            : Money(amountMinor: 0, currency: currency)

        return TripBudgetProgress(
            trip: trip,
            currency: currency,
            spent: spent,
            budget: budget,
            remaining: remaining,
            progressBasisPoints: progressBP,
            isOverBudget: isOverBudget,
            dailyAllowance: dailyAllowance,
            pacedAllowance: pacedAllowance,
            isOverDailyPace: isOverDailyPace,
            averagePerDay: averagePerDay
        )
    }
}

// MARK: - NF-060 — Per-category daily allowance ---------------------------------------------------
//
// "You can still spend X today in Food and stay under budget." This mirrors the trip daily-allowance
// math (above) for a *category* budget: take what's left of the category's budget this period and
// divide it by the number of days remaining in the reset cycle, giving a calm "safe to spend today"
// figure. Pure, `Sendable`, integer minor units — no `Double` enters the model. Budgeting is the
// NF-060 Premium subsystem; the gate is the CALLER's (UI reads `env.entitlement`), so this stays a
// testable value type.
//
// The persisted budget base isn't built yet, so the period window / day-count math is delegated to
// `BudgetEngine` (which already resolves calendar-month and pay-cycle boundaries) and the category's
// spend is computed from the same same-currency-debits rule used everywhere else.

/// A category budget's "safe to spend today" picture for the active reset period.
///
/// All figures are integer minor units in the budget currency. `remaining` is signed (negative when
/// the category is already overspent); `allowanceToday` is the calm headline — what the user can still
/// spend in this category *today* and stay on pace through the rest of the period. It never goes below
/// zero (a negative remaining yields a zero allowance, not a negative one).
public struct CategoryDailyAllowance: Hashable, Sendable {
    public let currency: Currency
    /// The category this allowance is for; `nil` mirrors the "uncategorised" bucket.
    public let categoryId: UUID?
    /// The category's budget for one full period.
    public let target: Money
    /// Same-currency debits in this category inside the active period window.
    public let spent: Money
    /// `target − spent` (signed; negative when overspent).
    public let remaining: Money
    /// Whole days elapsed in the period so far (1…total).
    public let daysElapsed: Int
    /// Total days in the period.
    public let daysTotal: Int
    /// Days still left in the period, INCLUDING today (`total − elapsed + 1`, ≥ 1). Today counts so the
    /// headline answers "what can I spend *today*", not "starting tomorrow".
    public let daysRemaining: Int
    /// The calm headline: `max(0, remaining) ÷ daysRemaining` — what's still safe to spend today and
    /// stay under budget for the rest of the period. Zero when overspent or nothing's left.
    public let allowanceToday: Money
    /// On-pace daily rate for the WHOLE period (`max(0, target) ÷ daysTotal`) — a steadier reference
    /// than `allowanceToday`, which absorbs any under/over-spend so far into the remaining days.
    public let evenDailyRate: Money

    /// True when the category is already over its period budget (`remaining < 0`).
    public var isOverBudget: Bool { remaining.amountMinor < 0 }
    /// True when there's nothing left to spend today without going over.
    public var isExhausted: Bool { allowanceToday.amountMinor == 0 }
}

extension TripBudgetService {

    /// Per-category daily allowance for the active reset period (NF-060).
    ///
    /// Resolves the period window via `BudgetEngine` (so it honours `.calendarMonth` and `.payCycle`
    /// resets exactly like the rest of the budget engine), sums this category's same-currency debits in
    /// that window, then divides what's left by the days remaining (today inclusive). Deterministic —
    /// same inputs, same figure; offline; no AI.
    ///
    /// - Parameters:
    ///   - target: The category's budget for ONE period (its currency is the budget currency).
    ///   - categoryId: The category to scope spend to (`nil` = the uncategorised bucket).
    ///   - transactions: Rows to draw spend from; only same-currency debits in-window for this category
    ///     count (no implicit FX), matching `BudgetEngine.spent`.
    ///   - reset / payday: The reset rule and (pay-cycle only) payday, forwarded to `BudgetEngine`.
    public func categoryDailyAllowance(
        target: Money,
        categoryId: UUID?,
        transactions: [Transaction],
        reset: BudgetPeriodReset = .calendarMonth,
        payday: Int = BudgetEngine.defaultPayday,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,
        engine: BudgetEngine = BudgetEngine()
    ) -> CategoryDailyAllowance {
        let currency = target.currency
        let window = engine.periodWindow(containing: now, reset: reset, payday: payday, calendar: calendar)
        let spent = engine.spent(
            in: window,
            currency: currency,
            transactions: transactions,
            categoryId: categoryId
        )
        let day = engine.periodDayProgress(reference: now, reset: reset, payday: payday, calendar: calendar)
        return Self.allowance(
            target: target,
            spent: spent,
            categoryId: categoryId,
            elapsed: day.elapsed,
            total: day.total
        )
    }

    /// Pure allowance math from an ALREADY-resolved remaining picture — for callers (e.g. the persisted
    /// budget base, once built) that already hold the category's spend and the period's day progress and
    /// don't want this service to re-scan transactions. `elapsed`/`total` are clamped to ≥ 1.
    public func categoryDailyAllowance(
        target: Money,
        spent: Money,
        categoryId: UUID?,
        daysElapsed: Int,
        daysTotal: Int
    ) -> CategoryDailyAllowance {
        Self.allowance(
            target: target,
            spent: spent,
            categoryId: categoryId,
            elapsed: daysElapsed,
            total: daysTotal
        )
    }

    /// Shared, dependency-free allowance computation. `spent` is assumed same-currency as `target`
    /// (callers above guarantee it). Days are clamped to ≥ 1 so division is always safe.
    private static func allowance(
        target: Money,
        spent: Money,
        categoryId: UUID?,
        elapsed: Int,
        total: Int
    ) -> CategoryDailyAllowance {
        let currency = target.currency
        let totalDays = max(1, total)
        let elapsedDays = min(max(1, elapsed), totalDays)
        let daysRemaining = max(1, totalDays - elapsedDays + 1) // today counts

        let remainingMinor = target.amountMinor - spent.amountMinor
        let spendableMinor = max(0, remainingMinor)
        let allowanceMinor = spendableMinor / Int64(daysRemaining)
        let evenRateMinor = max(0, target.amountMinor) / Int64(totalDays)

        return CategoryDailyAllowance(
            currency: currency,
            categoryId: categoryId,
            target: target,
            spent: Money(amountMinor: spent.amountMinor, currency: currency),
            remaining: Money(amountMinor: remainingMinor, currency: currency),
            daysElapsed: elapsedDays,
            daysTotal: totalDays,
            daysRemaining: daysRemaining,
            allowanceToday: Money(amountMinor: allowanceMinor, currency: currency),
            evenDailyRate: Money(amountMinor: evenRateMinor, currency: currency)
        )
    }
}
