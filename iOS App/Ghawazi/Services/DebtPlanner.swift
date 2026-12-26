// Deterministic debt-payoff intelligence: snowball/avalanche planning, debt-free date, min-vs-full
// comparison, interest-paid-to-date, debt-to-income ratio, and extra-payment impact.
//
// Category 3 — Debt & liability intelligence (tasks 20, 21, 24-call sites, 25, 26, 27, 28).
//
// Everything here is a **pure value type over `Liability`** — no SwiftUI, no persistence, no network —
// so it is callable from the UI and the background path, trivially unit-testable, and portable to
// Android. It mirrors the money discipline used across the app:
//   • amounts are integer **minor units** (`Int64`) end to end; OMR is 3-decimal, never assumed 2;
//   • arithmetic stays per-currency, never any implicit FX (a snowball plan is one currency);
//   • interest is computed in integer minor units with **floor** rounding so a synthetic schedule can
//     never claim the user owes a fraction of a baisa, and the final period always lands exactly on
//     zero (the residual is folded into the last payment).
//
// "APR" here is the nominal annual percentage rate the bank quotes; the monthly periodic rate is
// `apr / 12`. Islamic-finance installments quote a fixed *profit* rather than reducing-balance
// interest — those are modelled with `monthlyProfitRateBps == 0` and a flat schedule instead (see
// `AmortizationCalculator`). This service handles the reducing-balance / revolving case.
import Foundation

/// The two classic debt-payoff strategies, both fully deterministic.
public enum PayoffStrategy: String, CaseIterable, Hashable, Sendable, Identifiable {
    /// Smallest **remaining balance** first — the behavioural "quick win" ordering.
    case snowball
    /// Highest **interest rate** first — the mathematically cheapest ordering.
    case avalanche

    public var id: String { rawValue }
}

/// One debt in a payoff plan, distilled from a `Liability` plus the rate/min-payment metadata the
/// planner needs. A pure projection so the planner never reaches into the persistence model directly.
public struct DebtAccount: Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    /// Outstanding balance in minor units (always ≥ 0 for an active debt).
    public let balance: Money
    /// Nominal **annual** rate in basis points (1% = 100 bps). 0 for an interest-free installment.
    public let aprBps: Int
    /// The contractual minimum monthly payment in minor units. 0 when unknown (the planner then treats
    /// the debt as needing at least its monthly interest to avoid negative amortization).
    public let minimumPayment: Money

    public init(id: UUID, name: String, balance: Money, aprBps: Int, minimumPayment: Money) {
        self.id = id
        self.name = name
        self.balance = balance
        self.aprBps = aprBps
        self.minimumPayment = minimumPayment
    }

    public var currency: Currency { balance.currency }

    /// The interest accrued on the current balance over one month, in minor units, floored.
    /// `balance * aprBps / 10_000 / 12`. Floor keeps the synthetic schedule from over-charging.
    public var monthlyInterestMinor: Int64 {
        guard aprBps > 0, balance.amountMinor > 0 else { return 0 }
        // Multiply before dividing to preserve precision; Int64 range is ample for any real balance.
        return balance.amountMinor * Int64(aprBps) / 10_000 / 12
    }

    /// Build a `DebtAccount` from a recorded `Liability`. Uses the liability's optional APR/min-payment
    /// fields when present; an interest-free installment (no APR) becomes `aprBps = 0`. Returns `nil`
    /// for a settled or zero-balance liability (nothing to plan).
    public init?(liability: Liability) {
        guard !liability.isSettled, liability.remainingAmount.amountMinor > 0 else { return nil }
        self.init(
            id: liability.id,
            name: liability.name,
            balance: liability.remainingAmount,
            // Clamp a corrupt negative APR (bad sync/decode) at the boundary so it can neither display
            // a negative rate nor sort oddly in avalanche ordering.
            aprBps: max(0, liability.aprBps ?? 0),
            minimumPayment: liability.minimumPayment
                ?? Money.zero(in: liability.remainingAmount.currency)
        )
    }
}

/// A month-by-month projection of paying down ONE debt under a fixed monthly payment.
public struct PayoffMonth: Hashable, Sendable, Identifiable {
    /// 1-based month index from the start of the plan.
    public let monthIndex: Int
    public let interestPaid: Money
    public let principalPaid: Money
    public let payment: Money
    public let remainingBalance: Money

    public var id: Int { monthIndex }

    public init(monthIndex: Int, interestPaid: Money, principalPaid: Money, payment: Money, remainingBalance: Money) {
        self.monthIndex = monthIndex
        self.interestPaid = interestPaid
        self.principalPaid = principalPaid
        self.payment = payment
        self.remainingBalance = remainingBalance
    }
}

