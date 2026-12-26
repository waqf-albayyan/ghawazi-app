// Deterministic amortization and installment scheduling, plus credit-card statement / due-date logic.
//
// Category 3 — Debt & liability intelligence (tasks 22 Installment schedule, 23 Amortization
// breakdown, 24 CC statement & due-date tracker).
//
// Pure value types over money in integer **minor units** (OMR is 3-decimal). Two scheduling models:
//
//   1. **Reducing-balance amortization** (`amortize`) — a fixed equal-monthly-payment loan where each
//      payment splits into interest on the outstanding balance plus principal. This is the standard
//      bank-loan / mortgage model. The level payment is computed from the annuity formula in `Decimal`
//      (exact, no `Double`), then each period's interest/principal are derived in integer minor units
//      with floor rounding; the **final period absorbs any residual** so the schedule ends exactly at
//      zero (a cent/baisa can never be left dangling).
//
//   2. **Flat / fixed-profit installment** (`flatInstallment`) — N equal installments of
//      `total / N`, with the rounding remainder folded into the first installment so the sum is exact.
//      This matches Islamic-finance / BNPL plans that quote a flat profit rather than reducing-balance
//      interest, and the simple "MacBook over 12 months" installment in `SampleData`.
//
// No SwiftUI, no persistence, no network — unit-testable and Android-portable.
import Foundation

/// One scheduled installment in an amortization or flat plan.
public struct AmortizationEntry: Hashable, Sendable, Identifiable {
    /// 1-based installment number.
    public let number: Int
    /// Scheduled due date for this installment, if the plan has a start date; else `nil`.
    public let dueDate: Date?
    public let payment: Money
    public let interest: Money       // profit/interest portion (zero for an interest-free flat plan)
    public let principal: Money
    /// Balance remaining AFTER this installment is paid.
    public let remainingBalance: Money

    public var id: Int { number }

    public init(number: Int, dueDate: Date?, payment: Money, interest: Money, principal: Money, remainingBalance: Money) {
        self.number = number
        self.dueDate = dueDate
        self.payment = payment
        self.interest = interest
        self.principal = principal
        self.remainingBalance = remainingBalance
    }
}

/// A complete installment / amortization schedule for one debt in one currency.
public struct AmortizationSchedule: Hashable, Sendable {
    public let currency: Currency
    public let entries: [AmortizationEntry]
    /// Sum of all payments (principal + interest).
    public let totalPaid: Money
    /// Sum of the interest/profit portion across the plan.
    public let totalInterest: Money
    /// The financed principal (sum of principal portions == original balance).
    public let principal: Money
    /// The level monthly payment (equal across periods except the final residual adjustment).
    public let monthlyPayment: Money

    public var months: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
}

public struct AmortizationCalculator: Sendable {

    public init() {}

    public static let maxMonths = 600

    // MARK: - Task 23 · Reducing-balance amortization

