// Task 123 — Freelance income tracker. Aggregates BUSINESS-scoped income (credits) into a per-currency
// summary plus a monthly trend, so a freelancer sees what they actually earned (separate from personal
// money in / out). Pure, deterministic, offline — mirrors `ReportingService`: one currency per summary,
// integer minor units, no implicit FX, bucketed on `ReportingService.reportCalendar`.
//
// "Income" here = CREDIT transactions whose scope is `.business` (task 121). Personal salary/transfers
// stay out of the freelance picture entirely. The trend reuses the same contiguous/zero-filled monthly
// bucketing discipline as `ReportingService.report` so a quiet month shows as a zero bar, not a gap.
import Foundation

/// One client/source's freelance income within a currency (grouped by `merchantName`, which is where the
/// payer name lands for an incoming transfer).
public struct FreelanceClientIncome: Hashable, Sendable, Identifiable {
    /// Payer / client display name, or `nil` for income with no merchant attributed.
    public let client: String?
    public let total: Money
    public let count: Int

    public var id: String { client ?? "__unattributed__" }
    public var isUnattributed: Bool { client == nil }
}

/// A freelance income summary for one currency over an optional date range.
public struct FreelanceIncomeSummary: Hashable, Sendable {
    public let currency: Currency
    /// Total business income (credits) in the window.
    public let total: Money
    /// Number of income transactions.
    public let count: Int
    /// Mean income per ACTIVE month (months with income), matching `ReportingService`'s average rule so a
    /// quiet month doesn't dilute the typical-earning figure. Zero when there was no income.
    public let monthlyAverage: Money
    /// Per-client breakdown, largest first.
    public let byClient: [FreelanceClientIncome]
    /// Contiguous monthly trend (oldest → newest, zero-filled gaps) for a sparkline/bar chart.
    public let monthlyTrend: [ReportBucket]

    public var isEmpty: Bool { count == 0 }
}

/// Pure freelance-income aggregation. Stateless; pass the transactions, get the summary.
public struct FreelanceIncomeService: Sendable {

    public init() {}

    /// Summarize business income for one `currency`, optionally scoped to `dateRange` (e.g. a tax year).
    public func summary(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> FreelanceIncomeSummary {
        let income = transactions.filter { tx in
            tx.isBusiness
                && tx.status.affectsBalance && tx.direction == .credit
                && tx.amount.currency == currency
                && !tx.excludedFromReports
                && (dateRange.map { $0.contains(tx.date) } ?? true)
        }

        // Totals + per-client grouping.
        var totalMinor: Int64 = 0
        var byClientMinor: [String?: Int64] = [:]
        var byClientCount: [String?: Int] = [:]
        // Monthly bucketing (contiguous, zero-filled — same discipline as ReportingService.report).
        var minorByMonth: [Date: Int64] = [:]
        for tx in income {
            totalMinor += tx.amount.amountMinor
            let key = tx.merchantName?.isEmpty == false ? tx.merchantName : nil
            byClientMinor[key, default: 0] += tx.amount.amountMinor
            byClientCount[key, default: 0] += 1
            let monthStart = calendar.dateInterval(of: .month, for: tx.date)?.start ?? tx.date
            minorByMonth[monthStart, default: 0] += tx.amount.amountMinor
        }

        let byClient = byClientMinor
            .map { client, minor in
                FreelanceClientIncome(client: client, total: Money(amountMinor: minor, currency: currency), count: byClientCount[client] ?? 0)
            }
            .sorted {
                $0.total.amountMinor != $1.total.amountMinor
                    ? $0.total.amountMinor > $1.total.amountMinor
                    : $0.id < $1.id
            }

        // Contiguous monthly trend.
        var trend: [ReportBucket] = []
        if let earliest = minorByMonth.keys.min(), let latest = minorByMonth.keys.max() {
            var cursor = earliest
            while cursor <= latest {
                let minor = minorByMonth[cursor] ?? 0
                trend.append(ReportBucket(start: cursor, total: Money(amountMinor: minor, currency: currency)))
                guard let next = calendar.date(byAdding: .month, value: 1, to: cursor) else { break }
                cursor = next
            }
        }

        let activeMonths = Swift.max(1, trend.filter { $0.total.amountMinor > 0 }.count)
        let averageMinor = income.isEmpty ? 0 : totalMinor / Int64(activeMonths)

        return FreelanceIncomeSummary(
            currency: currency,
            total: Money(amountMinor: totalMinor, currency: currency),
            count: income.count,
            monthlyAverage: Money(amountMinor: averageMinor, currency: currency),
            byClient: byClient,
            monthlyTrend: trend
        )
    }

    /// Distinct currencies that appear on business INCOME, sorted by code — so the UI offers a currency
    /// switch only when freelance income spans more than one (no implicit FX).
    public func incomeCurrencies(in transactions: [Transaction]) -> [Currency] {
        var seen = Set<String>()
        var result: [Currency] = []
        for tx in transactions where tx.isBusiness && tx.status.affectsBalance && tx.direction == .credit {
            let currency = tx.amount.currency
            if seen.insert(currency.code).inserted { result.append(currency) }
        }
        return result.sorted { $0.code < $1.code }
    }
}

// MARK: - NF-068 — Variable-income budgeting mode -------------------------------------------------
//
// A salaried user budgets off a known, fixed monthly figure. A freelancer can't: income is irregular,
// so a fixed "monthly income" assumption either over-budgets in a lean month or leaves money idle in a
// fat one. NF-068 gives the freelancer segment two things the salaried path never needed:
//
//   1. A *trailing-average* income basis — budget off the mean of the last N active months of business
//      income, not a number the user typed once. This produces a `Money` the user can hand to
//      `BudgetEngine.availableToBudget(income:)` so the zero-based surface plans against a realistic,
//      self-updating figure.
//   2. "Fund as income lands" allocation — instead of front-loading every envelope on the 1st, fund each
//      category only up to the income actually *received so far this period*, in priority order. A lean
//      month funds the top-priority envelopes and leaves the rest underfunded (honestly), rather than
//      pretending money exists.
//
// Pure, `Sendable`, integer minor units, single-currency (no implicit FX) — mirrors `BudgetEngine`'s
// discipline. The premium gate (budgeting is NF-060 Premium; this is freelancer-scoped) is the CALLER's,
// exactly as `BudgetEngine` leaves it. No AI, offline, deterministic.

/// How a variable-income budget derives its planned monthly income.
public enum VariableIncomeBasis: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Mean of the last N *active* months of business income (irregular-income default).
    case trailingAverage
    /// A fixed figure the user supplies (parity with the salaried path).
    case fixed