/// The result of a full payoff plan across one or more debts in a single currency.
public struct PayoffPlan: Hashable, Sendable {
    public let strategy: PayoffStrategy
    public let currency: Currency
    /// The order debts are attacked (focus order) — first entry gets the extra payment first.
    public let order: [DebtAccount]
    /// Total months until everything is cleared. 0 when there is nothing to pay.
    public let months: Int
    /// Total interest paid across the whole plan, in minor units.
    public let totalInterest: Money
    /// Total of all payments (principal + interest) across the plan.
    public let totalPaid: Money
    /// Per-debt month index at which each debt hits zero (keyed by debt id).
    public let clearedMonthByDebt: [UUID: Int]
    /// Whether the plan is **feasible**: monthly budget at least covers the combined interest so the
    /// total balance strictly decreases. An infeasible plan returns `months == 0` and this `false`.
    public let isFeasible: Bool

    public var isEmpty: Bool { order.isEmpty }
}

/// Pure debt-payoff and liability-intelligence math. Construct cheaply; every method is `static`-like
/// in spirit (no stored state) but kept as a struct for namespacing and `Sendable` injection parity
/// with `ReportingService`.
public struct DebtPlanner: Sendable {

    public init() {}

    /// Safety ceiling on the simulation so a pathological (interest-only / barely-feasible) plan can
    /// never loop forever. 600 months = 50 years; any real debt clears well inside this.
    public static let maxMonths = 600

    // MARK: - Task 20 · Payoff planner (snowball / avalanche)