    /// Build a reducing-balance schedule for `principal` over `months` at `aprBps` nominal annual rate,
    /// starting (optionally) at `startDate` with one installment per month.
    ///
    /// The level payment is the annuity payment `P · r / (1 − (1+r)^−n)` where `r = apr/12`. We compute
    /// it exactly in `Decimal`, round it to the currency's minor unit, then walk the schedule in integer
    /// minor units. The **last entry** pays off whatever balance remains (it may differ from the level
    /// payment by a few minor units) so the schedule closes exactly at zero. A zero-rate loan degrades
    /// to a flat `principal / months` schedule.
    public func amortize(
        principal: Money,
        months: Int,
        aprBps: Int,
        startDate: Date? = nil,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> AmortizationSchedule {
        let currency = principal.currency
        guard months > 0, months <= Self.maxMonths, principal.amountMinor > 0 else {
            return AmortizationSchedule(currency: currency, entries: [], totalPaid: .zero(in: currency),
                                        totalInterest: .zero(in: currency), principal: .zero(in: currency),
                                        monthlyPayment: .zero(in: currency))
        }

        let computedLevel = Self.levelPaymentMinor(principalMinor: principal.amountMinor, months: months, aprBps: aprBps)
        // Guard against silent negative amortization: if the level payment is below the first period's
        // interest, `principalPortion` goes negative and the balance GROWS (hidden by the max(0,…)
        // clamps) while the final installment balloons. Floor the payment at the first-period interest
        // so every non-final payment retires at least zero principal. (CALC-09)
        let firstInterest = DebtPlanner.monthlyInterest(principal.amountMinor, aprBps: aprBps)
        let level = max(computedLevel, firstInterest)
        var balance = principal.amountMinor
        var entries: [AmortizationEntry] = []
        // PERF-226: the sole caller (InstallmentScheduleView) renders every entry, so the array is
        // always needed — reserve it up front to avoid incremental grow/realloc during the walk.
        entries.reserveCapacity(months)
        var totalInterest: Int64 = 0
        var totalPaid: Int64 = 0

        for n in 1...months {
            let interest = DebtPlanner.monthlyInterest(balance, aprBps: aprBps)
            let isLast = (n == months)
            // Final installment clears the balance exactly (interest + whatever principal remains).
            let payment = isLast ? (balance + interest) : min(level, balance + interest)
            let principalPortion = payment - interest
            balance -= principalPortion
            // Floating residual guard: never let a rounding artifact push balance negative in the table.
            if balance < 0 { balance = 0 }
            totalInterest += max(0, interest)
            totalPaid += payment
            entries.append(AmortizationEntry(
                number: n,
                dueDate: startDate.flatMap { calendar.date(byAdding: .month, value: n, to: $0) },
                payment: Money(amountMinor: payment, currency: currency),
                interest: Money(amountMinor: max(0, interest), currency: currency),
                principal: Money(amountMinor: max(0, principalPortion), currency: currency),
                remainingBalance: Money(amountMinor: balance, currency: currency)
            ))
            if balance == 0 && !isLast {
                break   // paid off early due to rounding; trim the schedule
            }
        }

        return AmortizationSchedule(
            currency: currency,
            entries: entries,
            totalPaid: Money(amountMinor: totalPaid, currency: currency),
            totalInterest: Money(amountMinor: totalInterest, currency: currency),
            principal: principal,
            monthlyPayment: Money(amountMinor: level, currency: currency)
        )
    }

    // MARK: - Task 22 · Flat / fixed-profit installment schedule

    /// Build a flat installment schedule: `total` split into `months` equal installments. The rounding
    /// remainder (when `total` doesn't divide evenly) is folded into the **first** installment so the
    /// installments sum back to `total` exactly. `profit` (≥ 0) is the total fixed cost above the
    /// financed amount, spread evenly; pass `.zero` for an interest-free BNPL plan.
    public func flatInstallment(
        total: Money,
        months: Int,
        profit: Money? = nil,
        startDate: Date? = nil,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> AmortizationSchedule {
        let currency = total.currency
        guard months > 0, months <= Self.maxMonths, total.amountMinor > 0 else {
            return AmortizationSchedule(currency: currency, entries: [], totalPaid: .zero(in: currency),
                                        totalInterest: .zero(in: currency), principal: .zero(in: currency),
                                        monthlyPayment: .zero(in: currency))
        }
        let totalMinor = total.amountMinor
        let profitMinor = max(0, (profit?.currency == currency ? profit?.amountMinor : 0) ?? 0)
        let principalMinor = max(0, totalMinor - profitMinor)

        let base = totalMinor / Int64(months)
        let remainder = totalMinor - base * Int64(months)   // folded into installment #1
        let baseInterest = profitMinor / Int64(months)
        let interestRemainder = profitMinor - baseInterest * Int64(months)

        var entries: [AmortizationEntry] = []
        entries.reserveCapacity(months)   // PERF-226: full schedule is always rendered; reserve up front.
        var balance = totalMinor
        var totalPaid: Int64 = 0
        var totalInterest: Int64 = 0
        for n in 1...months {
            let payment = base + (n == 1 ? remainder : 0)
            let interest = baseInterest + (n == 1 ? interestRemainder : 0)
            let principalPortion = payment - interest
            balance -= payment
            if balance < 0 { balance = 0 }
            totalPaid += payment
            totalInterest += interest
            entries.append(AmortizationEntry(
                number: n,
                dueDate: startDate.flatMap { calendar.date(byAdding: .month, value: n, to: $0) },
                payment: Money(amountMinor: payment, currency: currency),
                interest: Money(amountMinor: interest, currency: currency),
                principal: Money(amountMinor: max(0, principalPortion), currency: currency),
                remainingBalance: Money(amountMinor: balance, currency: currency)
            ))
        }
        return AmortizationSchedule(
            currency: currency,
            entries: entries,
            totalPaid: Money(amountMinor: totalPaid, currency: currency),
            totalInterest: Money(amountMinor: totalInterest, currency: currency),
            principal: Money(amountMinor: principalMinor, currency: currency),
            monthlyPayment: Money(amountMinor: base, currency: currency)
        )
    }

    // MARK: - Annuity level payment (Decimal-exact)

    /// The level monthly payment in minor units for `principalMinor` over `months` at `aprBps`.
    /// Zero rate → flat `ceil(principal / months)` so the schedule fully amortizes within `months`.
    /// Computed in `Decimal` (no `Double`) then rounded half-up to the nearest minor unit.
    static func levelPaymentMinor(principalMinor: Int64, months: Int, aprBps: Int) -> Int64 {
        guard months > 0 else { return principalMinor }
        let principal = Decimal(principalMinor)
        guard aprBps > 0 else {
            // Flat principal/months, rounded UP so the running balance is fully retired by month n.
            let payment = principal / Decimal(months)
            return roundHalfUp(payment, up: true)
        }
        // r = apr / 12, as a Decimal fraction. aprBps/10_000 is the annual fraction.
        let r = Decimal(aprBps) / Decimal(10_000) / Decimal(12)
        // factor = (1 + r)^months. For pathological apr/term, (1+r)^n can exceed Decimal's ~3.4e38
        // range and become NaN, which yields a garbage int64Value. Cap the growth: once the factor
        // is astronomically larger than the principal, the annuity payment has already converged to
        // `P * r` (interest-only), so we clamp there instead of risking overflow. (CALC-08)
        let onePlusR = 1 + r
        var factor = Decimal(1)
        let overflowGuard = Decimal(string: "1e30") ?? Decimal(Int64.max)
        for _ in 0..<months {
            factor *= onePlusR
            if factor.isNaN || factor >= overflowGuard {
                // factor → ∞ ⇒ payment → P·r (interest per period); floor rounding is safe here.
                return roundHalfUp(principal * r, up: true)
            }
        }
        // payment = P * r * factor / (factor - 1)
        let denom = factor - 1
        guard denom != 0 else { return roundHalfUp(principal / Decimal(months), up: true) }
        let payment = principal * r * factor / denom
        guard !payment.isNaN else { return roundHalfUp(principal * r, up: true) }
        return roundHalfUp(payment, up: false)
    }

    /// Round a `Decimal` minor-unit value to a whole `Int64`. `up == true` rounds toward +∞ (used for
    /// the zero-rate flat payment so the loan fully clears); otherwise round half-up (banker-free, the
    /// conventional loan rounding) for the annuity payment.
    private static func roundHalfUp(_ value: Decimal, up: Bool) -> Int64 {
        var input = value
        var result = Decimal()
        NSDecimalRound(&result, &input, 0, up ? .up : .plain)
        return NSDecimalNumber(decimal: result).int64Value
    }
}

// MARK: - Task 24 · Credit-card statement & due-date tracker

/// A credit-card billing cycle's key dates and the action the user should take. Pure date math over the
/// report calendar so "due in 3 days" agrees with every other date surface in the app.
public struct StatementCycle: Hashable, Sendable {
    /// Day-of-month the statement closes (1…31, clamped). Days past a given month's length are resolved
    /// to that month's real last day by the occurrence helpers. The grace period runs from here to the due day.
    public let statementDay: Int
    /// Day-of-month the payment is due (1…31, clamped). Days past a given month's length are resolved to
    /// that month's real last day by the occurrence helpers. Usually ~21–25 days after the statement day.
    public let dueDay: Int
    public let currency: Currency
    /// Outstanding balance reported on the latest statement.
    public let statementBalance: Money
    /// The contractual minimum due.
    public let minimumDue: Money

    public init(statementDay: Int, dueDay: Int, currency: Currency, statementBalance: Money, minimumDue: Money) {
        self.statementDay = min(max(statementDay, 1), 31)
        self.dueDay = min(max(dueDay, 1), 31)
        self.currency = currency
        self.statementBalance = statementBalance
        self.minimumDue = minimumDue
    }
}

/// The computed state of a statement cycle relative to "now".
public struct StatementStatus: Hashable, Sendable {
    public let nextDueDate: Date
    public let nextStatementDate: Date
    /// Whole days from `now` until the payment is due (negative if past due).
    public let daysUntilDue: Int
    public let isPastDue: Bool
    /// Urgency band for badge colour — `due` ≤ 3 days, `soon` ≤ 7 days, else `ok`. Past due is `overdue`.
    public enum Urgency: String, Sendable { case ok, soon, due, overdue }
    public var urgency: Urgency {
        if isPastDue { return .overdue }
        if daysUntilDue <= 3 { return .due }
        if daysUntilDue <= 7 { return .soon }
        return .ok
    }
}

public struct StatementTracker: Sendable {

    public init() {}

    /// The next payment due date and statement date for `cycle`, relative to `now`. The due date is the
    /// next occurrence of `cycle.dueDay` on/after today; the statement date is the next occurrence of
    /// `cycle.statementDay`. Uses the report calendar (Gregorian / Asia-Muscat) for consistency.
    public func status(
        for cycle: StatementCycle,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> StatementStatus {
        let today = calendar.startOfDay(for: now)
        let nextDue = nextOccurrence(ofDay: cycle.dueDay, onOrAfter: today, calendar: calendar)
        let nextStatement = nextOccurrence(ofDay: cycle.statementDay, onOrAfter: today, calendar: calendar)

        // "Past due" means the most recently CLOSED statement's payment deadline has already passed and a
        // balance still remains. The relevant deadline is the due day of the last statement that closed
        // on/before today; if today is past it and the statement balance is unpaid, the cycle is overdue.
        // We surface the (negative) days since that missed deadline so the UI can say "5 days overdue".
        let mostRecentStatement = lastOccurrence(ofDay: cycle.statementDay, onOrBefore: today, calendar: calendar)
        let mostRecentDue = nextOccurrence(ofDay: cycle.dueDay, onOrAfter: mostRecentStatement, calendar: calendar)
        let hasUnpaidBalance = cycle.statementBalance.amountMinor > 0
        let isPastDue = hasUnpaidBalance && today > mostRecentDue
        let days = isPastDue
            ? (calendar.dateComponents([.day], from: today, to: mostRecentDue).day ?? 0)   // negative
            : (calendar.dateComponents([.day], from: today, to: nextDue).day ?? 0)
        return StatementStatus(
            nextDueDate: nextDue,
            nextStatementDate: nextStatement,
            daysUntilDue: days,
            isPastDue: isPastDue
        )
    }

    /// The next calendar date whose day-of-month equals `day` (clamped to the *actual* length of the
    /// target month, so a 30th/31st due day lands on the real last day of shorter months), on/after
    /// `reference`. If today is exactly that day, today is returned.
    func nextOccurrence(ofDay day: Int, onOrAfter reference: Date, calendar: Calendar) -> Date {
        let comps = calendar.dateComponents([.year, .month], from: reference)
        var target = DateComponents()
        target.year = comps.year
        target.month = comps.month
        target.day = Self.clampedDay(day, inMonthOf: reference, calendar: calendar)
        let thisMonth = calendar.date(from: target) ?? reference
        if calendar.startOfDay(for: thisMonth) >= reference {
            return calendar.startOfDay(for: thisMonth)
        }
        // Roll to next month, re-clamping to that month's length (e.g. Jan 31 → Feb 28/29).
        var next = calendar.date(byAdding: .month, value: 1, to: thisMonth) ?? thisMonth
        var nextComps = calendar.dateComponents([.year, .month], from: next)
        nextComps.day = Self.clampedDay(day, inMonthOf: next, calendar: calendar)
        next = calendar.date(from: nextComps) ?? next
        return calendar.startOfDay(for: next)
    }

    /// Clamp a requested day-of-month to `[1, lengthOfMonthContaining(reference)]` so late-month due
    /// days (29/30/31) resolve to the real last valid day of the target month instead of a fixed 28.
    static func clampedDay(_ day: Int, inMonthOf reference: Date, calendar: Calendar) -> Int {
        let maxDay = calendar.range(of: .day, in: .month, for: reference)?.count ?? 28
        return min(max(day, 1), maxDay)
    }

    /// The most recent date whose day-of-month equals `day` (clamped to the *actual* length of the
    /// target month), on/before `reference`. If today is exactly that day, today is returned. The mirror
    /// of `nextOccurrence`, used to find the most recently closed statement.
    func lastOccurrence(ofDay day: Int, onOrBefore reference: Date, calendar: Calendar) -> Date {
        let comps = calendar.dateComponents([.year, .month], from: reference)
        var target = DateComponents()
        target.year = comps.year
        target.month = comps.month
        target.day = Self.clampedDay(day, inMonthOf: reference, calendar: calendar)
        let thisMonth = calendar.date(from: target) ?? reference
        if calendar.startOfDay(for: thisMonth) <= reference {
            return calendar.startOfDay(for: thisMonth)
        }
        // Roll to previous month, re-clamping to that month's length (e.g. Mar 31 → Feb 28/29).
        var prev = calendar.date(byAdding: .month, value: -1, to: thisMonth) ?? thisMonth
        var prevComps = calendar.dateComponents([.year, .month], from: prev)
        prevComps.day = Self.clampedDay(day, inMonthOf: prev, calendar: calendar)
        prev = calendar.date(from: prevComps) ?? prev
        return calendar.startOfDay(for: prev)
    }
}

// MARK: - NF-048 · Credit-utilization payment nudge (deterministic, free-tier, no AI)

/// A deterministic, rule-based suggestion that paying down a credit card by its due date would
/// improve the card's reported utilization. Built from `StatementCycle` + the account's credit
/// limit — no AI, no network, no forecasting. The whole point is to make the utilization win of a
/// payment legible *before* the statement closes, framed as plain arithmetic the user can verify.
///
/// "Utilization" here is `outstanding ÷ creditLimit`. Paying `amount` lowers the outstanding, which
/// lowers the fraction; the nudge quantifies the before → after move and labels both with a coarse
/// `CreditUtilizationService.Band` so the UI can colour the improvement.
public struct CreditUtilizationNudge: Hashable, Sendable, Identifiable {
    /// The credit card this nudge is about.
    public let accountId: UUID
    public let currency: Currency
    /// Outstanding balance the nudge is computed against (the figure utilization uses today).
    public let outstanding: Money
    /// The card's credit limit.
    public let limit: Money
    /// The payment we are nudging the user to make (statement balance, capped at outstanding).
    public let suggestedPayment: Money
    /// Utilization fraction (0…1+) before the payment.
    public let currentFraction: Double
    /// Utilization fraction (0…1+) after the suggested payment clears.
    public let projectedFraction: Double
    /// Rounded whole-number percent before / after.
    public let currentPercent: Int
    public let projectedPercent: Int
    /// Coarse band before / after, reusing the shared utilization bands.
    public let currentBand: CreditUtilizationService.Band
    public let projectedBand: CreditUtilizationService.Band
    /// Whole days until the payment is due (negative if already past due).
    public let daysUntilDue: Int
    /// The due date the nudge is anchored to.
    public let dueDate: Date

    public var id: UUID { accountId }

    /// Percentage points the utilization would drop (≥ 0). E.g. 62 → 18 ⇒ 44.
    public var percentImproved: Int { max(0, currentPercent - projectedPercent) }
    /// Whether the move crosses into a healthier band (e.g. high → moderate). A pure-arithmetic
    /// signal the UI can use to emphasise the suggestion.
    public var crossesIntoHealthierBand: Bool { projectedBand != currentBand }

    public init(
        accountId: UUID,
        currency: Currency,
        outstanding: Money,
        limit: Money,
        suggestedPayment: Money,
        currentFraction: Double,
        projectedFraction: Double,
        currentPercent: Int,
        projectedPercent: Int,
        currentBand: CreditUtilizationService.Band,
        projectedBand: CreditUtilizationService.Band,
        daysUntilDue: Int,
        dueDate: Date
    ) {
        self.accountId = accountId
        self.currency = currency
        self.outstanding = outstanding
        self.limit = limit
        self.suggestedPayment = suggestedPayment
        self.currentFraction = currentFraction
        self.projectedFraction = projectedFraction
        self.currentPercent = currentPercent
        self.projectedPercent = projectedPercent
        self.currentBand = currentBand
        self.projectedBand = projectedBand
        self.daysUntilDue = daysUntilDue
        self.dueDate = dueDate
    }
}

extension StatementTracker {

    /// Build a deterministic utilization-payment nudge for one credit card, or `nil` when there is
    /// nothing actionable to say.
    ///
    /// Inputs:
    ///   - `cycle`: the card's billing cycle (carries the statement balance + due day).
    ///   - `outstanding`: the current outstanding balance utilization is measured against. When the
    ///     card carries balance beyond this statement (interest, in-cycle spend), this can exceed the
    ///     statement balance — utilization is computed off it, the payment is off the statement balance.
    ///   - `creditLimit`: the card's positive credit limit, in the same currency.
    ///   - `payment`: the amount the nudge proposes. Defaults to the statement balance (the classic
    ///     "pay the statement to avoid interest" move), capped so it never exceeds the outstanding.
    ///
    /// Returns `nil` when: there's no positive limit, currencies don't match, the outstanding is
    /// non-positive, or the suggested payment wouldn't actually lower utilization (nothing to nudge).
    /// Free-tier safe: this is plain arithmetic over the supplied figures — no AI, no FX, no network.
    public func utilizationNudge(
        for cycle: StatementCycle,
        accountId: UUID,
        outstanding: Money,
        creditLimit: Money,
        payment: Money? = nil,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> CreditUtilizationNudge? {
        let currency = cycle.currency
        // Reject anything we can't compute deterministically without guessing.
        guard creditLimit.currency == currency, creditLimit.amountMinor > 0,
              outstanding.currency == currency, outstanding.amountMinor > 0 else {
            return nil
        }

        // The amount we nudge: caller override, else the statement balance. Cap to [0, outstanding].
        let rawPaymentMinor: Int64 = {
            if let payment, payment.currency == currency { return payment.amountMinor }
            return cycle.statementBalance.amountMinor
        }()
        let payMinor = min(max(0, rawPaymentMinor), outstanding.amountMinor)
        guard payMinor > 0 else { return nil }

        let limitMinor = creditLimit.amountMinor
        let outstandingAfterMinor = max(0, outstanding.amountMinor - payMinor)

        let currentFraction = Double(outstanding.amountMinor) / Double(limitMinor)
        let projectedFraction = Double(outstandingAfterMinor) / Double(limitMinor)
        let currentPercent = Int((currentFraction * 100).rounded())
        let projectedPercent = Int((projectedFraction * 100).rounded())

        // Nothing to nudge if the rounded utilization doesn't actually move.
        guard projectedPercent < currentPercent else { return nil }

        let status = status(for: cycle, now: now, calendar: calendar)

        return CreditUtilizationNudge(
            accountId: accountId,
            currency: currency,
            outstanding: outstanding,
            limit: creditLimit,
            suggestedPayment: Money(amountMinor: payMinor, currency: currency),
            currentFraction: currentFraction,
            projectedFraction: projectedFraction,
            currentPercent: currentPercent,
            projectedPercent: projectedPercent,
            currentBand: CreditUtilizationService.Band(fraction: currentFraction),
            projectedBand: CreditUtilizationService.Band(fraction: projectedFraction),
            daysUntilDue: status.daysUntilDue,
            dueDate: status.nextDueDate
        )
    }
}
