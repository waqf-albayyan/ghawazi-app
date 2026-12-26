// Pay-cycle budgeting (NF-066) + zero-based "available to budget" surface (NF-067).
//
// Pure, `Sendable`, integer-minor-unit arithmetic — no `Double` enters the model. Mirrors the
// discipline of `TripBudgetService` / `EnvelopeScheduler`: same-currency rows only (no implicit FX),
// basis-point progress (0…10000), and the premium gate applied by the CALLER (UI reads
// `env.entitlement`), so this stays a testable value type.
//
// Both features are premium budgeting (parent NF-060). NF-060's persisted budget base is not yet
// built; this engine therefore takes its inputs as plain parameters (a target amount, a payday, the
// category allocations, the transactions) rather than reaching into a store, so it composes with the
// budget base once that lands without a signature change.
import Foundation

// MARK: - NF-066 — Pay-cycle budgeting period -----------------------------------------------------
//
// A budget normally resets on the calendar month. For users paid mid-month, that boundary is wrong:
// salary lands on (say) the 25th and the "month" of spending they care about runs payday→payday.
// FB2-41 already gives a pay-cycle *view* (`ReportingService.payCycleReport`); this applies the same
// cycle to a budget's *reset boundary* so "spent this period" and "remaining" align with payday.

/// How a budget's period boundary is chosen. String raw values are persisted (a stored budget keeps
/// its reset rule across launches) — do not change them.
public enum BudgetPeriodReset: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Reset on the 1st of each calendar month (today's default behavior).
    case calendarMonth
    /// Reset on the salary cycle: the most recent payday on or before the date, payday→next payday.
    case payCycle

    public var id: String { rawValue }

    public var displayNameEn: String {
        switch self {
        case .calendarMonth: return "Calendar month"
        case .payCycle:      return "Pay cycle (payday → payday)"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .calendarMonth: return "الشهر الميلادي"
        case .payCycle:      return "دورة الراتب (من راتب إلى راتب)"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }
}

/// Live progress of a budget against its target for the period *containing* a reference date.
///
/// Integer minor units throughout. `spent` is same-currency debits (excluding `excludedFromReports`)
/// that fall inside the resolved window; `progressBasisPoints` is integer 0…10000 (capped for display)
/// while `isOverBudget` still flags a true overrun.
public struct PayCycleBudgetProgress: Hashable, Sendable {
    public let currency: Currency
    public let reset: BudgetPeriodReset
    /// Inclusive window the budget covers for the reference date (payday→day-before-next-payday, or the
    /// calendar month). Lower bound is the period start; upper bound is the last instant before reset.
    public let windowStart: Date
    public let windowEnd: Date
    /// Total budgeted for one period.
    public let target: Money
    /// Same-currency debits inside the window.
    public let spent: Money
    /// `target − spent` (signed; negative when overspent).
    public let remaining: Money
    /// Budget progress 0…10000 bp (capped); 0 when target is 0.
    public let progressBasisPoints: Int
    public let isOverBudget: Bool

    /// The inclusive window as a range (start ≤ end).
    public var window: ClosedRange<Date> {
        windowStart <= windowEnd ? windowStart...windowEnd : windowEnd...windowStart
    }
}

/// Computes a budget's active period window and spend/progress under a chosen reset rule.
///
/// Pure & `Sendable`; the premium gate (budgeting is NF-060 Premium) is the caller's. Pay-cycle math
/// is delegated to `ReportingService.payCycleStart` so the cycle boundary agrees everywhere.
public struct BudgetEngine: Sendable {

    private let transferCategoryIds: Set<UUID>
    private let accountCurrencies: [UUID: Currency]

    public init(transferCategoryIds: Set<UUID> = [], accountCurrencies: [UUID: Currency] = [:]) {
        self.transferCategoryIds = transferCategoryIds
        self.accountCurrencies = accountCurrencies
    }

    private func movement(_ tx: Transaction) -> ReportingService.Movement {
        ReportingService.movement(tx, transferCategoryIds: transferCategoryIds, accountCurrencies: accountCurrencies)
    }

    /// Default payday day-of-month when the user hasn't set one (mirrors common Gulf payroll). Clamped
    /// to 1…28 by `ReportingService.payCycleStart`, so month length never skips a cycle.
    public static let defaultPayday = 25

    // MARK: Period window

    /// The inclusive window of the budget period that *contains* `reference`, under `reset`.
    ///
    /// - `.calendarMonth`: the natural calendar month containing `reference`.
    /// - `.payCycle`: from the most recent payday on/before `reference` to the instant before the next
    ///   payday. `payday` is clamped to 1…28 (so February always has the day). Reuses
    ///   `ReportingService.payCycleStart` for the lower bound.
    public func periodWindow(
        containing reference: Date = Date(),
        reset: BudgetPeriodReset,
        payday: Int = BudgetEngine.defaultPayday,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> ClosedRange<Date> {
        switch reset {
        case .calendarMonth:
            let interval = calendar.dateInterval(of: .month, for: reference)
            let start = interval?.start ?? calendar.startOfDay(for: reference)
            let boundary = interval?.end ?? calendar.date(byAdding: .month, value: 1, to: start) ?? start
            let end = Date(timeIntervalSinceReferenceDate: boundary.timeIntervalSinceReferenceDate.nextDown)
            return start...max(start, end)
        case .payCycle:
            let reporting = ReportingService()
            let start = reporting.payCycleStart(for: reference, payday: payday, calendar: calendar)
            // FIN-04: re-clamp the next payday per month rather than adding one calendar month to the
            // clamped start. For a payday-31 user, start + 1 month on Jan-31 yields Feb-28 — a day before
            // the real Feb-28/Mar payday boundary — drifting the window. Anchor on the LAST day of the
            // next calendar month (guaranteed on/after that month's clamped payday), then re-derive via
            // payCycleStart so March lands on Mar-31 exactly. Mirrors ReportingService bug-62.
            var nextStart = start
            if let nextMonth = calendar.date(byAdding: .month, value: 1, to: start),
               let nextMonthRange = calendar.range(of: .day, in: .month, for: nextMonth) {
                var lastComps = calendar.dateComponents([.year, .month], from: nextMonth)
                lastComps.day = nextMonthRange.count
                if let nextMonthLast = calendar.date(from: lastComps) {
                    let candidate = reporting.payCycleStart(for: nextMonthLast, payday: payday, calendar: calendar)
                    if candidate > start { nextStart = candidate }
                }
            }
            let end = Date(timeIntervalSinceReferenceDate: nextStart.timeIntervalSinceReferenceDate.nextDown)
            return start...max(start, end)
        }
    }

    /// Same-currency debits inside `window`, excluding `excludedFromReports` rows (mirrors
    /// `ReportingService`). Integer minor units. Optionally scoped to a single category.
    public func spent(
        in window: ClosedRange<Date>,
        currency: Currency,
        transactions: [Transaction],
        categoryId: UUID? = nil
    ) -> Money {
        var minor: Int64 = 0
        for tx in transactions where tx.amount.currency == currency && movement(tx) == .spend
            && window.contains(tx.date)
            && (categoryId == nil || tx.categoryId == categoryId) {
            minor = ReportingService.saturatingAdd(minor, tx.amount.amountMinor)
        }
        return Money(amountMinor: minor, currency: currency)
    }

    /// Full budget progress for the period containing `reference`, under `reset`.
    ///
    /// `target` is the budget for ONE period (same currency as the budget). `payday` is only consulted
    /// for `.payCycle`. Deterministic — same inputs, same window and figures.
    public func progress(
        target: Money,
        reset: BudgetPeriodReset,
        transactions: [Transaction],
        payday: Int = BudgetEngine.defaultPayday,
        reference: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> PayCycleBudgetProgress {
        let currency = target.currency
        let window = periodWindow(containing: reference, reset: reset, payday: payday, calendar: calendar)
        let spent = spent(in: window, currency: currency, transactions: transactions)
        let targetMinor = target.amountMinor
        let remaining = Money(amountMinor: targetMinor - spent.amountMinor, currency: currency)

        let progressBP: Int
        let isOver: Bool
        if targetMinor > 0 {
            let bp = Int((spent.amountMinor * 10_000) / targetMinor)
            progressBP = min(10_000, max(0, bp))
            isOver = spent.amountMinor > targetMinor
        } else {
            progressBP = 0
            isOver = spent.amountMinor > 0
        }

        return PayCycleBudgetProgress(
            currency: currency,
            reset: reset,
            windowStart: window.lowerBound,
            windowEnd: window.upperBound,
            target: target,
            spent: spent,
            remaining: remaining,
            progressBasisPoints: progressBP,
            isOverBudget: isOver
        )
    }

    /// Whole days elapsed in the period so far (1…length), and the period's total day count — for a
    /// "day X of N" / pacing label. Both ≥ 1 so callers can divide safely. Pure.
    public func periodDayProgress(
        reference: Date = Date(),
        reset: BudgetPeriodReset,
        payday: Int = BudgetEngine.defaultPayday,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> (elapsed: Int, total: Int) {
        let window = periodWindow(containing: reference, reset: reset, payday: payday, calendar: calendar)
        let startDay = calendar.startOfDay(for: window.lowerBound)
        let endDay = calendar.startOfDay(for: window.upperBound)
        let refDay = calendar.startOfDay(for: reference)
        let total = (calendar.dateComponents([.day], from: startDay, to: endDay).day ?? 0) + 1
        let elapsedRaw = (calendar.dateComponents([.day], from: startDay, to: refDay).day ?? 0) + 1
        let totalClamped = max(1, total)
        let elapsed = min(max(1, elapsedRaw), totalClamped)
        return (elapsed, totalClamped)
    }
}

// MARK: - NF-067 — "Available to budget" zero-based surface ---------------------------------------
//
// A zero-based "give every rial a job" header: this period's income − the sum of all category
// allocations = the unallocated remainder. Positive = money still to assign; zero = fully zero-based;
// negative = over-allocated (you've assigned more than you earned). No prior item reconciles
// allocations against income; this is the allocation-vs-income view, not a spend report.
//
// NF-060's persisted budget base (per-category allocations) isn't built yet, so allocations are passed
// in as a simple value type rather than read from a store. Income is summed deterministically from
// credits in the period (no AI, no source classification needed for the header total).

/// One category's planned allocation for the period — a category id and the minor-unit amount the user
/// has earmarked to it. Pure value type; the persisted budget base (NF-060) can adopt this shape.
public struct CategoryAllocation: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var categoryId: UUID?
    /// Non-negative minor units earmarked to the category, in the budget currency.
    public var amountMinor: Int64

    public init(id: UUID = UUID(), categoryId: UUID?, amountMinor: Int64) {
        self.id = id
        self.categoryId = categoryId
        self.amountMinor = max(0, amountMinor)
    }

    enum CodingKeys: String, CodingKey { case id, categoryId, amountMinor }

    /// Additive-tolerant decode (`id` optional) so a payload written without it still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.categoryId = try c.decodeIfPresent(UUID.self, forKey: .categoryId)
        self.amountMinor = max(0, try c.decode(Int64.self, forKey: .amountMinor))
    }

    /// This allocation as `Money` in the budget currency.
    public func amount(in currency: Currency) -> Money {
        Money(amountMinor: amountMinor, currency: currency)
    }
}

/// The zero-based reconciliation for one period: income vs the sum of allocations.
///
/// Integer minor units; `available = income − allocated` is signed (negative = over-allocated).
public struct AvailableToBudget: Hashable, Sendable {
    public let currency: Currency
    /// Total income (same-currency credits) recognized for the period.
    public let income: Money
    /// Sum of all category allocations.
    public let allocated: Money
    /// `income − allocated`. Positive = still to assign; 0 = fully zero-based; negative = over-allocated.
    public let available: Money

    /// True when every rial has a job (allocated == income, both ≥ 0).
    public var isFullyAllocated: Bool { available.amountMinor == 0 }
    /// True when more has been allocated than earned (the header should warn).
    public var isOverAllocated: Bool { available.amountMinor < 0 }
    /// True when there's still money to assign.
    public var hasUnallocated: Bool { available.amountMinor > 0 }

    /// What fraction of income is allocated, 0…10000 bp (capped; 0 when income is 0). For a header bar.
    public var allocatedBasisPoints: Int {
        guard income.amountMinor > 0 else { return 0 }
        let bp = Int((allocated.amountMinor * 10_000) / income.amountMinor)
        return min(10_000, max(0, bp))
    }
}

extension BudgetEngine {

    /// Income is ledger-wide even when the spending side targets a single category.
    /// Split before multiplying so even Int64.max at 100 percent stays representable.
    func cap(for budget: Budget, in window: ClosedRange<Date>, transactions: [Transaction]) -> Money {
        guard let percent = budget.incomePercent else { return budget.effectiveCap }
        let income = periodIncome(in: window, currency: budget.currency, transactions: transactions).amountMinor
        let rate = Int64(min(100, max(0, percent)))
        let base = income / 100 * rate + income % 100 * rate / 100
        return Money(amountMinor: max(0, ReportingService.saturatingAdd(base, budget.carriedBalanceMinor)),
                     currency: budget.currency)
    }

    /// Total income for the budget period: same-currency CREDITS inside `window`, excluding
    /// `excludedFromReports` rows. Deterministic — a coarse total for the header, NOT a per-source
    /// breakdown (that's `ReportingService.incomeSourceBreakdown`). Integer minor units.
    public func periodIncome(
        in window: ClosedRange<Date>,
        currency: Currency,
        transactions: [Transaction]
    ) -> Money {
        var minor: Int64 = 0
        for tx in transactions where tx.amount.currency == currency && movement(tx) == .income
            && window.contains(tx.date) {
            minor = ReportingService.saturatingAdd(minor, tx.amount.amountMinor)
        }
        return Money(amountMinor: minor, currency: currency)
    }

    /// Sum of category allocations in `currency`. Allocations in a different currency are ignored at the
    /// model level here (allocations are single-currency by construction; the caller passes the budget's
    /// currency). Integer minor units, overflow-safe via `Int64` accumulation.
    public func totalAllocated(_ allocations: [CategoryAllocation], currency: Currency) -> Money {
        let minor = allocations.reduce(Int64(0)) { $0 + max(0, $1.amountMinor) }
        return Money(amountMinor: minor, currency: currency)
    }

    /// The zero-based "available to budget" reconciliation for the period containing `reference`.
    ///
    /// Income is summed from credits in the resolved period window (respecting `reset`/`payday`);
    /// `allocations` is the user's per-category plan. `available = income − Σ allocations`.
    ///
    /// Pass an explicit `income` to override the derived total when the budget base supplies a planned
    /// income figure instead of the actual credits (NF-068 trailing-average / fixed-salary modes); when
    /// `nil`, income is derived from transactions. Deterministic, offline, no AI.
    public func availableToBudget(
        allocations: [CategoryAllocation],
        currency: Currency,
        transactions: [Transaction] = [],
        income: Money? = nil,
        reset: BudgetPeriodReset = .calendarMonth,
        payday: Int = BudgetEngine.defaultPayday,
        reference: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> AvailableToBudget {
        let window = periodWindow(containing: reference, reset: reset, payday: payday, calendar: calendar)
        let resolvedIncome: Money
        if let income, income.currency == currency {
            resolvedIncome = income
        } else {
            resolvedIncome = periodIncome(in: window, currency: currency, transactions: transactions)
        }
        let allocated = totalAllocated(allocations, currency: currency)
        let available = Money(
            amountMinor: resolvedIncome.amountMinor - allocated.amountMinor,
            currency: currency
        )
        return AvailableToBudget(
            currency: currency,
            income: resolvedIncome,
            allocated: allocated,
            available: available
        )
    }
}