    public var id: String { rawValue }

    public var displayNameEn: String {
        switch self {
        case .trailingAverage: return "Trailing average income"
        case .fixed:           return "Fixed monthly income"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .trailingAverage: return "متوسط الدخل المتحرك"
        case .fixed:           return "دخل شهري ثابت"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }
}

/// A trailing-average income basis for one currency: the mean of recent active months plus the supporting
/// figures (so the UI can show "based on N months, OMR X typical"). Integer minor units throughout.
public struct TrailingIncomeAverage: Hashable, Sendable {
    public let currency: Currency
    /// Mean income per ACTIVE month across the trailing window (months with income). Zero when the
    /// window had no income. This is the figure to budget against.
    public let monthlyAverage: Money
    /// Total income summed across the trailing window.
    public let total: Money
    /// Number of months in the trailing window that actually had income (the divisor used).
    public let activeMonths: Int
    /// Number of trailing calendar months considered (the requested window length, ≥ 1).
    public let windowMonths: Int

    /// True when the window had no income at all — the average is zero and a budget can't be planned yet.
    public var isEmpty: Bool { activeMonths == 0 }
}

/// Funding outcome for one category envelope under "fund as income lands": how much of its target the
/// income received so far is able to cover, in priority order. Integer minor units, single currency.
public struct EnvelopeFunding: Identifiable, Hashable, Sendable {
    /// Mirrors the allocation's id so a caller can join back to its `CategoryAllocation`.
    public let id: UUID
    public let categoryId: UUID?
    /// The envelope's target for the period.
    public let target: Money
    /// How much income actually reached this envelope (≤ target; 0 when income ran out before it).
    public let funded: Money
    /// `target − funded` (≥ 0): the shortfall still unfunded this period.
    public let shortfall: Money