    /// Order debts for `strategy`, with a **deterministic** tie-break so the plan is stable across
    /// recomputes (mirrors `ReportingService.largestDebit`'s tie-break discipline):
    ///   • snowball → smallest balance first, ties broken by higher APR then name then id;
    ///   • avalanche → highest APR first, ties broken by smaller balance then name then id.
    public func order(_ debts: [DebtAccount], by strategy: PayoffStrategy) -> [DebtAccount] {
        debts.sorted { lhs, rhs in
            switch strategy {
            case .snowball:
                if lhs.balance.amountMinor != rhs.balance.amountMinor {
                    return lhs.balance.amountMinor < rhs.balance.amountMinor
                }
                if lhs.aprBps != rhs.aprBps { return lhs.aprBps > rhs.aprBps }
            case .avalanche:
                if lhs.aprBps != rhs.aprBps { return lhs.aprBps > rhs.aprBps }
                if lhs.balance.amountMinor != rhs.balance.amountMinor {
                    return lhs.balance.amountMinor < rhs.balance.amountMinor
                }
            }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// Project a complete payoff plan: every debt paid its minimum each month, with the **entire
    /// remaining budget** above the combined minimums thrown at the focus debt (the first not-yet-cleared
    /// debt in `strategy` order). When a debt clears, its freed-up minimum rolls into the budget for the
    /// next debt — the classic snowball/avalanche "rollover".
    ///
    /// All debts must share `currency`; debts in other currencies are ignored (no implicit FX). The plan
    /// is **infeasible** when `monthlyBudget` does not cover the first month's combined interest — then it
    /// returns an empty, `isFeasible == false` plan so the UI can prompt for a higher budget rather than
    /// rendering a never-ending schedule.
    public func plan(
        debts: [DebtAccount],
        strategy: PayoffStrategy,
        monthlyBudget: Money,
        currency: Currency
    ) -> PayoffPlan {
        let active = debts.filter { $0.currency == currency && $0.balance.amountMinor > 0 }
        let ordered = order(active, by: strategy)
        guard !ordered.isEmpty else {
            return PayoffPlan(strategy: strategy, currency: currency, order: [], months: 0,
                              totalInterest: .zero(in: currency), totalPaid: .zero(in: currency),
                              clearedMonthByDebt: [:], isFeasible: true)
        }

        // Mutable balances keyed by id, processed in focus order each month.
        var balances: [UUID: Int64] = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0.balance.amountMinor) })
        let aprBps: [UUID: Int] = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0.aprBps) })
        let minimums: [UUID: Int64] = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0.minimumPayment.amountMinor) })
        var clearedMonth: [UUID: Int] = [:]

        var totalInterest: Int64 = 0
        var totalPaid: Int64 = 0
        let budget = monthlyBudget.amountMinor

        // Feasibility depends on the BUDGET alone, not on any contractual minimums: the budget must
        // strictly exceed the month-1 combined interest (so the total balance falls) AND be positive
        // (so a zero-interest debt actually makes progress). A zero/negative budget can never amortize
        // even if a minimum exists, so we reject it up front instead of wasting the 600-month simulation.
        let month1Interest = ordered.reduce(Int64(0)) { acc, d in acc + Self.monthlyInterest(balances[d.id] ?? 0, aprBps: d.aprBps) }
        if budget <= month1Interest || budget <= 0 {
            return PayoffPlan(strategy: strategy, currency: currency, order: ordered, months: 0,
                              totalInterest: .zero(in: currency), totalPaid: .zero(in: currency),
                              clearedMonthByDebt: [:], isFeasible: false)
        }

        var month = 0
        // PERF-177: track the count of still-outstanding debts instead of an O(n)
        // `balances.values.contains(where:)` scan on every month of the loop. The count starts at the
        // number of ordered debts (all have balance > 0 by construction of `active`) and is decremented
        // in step (3) as each debt first reaches zero, so the loop condition is O(1) per iteration.
        var outstandingCount = ordered.count
        while outstandingCount > 0 && month < Self.maxMonths {
            month += 1

            // 1) Accrue interest on every active debt, then add to its balance.
            var interestThisMonth: [UUID: Int64] = [:]
            for d in ordered where (balances[d.id] ?? 0) > 0 {
                let interest = Self.monthlyInterest(balances[d.id] ?? 0, aprBps: aprBps[d.id] ?? 0)
                interestThisMonth[d.id] = interest
                balances[d.id, default: 0] += interest
                totalInterest += interest
            }

            // 2) Budget for the month = base budget + minimums freed by already-cleared debts. We model
            //    it simply as: pay each active debt its minimum (capped at balance), then dump the
            //    leftover on the focus debt. Cleared debts contribute their minimum to the leftover.
            var remaining = budget
            // First pass: minimums.
            for d in ordered {
                let bal = balances[d.id] ?? 0
                guard bal > 0 else { continue }
                let minPay = min(minimums[d.id] ?? 0, bal)
                let pay = min(minPay, remaining)
                balances[d.id] = bal - pay
                remaining -= pay
                totalPaid += pay
            }
            // Second pass: focus order gets the rest until exhausted.
            for d in ordered {
                guard remaining > 0 else { break }
                let bal = balances[d.id] ?? 0
                guard bal > 0 else { continue }
                let pay = min(bal, remaining)
                balances[d.id] = bal - pay
                remaining -= pay
                totalPaid += pay
            }

            // 3) Record the month a debt first reaches zero, decrementing the outstanding-debt count
            //    (PERF-177) so the loop can stop as soon as the last debt clears.
            for d in ordered where (balances[d.id] ?? 0) <= 0 && clearedMonth[d.id] == nil {
                clearedMonth[d.id] = month
                outstandingCount -= 1
            }
        }

        let feasible = !balances.values.contains { $0 > 0 }
        return PayoffPlan(
            strategy: strategy,
            currency: currency,
            order: ordered,
            months: feasible ? month : 0,
            totalInterest: Money(amountMinor: totalInterest, currency: currency),
            totalPaid: Money(amountMinor: totalPaid, currency: currency),
            clearedMonthByDebt: clearedMonth,
            isFeasible: feasible
        )
    }

    // MARK: - Task 21 · Debt-free date

    /// The projected debt-free **date** for a plan, anchored at `from` (default now) using the report
    /// calendar so it agrees with the rest of the app. `nil` when the plan is infeasible/empty.
    public func debtFreeDate(
        for plan: PayoffPlan,
        from start: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> Date? {
        guard plan.isFeasible, plan.months > 0 else { return nil }
        return calendar.date(byAdding: .month, value: plan.months, to: start)
    }

    // MARK: - Task 25 · Minimum-vs-full payment comparison

    /// What a SINGLE revolving debt costs if you pay only the minimum versus a larger fixed payment.
    /// Returns the months and total interest for each, plus the interest **saved** and months **saved**
    /// by paying `fullPayment` instead of the minimum. Both projections floor interest per month.
    public struct PaymentComparison: Hashable, Sendable {
        public let minimumMonths: Int
        public let minimumInterest: Money
        public let minimumFeasible: Bool
        public let fullMonths: Int
        public let fullInterest: Money
        public let interestSaved: Money
        public let monthsSaved: Int
    }

    public func compareMinimumVsFull(debt: DebtAccount, fullPayment: Money) -> PaymentComparison {
        let currency = debt.currency
        let minProj = projectSingle(debt: debt, payment: debt.minimumPayment)
        let fullProj = projectSingle(debt: debt, payment: fullPayment)
        let saved = max(0, minProj.interest - fullProj.interest)
        let monthsSaved = (minProj.feasible && fullProj.feasible) ? max(0, minProj.months - fullProj.months) : 0
        return PaymentComparison(
            minimumMonths: minProj.months,
            minimumInterest: Money(amountMinor: minProj.interest, currency: currency),
            minimumFeasible: minProj.feasible,
            fullMonths: fullProj.months,
            fullInterest: Money(amountMinor: fullProj.interest, currency: currency),
            interestSaved: Money(amountMinor: saved, currency: currency),
            monthsSaved: monthsSaved
        )
    }

    // MARK: - Task 28 · Extra-payment impact

    /// How much interest and time a recurring **extra** monthly payment saves on a whole plan. Compares
    /// the baseline plan against the same plan with `extra` added to the monthly budget, in `currency`.
    public struct ExtraPaymentImpact: Hashable, Sendable {
        public let baselineMonths: Int
        public let baselineInterest: Money
        public let acceleratedMonths: Int
        public let acceleratedInterest: Money
        public let interestSaved: Money
        public let monthsSaved: Int
        public let bothFeasible: Bool
    }

    public func extraPaymentImpact(
        debts: [DebtAccount],
        strategy: PayoffStrategy,
        monthlyBudget: Money,
        extra: Money,
        currency: Currency
    ) -> ExtraPaymentImpact {
        let baseline = plan(debts: debts, strategy: strategy, monthlyBudget: monthlyBudget, currency: currency)
        // Only add `extra` when it is in the plan's currency — never mix minor units across currencies
        // (no implicit FX). Guard the addition so a pathological figure clamps instead of trapping.
        let extraMinor = extra.currency == currency ? extra.amountMinor : 0
        let (sum, overflow) = monthlyBudget.amountMinor.addingReportingOverflow(extraMinor)
        let boostedBudget = Money(amountMinor: overflow ? Int64.max : sum, currency: currency)
        let accelerated = plan(debts: debts, strategy: strategy, monthlyBudget: boostedBudget, currency: currency)
        let bothFeasible = baseline.isFeasible && accelerated.isFeasible && !baseline.isEmpty
        let interestSaved = max(0, baseline.totalInterest.amountMinor - accelerated.totalInterest.amountMinor)
        let monthsSaved = bothFeasible ? max(0, baseline.months - accelerated.months) : 0
        return ExtraPaymentImpact(
            baselineMonths: baseline.months,
            baselineInterest: baseline.totalInterest,
            acceleratedMonths: accelerated.months,
            acceleratedInterest: accelerated.totalInterest,
            interestSaved: Money(amountMinor: interestSaved, currency: currency),
            monthsSaved: monthsSaved,
            bothFeasible: bothFeasible
        )
    }

    // MARK: - Task 26 · Interest / profit paid-to-date

    /// Interest (or Islamic *profit*) paid so far on a liability, derived from how much has been paid
    /// down versus the original financed amount — for an installment/loan with a known `totalAmount`
    /// (financed) and `totalRepayable`. When `totalRepayable` is set, the implied total cost is
    /// `totalRepayable - totalAmount`, and the share paid-to-date is proportional to principal repaid.
    ///
    /// For a reducing-balance debt where each payment's interest split is known, prefer summing
    /// `PayoffMonth.interestPaid` — this method is the lightweight estimate for liabilities recorded
    /// with only the headline figures.
    public func interestPaidToDate(
        totalRepayable: Money,
        financed: Money,
        remaining: Money
    ) -> Money {
        let currency = financed.currency
        guard totalRepayable.currency == currency, remaining.currency == currency else {
            return .zero(in: currency)
        }
        let totalCost = max(0, totalRepayable.amountMinor - financed.amountMinor)
        let principalPaid = max(0, financed.amountMinor - remaining.amountMinor)
        guard financed.amountMinor > 0, totalCost > 0 else { return .zero(in: currency) }
        // Proportional: cost recognized in step with principal retired. Floor so it never overstates.
        // Guard the multiply: a large financed amount × principal could overflow Int64; clamp to
        // Int64.max so a pathological figure degrades gracefully instead of trapping.
        let (product, overflow) = totalCost.multipliedReportingOverflow(by: principalPaid)
        let paid = (overflow ? Int64.max : product) / financed.amountMinor
        return Money(amountMinor: paid, currency: currency)
    }

    // MARK: - Task 27 · Debt-to-income ratio

    /// Debt-to-income inputs and result, in **one currency** (DTI mixing currencies is meaningless,
    /// so the caller scopes to a currency — usually the user's salary currency).
    public struct DebtToIncome: Hashable, Sendable {
        public let monthlyDebtPayments: Money
        public let monthlyIncome: Money
        /// Ratio in basis points (e.g. 3600 = 36.00%). `nil` when income is zero (undefined).
        public let ratioBps: Int?

        /// Lender rule-of-thumb bands for the front/back-end ratio.
        public enum Band: String, Sendable { case healthy, caution, high }
        public var band: Band? {
            guard let bps = ratioBps else { return nil }
            if bps <= 3600 { return .healthy }   // ≤ 36%
            if bps <= 4300 { return .caution }   // ≤ 43% (common qualified-mortgage ceiling)
            return .high
        }
    }

    /// Debt-to-income from total monthly debt obligations and monthly income, same currency.
    public func debtToIncome(monthlyDebtPayments: Money, monthlyIncome: Money) -> DebtToIncome {
        let bps: Int?
        if monthlyIncome.amountMinor > 0 {
            // Multiply before dividing; round to nearest bp. Guard the multiply: a large debt figure
            // times 10_000 can overflow Int64 before the divide, and the final Int(...) cast can trap
            // on a value outside Int's range. On any overflow the ratio is undefined → nil.
            let (scaled, mulOverflow) = monthlyDebtPayments.amountMinor.multipliedReportingOverflow(by: 10_000)
            let (rounded, addOverflow) = scaled.addingReportingOverflow(monthlyIncome.amountMinor / 2)
            if mulOverflow || addOverflow {
                bps = nil
            } else {
                let ratio = rounded / monthlyIncome.amountMinor
                bps = (ratio >= Int64(Int.min) && ratio <= Int64(Int.max)) ? Int(ratio) : nil
            }
        } else {
            bps = nil
        }
        return DebtToIncome(monthlyDebtPayments: monthlyDebtPayments, monthlyIncome: monthlyIncome, ratioBps: bps)
    }

    // MARK: - Single-debt projection (shared by tasks 25 & 21)

    /// Project ONE debt against a fixed monthly `payment`, returning the schedule and totals. Public so
    /// the installment/amortization views can render the month-by-month table.
    public func schedule(debt: DebtAccount, payment: Money) -> [PayoffMonth] {
        var rows: [PayoffMonth] = []
        var balance = debt.balance.amountMinor
        let currency = debt.currency
        var month = 0
        let pay = payment.amountMinor
        while balance > 0 && month < Self.maxMonths {
            month += 1
            let previousBalance = balance
            let interest = Self.monthlyInterest(balance, aprBps: debt.aprBps)
            let owedThisMonth = balance + interest
            // Pay the smaller of the fixed payment and the full payoff (so the last row lands on zero).
            let thisPayment = min(pay, owedThisMonth)
            let principal = thisPayment - interest
            balance = owedThisMonth - thisPayment
            rows.append(PayoffMonth(
                monthIndex: month,
                interestPaid: Money(amountMinor: max(0, interest), currency: currency),
                principalPaid: Money(amountMinor: max(0, principal), currency: currency),
                payment: Money(amountMinor: thisPayment, currency: currency),
                remainingBalance: Money(amountMinor: max(0, balance), currency: currency)
            ))
            // Infeasible: the payment retires no principal and the balance is not falling → negative
            // amortization. Stop before it grows an unbounded 600-row table.
            if principal <= 0 && balance >= previousBalance { break }
        }
        return rows
    }

    // MARK: - Private

    private struct SingleProjection { let months: Int; let interest: Int64; let feasible: Bool }

    private func projectSingle(debt: DebtAccount, payment: Money) -> SingleProjection {
        var balance = debt.balance.amountMinor
        var interestTotal: Int64 = 0
        var month = 0
        let pay = payment.amountMinor
        while balance > 0 && month < Self.maxMonths {
            month += 1
            let interest = Self.monthlyInterest(balance, aprBps: debt.aprBps)
            // Accrue the stopping month's interest before deciding feasibility, so an infeasible
            // minimum still reports the interest that makes it infeasible (rather than under-counting).
            interestTotal += interest
            // Not even covering interest → infeasible.
            if pay <= interest { return SingleProjection(months: month, interest: interestTotal, feasible: false) }
            let owed = balance + interest
            let thisPayment = min(pay, owed)
            balance = owed - thisPayment
        }
        return SingleProjection(months: month, interest: interestTotal, feasible: balance <= 0)
    }

    /// One month's floored interest on `balance` minor units at `aprBps` nominal annual rate.
    static func monthlyInterest(_ balance: Int64, aprBps: Int) -> Int64 {
        guard aprBps > 0, balance > 0 else { return 0 }
        return balance * Int64(aprBps) / 10_000 / 12
    }
}