    /// True when the envelope is fully funded for the period.
    public var isFullyFunded: Bool { shortfall.amountMinor == 0 }
    /// Funded fraction 0…10000 bp (capped; 10000 when target is 0, i.e. nothing to fund).
    public var fundedBasisPoints: Int {
        guard target.amountMinor > 0 else { return 10_000 }
        let bp = Int((funded.amountMinor * 10_000) / target.amountMinor)
        return Swift.min(10_000, Swift.max(0, bp))
    }
}

/// The whole "fund as income lands" plan for one period: income available, per-envelope funding (in the
/// priority order the caller supplied), and the leftover income after every envelope was funded.
public struct IncomeLandingPlan: Hashable, Sendable {
    public let currency: Currency
    /// Income received so far this period (the funding ceiling).
    public let availableIncome: Money
    /// Per-envelope funding, in the priority order the allocations were passed (highest priority first).
    public let envelopes: [EnvelopeFunding]
    /// Income left over after every envelope reached its target (≥ 0).
    public let unfunded: Money
    /// Total still needed to fully fund every envelope this period (sum of shortfalls; ≥ 0).
    public let totalShortfall: Money

    /// True when income covered every envelope's target (no shortfall anywhere).
    public var isFullyFunded: Bool { totalShortfall.amountMinor == 0 }
    /// True when there's income still to assign after all envelopes are full.
    public var hasSurplus: Bool { unfunded.amountMinor > 0 }
}

extension FreelanceIncomeService {

    /// The trailing-average business-income basis for `currency`: the mean income per *active* month over
    /// the last `windowMonths` calendar months ending at `reference`.
    ///
    /// Business CREDITS (the same income definition as `summary`) inside the trailing window are bucketed
    /// by month; the average divides the windowed total by the number of months that actually had income
    /// (mirrors `summary.monthlyAverage` and `ReportingService`'s active-period rule — a quiet month
    /// doesn't dilute the typical-earning figure). `windowMonths` is clamped to ≥ 1.
    ///
    /// Deterministic, offline, integer minor units, single currency (no implicit FX).
    public func trailingAverage(
        currency: Currency,
        transactions: [Transaction],
        windowMonths: Int = 6,
        reference: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> TrailingIncomeAverage {
        let window = Swift.max(1, windowMonths)
        // Half-open window = [earliestStart, nextMonthStart): start of (reference − (window−1) months)
        // up to (but not including) the start of the month AFTER reference's month. Using a half-open
        // range avoids both the "−1 second" boundary hole (a credit stamped at the month's final instant
        // is kept) and any backwards/reversed range when bounds can't be computed — in that case we return
        // an empty average rather than silently scanning a wrong span of history.
        let refMonthStart = calendar.dateInterval(of: .month, for: reference)?.start
            ?? calendar.startOfDay(for: reference)
        guard
            let earliestStart = calendar.date(byAdding: .month, value: -(window - 1), to: refMonthStart),
            let nextMonthStart = calendar.date(byAdding: .month, value: 1, to: refMonthStart),
            earliestStart < nextMonthStart
        else {
            return TrailingIncomeAverage(
                currency: currency,
                monthlyAverage: Money(amountMinor: 0, currency: currency),
                total: Money(amountMinor: 0, currency: currency),
                activeMonths: 0,
                windowMonths: window
            )
        }

        // Sum each month's income first, then decide "active" (RPT-26): a month is active when its SUMMED
        // income is > 0, and only non-negative credits contribute — so the divisor (active months) and the
        // numerator (total) use one consistent definition. A net-zero or negative month neither inflates
        // the divisor nor corrupts the total.
        var minorByMonth: [Date: Int64] = [:]
        for tx in transactions where tx.isBusiness
            && tx.status.affectsBalance && tx.direction == .credit
            && tx.amount.currency == currency
            && !tx.excludedFromReports
            && tx.date >= earliestStart
            && tx.date < nextMonthStart {
            let credit = Swift.max(0, tx.amount.amountMinor)
            guard credit > 0 else { continue }
            let monthStart = calendar.dateInterval(of: .month, for: tx.date)?.start ?? tx.date
            minorByMonth[monthStart, default: 0] += credit
        }

        var totalMinor: Int64 = 0
        var active = 0
        for (_, monthTotal) in minorByMonth where monthTotal > 0 {
            totalMinor += monthTotal
            active += 1
        }
        let averageMinor = active == 0 ? 0 : totalMinor / Int64(active)
        return TrailingIncomeAverage(
            currency: currency,
            monthlyAverage: Money(amountMinor: averageMinor, currency: currency),
            total: Money(amountMinor: totalMinor, currency: currency),
            activeMonths: active,
            windowMonths: window
        )
    }

    /// The planned monthly income to budget against under a chosen `basis`, for `currency`.
    ///
    /// - `.trailingAverage`: the trailing-average monthly figure (`trailingAverage(...).monthlyAverage`).
    /// - `.fixed`: the caller-supplied `fixedIncome` (or zero when none/mismatched currency).
    ///
    /// Hand the result to `BudgetEngine.availableToBudget(income:)` so the zero-based surface plans
    /// against a realistic, self-updating income rather than a fixed salary. Single currency, deterministic.
    public func plannedIncome(
        basis: VariableIncomeBasis,
        currency: Currency,
        transactions: [Transaction],
        fixedIncome: Money? = nil,
        windowMonths: Int = 6,
        reference: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) -> Money {
        switch basis {
        case .trailingAverage:
            return trailingAverage(
                currency: currency,
                transactions: transactions,
                windowMonths: windowMonths,
                reference: reference,
                calendar: calendar
            ).monthlyAverage
        case .fixed:
            if let fixedIncome, fixedIncome.currency == currency, fixedIncome.amountMinor >= 0 {
                return fixedIncome
            }
            return Money(amountMinor: 0, currency: currency)
        }
    }

    /// Income actually RECEIVED so far in the period — business credits inside `window` up to (and
    /// including) `asOf`. This is the funding ceiling for "fund as income lands": you can only fund
    /// envelopes with money that has already landed, not money you expect later in the month.
    ///
    /// Single currency, excludes `excludedFromReports`, integer minor units, deterministic.
    public func incomeReceived(
        in window: ClosedRange<Date>,
        currency: Currency,
        transactions: [Transaction],
        asOf: Date = Date()
    ) -> Money {
        var minor: Int64 = 0
        for tx in transactions where tx.isBusiness
            && tx.status.affectsBalance && tx.direction == .credit
            && tx.amount.currency == currency
            && !tx.excludedFromReports
            && window.contains(tx.date)
            && tx.date <= asOf {
            minor += tx.amount.amountMinor
        }
        return Money(amountMinor: minor, currency: currency)
    }

    /// "Fund as income lands": distribute the income *received so far* across `allocations` in the order
    /// they are passed (highest priority first), funding each envelope up to its target before moving on.
    ///
    /// A lean month funds the leading envelopes fully and leaves later ones short (honestly); a fat month
    /// fills every envelope and reports the surplus as `unfunded`. The income ceiling is computed from the
    /// transactions inside the resolved period `window` up to `asOf` (so a mid-month view funds only what
    /// has truly arrived). Pass an explicit `availableIncome` to override that derivation.
    ///
    /// `allocations` whose currency context differs are taken at face value in `currency` (allocations are
    /// single-currency by construction; the caller passes the budget currency). Negative allocation
    /// amounts are clamped to zero. Pure, deterministic, integer minor units.
    public func fundAsIncomeLands(
        allocations: [CategoryAllocation],
        currency: Currency,
        transactions: [Transaction] = [],
        window: ClosedRange<Date>,
        asOf: Date = Date(),
        availableIncome: Money? = nil
    ) -> IncomeLandingPlan {
        let ceiling: Money
        if let availableIncome, availableIncome.currency == currency, availableIncome.amountMinor >= 0 {
            ceiling = availableIncome
        } else {
            ceiling = incomeReceived(in: window, currency: currency, transactions: transactions, asOf: asOf)
        }

        var remaining = ceiling.amountMinor
        var envelopes: [EnvelopeFunding] = []
        envelopes.reserveCapacity(allocations.count)
        var totalShortfallMinor: Int64 = 0

        for alloc in allocations {
            let targetMinor = Swift.max(0, alloc.amountMinor)
            let fundedMinor = Swift.max(0, Swift.min(targetMinor, remaining))
            remaining -= fundedMinor
            let shortfallMinor = targetMinor - fundedMinor
            totalShortfallMinor += shortfallMinor
            envelopes.append(
                EnvelopeFunding(
                    id: alloc.id,
                    categoryId: alloc.categoryId,
                    target: Money(amountMinor: targetMinor, currency: currency),
                    funded: Money(amountMinor: fundedMinor, currency: currency),
                    shortfall: Money(amountMinor: shortfallMinor, currency: currency)
                )
            )
        }

        return IncomeLandingPlan(
            currency: currency,
            availableIncome: ceiling,
            envelopes: envelopes,
            unfunded: Money(amountMinor: Swift.max(0, remaining), currency: currency),
            totalShortfall: Money(amountMinor: totalShortfallMinor, currency: currency)
        )
    }
}
