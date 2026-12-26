// Pure, Sendable bills/subscriptions/recurring intelligence: detectors over RecurringItem + Transaction.
//
// Tasks 29–37 of the "Bills, subscriptions & recurring intelligence" category. Mirrors the discipline of
// `ReportingService` / `RecurringCalculator`: stateless value type, money stays in **integer minor units**
// (never assumes 2 decimals — OMR is 3), no implicit FX (every grouping is per-currency), Gregorian /
// Asia-Muscat report calendar by default, and zero Apple-UI / persistence dependencies so it is trivially
// testable and reusable on Android. Nothing here touches the network or AI — these are deterministic
// detectors free users get too.
//
// "Subscription" / "bill" here just means a `RecurringItem` with `.debit` direction; recurring income
// (`.credit`) is never counted as a cost. Transactions feed the *evidence* side (price drift, forgotten
// subs, utility usage, variance), while RecurringItems carry the *expected* schedule.
import Foundation

// MARK: - Shared result models

/// One entry in the bill calendar (task 29): a concrete due occurrence on a specific day.
public struct BillCalendarEntry: Hashable, Sendable, Identifiable {
    public let itemId: UUID
    public let name: String
    public let amount: Money
    public let dueDate: Date
    /// Negative when the occurrence is in the past relative to the calendar's "from" date (overdue).
    public let daysUntil: Int

    public var id: String { "\(itemId.uuidString)@\(dueDate.timeIntervalSinceReferenceDate)" }
    public var isOverdue: Bool { daysUntil < 0 }

    public init(itemId: UUID, name: String, amount: Money, dueDate: Date, daysUntil: Int) {
        self.itemId = itemId
        self.name = name
        self.amount = amount
        self.dueDate = dueDate
        self.daysUntil = daysUntil
    }
}

/// A free trial about to convert to a paid charge (task 30).
public struct TrialEndingAlert: Hashable, Sendable, Identifiable {
    public let itemId: UUID
    public let name: String
    /// What the user will be charged once the trial converts (the recurring item's amount).
    public let amount: Money
    public let trialEndDate: Date
    public let daysUntil: Int

    public var id: UUID { itemId }

    public init(itemId: UUID, name: String, amount: Money, trialEndDate: Date, daysUntil: Int) {
        self.itemId = itemId
        self.name = name
        self.amount = amount
        self.trialEndDate = trialEndDate
        self.daysUntil = daysUntil
    }
}

/// A detected price increase on a recurring charge (task 31): two consecutive same-merchant debits whose
/// amount went up by more than a tolerance. All amounts share one currency (no FX).
public struct PriceChange: Hashable, Sendable, Identifiable {
    public let merchant: String
    public let previousAmount: Money
    public let currentAmount: Money
    public let previousDate: Date
    public let currentDate: Date

    public var id: String { "\(merchant)@\(currentDate.timeIntervalSinceReferenceDate)" }

    /// Increase in minor units (always > 0 for a detected increase).
    public var deltaMinor: Int64 { currentAmount.amountMinor - previousAmount.amountMinor }
    public var delta: Money { Money(amountMinor: deltaMinor, currency: currentAmount.currency) }

    /// Percent increase ×100 (basis-point-free integer permille-ish): e.g. 1500 == 15.00%. Integer math
    /// (×10000 / previous) so there is no floating-point money. Zero when the previous amount is zero.
    public var percentTimes100: Int {
        guard previousAmount.amountMinor > 0 else { return 0 }
        return Int((deltaMinor * 10_000) / previousAmount.amountMinor)
    }

    public init(merchant: String, previousAmount: Money, currentAmount: Money, previousDate: Date, currentDate: Date) {
        self.merchant = merchant
        self.previousAmount = previousAmount
        self.currentAmount = currentAmount
        self.previousDate = previousDate
        self.currentDate = currentDate
    }
}

/// A subscription the user may have forgotten (task 32): an active recurring debit whose next due date is
/// long overdue *and* which has no matching transaction in the recent past — i.e. it looks like it's still
/// billing (or the user stopped using it) but isn't being tracked/paid.
public struct ForgottenSubscription: Hashable, Sendable, Identifiable {
    public let itemId: UUID
    public let name: String
    public let amount: Money
    /// Whole days since the last matching transaction (or since `createdAt` if none was ever seen).
    public let daysSinceLastSeen: Int
    /// Annualized cost of continuing to pay this — the headline "you could save" figure.
    public let annualizedCost: Money

    public var id: UUID { itemId }

    public init(itemId: UUID, name: String, amount: Money, daysSinceLastSeen: Int, annualizedCost: Money) {
        self.itemId = itemId
        self.name = name
        self.amount = amount
        self.daysSinceLastSeen = daysSinceLastSeen
        self.annualizedCost = annualizedCost
    }
}

/// Two (or more) recurring items that look like the same subscription (task 33).
public struct DuplicateSubscriptionGroup: Hashable, Sendable, Identifiable {
    /// The normalized key the items collided on (lowercased, trimmed name).
    public let key: String
    public let items: [RecurringItem]

    public var id: String { key }
    /// Combined annual cost if BOTH are kept — the waste a user avoids by cancelling the duplicate.
    public let combinedAnnualCost: Money

    public init(key: String, items: [RecurringItem], combinedAnnualCost: Money) {
        self.key = key
        self.items = items
        self.combinedAnnualCost = combinedAnnualCost
    }
}

/// Projected annual cost of recurring subscriptions, per currency (task 34).
public struct AnnualProjection: Hashable, Sendable, Identifiable {
    public let currency: Currency
    /// Sum of every active debit item's per-year cost.
    public let total: Money
    /// Per-item contribution, largest first (the "where the money goes" breakdown).
    public let breakdown: [Line]

    public var id: String { currency.code }

    public struct Line: Hashable, Sendable, Identifiable {
        public let itemId: UUID
        public let name: String
        public let annualCost: Money
        public var id: UUID { itemId }
        public init(itemId: UUID, name: String, annualCost: Money) {
            self.itemId = itemId
            self.name = name
            self.annualCost = annualCost
        }
    }

    public init(currency: Currency, total: Money, breakdown: [Line]) {
        self.currency = currency
        self.total = total
        self.breakdown = breakdown
    }
}

/// One step of a generated cancellation checklist (task 35). Pure data — the UI renders checkboxes.
public struct CancellationStep: Hashable, Sendable, Identifiable {
    public let order: Int
    /// Localization key (resolved by the UI via `String(localized:)`), NOT pre-rendered text, so the
    /// service stays Apple-free and the copy stays bilingual.
    public let titleKey: String
    public var id: Int { order }

    public init(order: Int, titleKey: String) {
        self.order = order
        self.titleKey = titleKey
    }
}

/// A point in a utility-usage trend (task 36): the period start and the amount billed in it. "Usage" is
/// proxied by billed amount (we don't ingest kWh/m³), so this is a *cost* trend for a single utility.
public struct UtilityUsagePoint: Hashable, Sendable, Identifiable {
    public let periodStart: Date
    public let amount: Money
    public var id: Date { periodStart }
    public init(periodStart: Date, amount: Money) {
        self.periodStart = periodStart
        self.amount = amount
    }
}

/// The direction a utility trend is heading.
public enum UsageTrendDirection: String, Hashable, Sendable {
    case rising, falling, flat
}

/// A utility-usage trend for one merchant/currency (task 36).
public struct UtilityUsageTrend: Hashable, Sendable {
    public let merchant: String
    public let currency: Currency
    public let points: [UtilityUsagePoint]
    public let direction: UsageTrendDirection
    /// Average per active period, minor units (for "you usually pay …").
    public let average: Money

    public var isEmpty: Bool { points.isEmpty }

    public init(merchant: String, currency: Currency, points: [UtilityUsagePoint], direction: UsageTrendDirection, average: Money) {
        self.merchant = merchant
        self.currency = currency
        self.points = points
        self.direction = direction
        self.average = average
    }
}

/// Outcome of comparing a recurring item's expected amount to what was actually billed (task 37).
public struct BillVariance: Hashable, Sendable, Identifiable {
    public let itemId: UUID
    public let name: String
    public let expected: Money
    public let actual: Money
    public let billedDate: Date

    public var id: String { "\(itemId.uuidString)@\(billedDate.timeIntervalSinceReferenceDate)" }

    /// actual − expected in minor units: positive == overcharged, negative == undercharged/discount.
    public var deltaMinor: Int64 { actual.amountMinor - expected.amountMinor }
    public var delta: Money { Money(amountMinor: deltaMinor, currency: actual.currency) }
    public var isOvercharge: Bool { deltaMinor > 0 }

    public init(itemId: UUID, name: String, expected: Money, actual: Money, billedDate: Date) {
        self.itemId = itemId
        self.name = name
        self.expected = expected
        self.actual = actual
        self.billedDate = billedDate
    }
}

/// NF-058 — a sinking-fund proposal auto-derived from a large, low-frequency recurring bill. The idea:
/// a yearly insurance premium or quarterly fee is the hardest thing to budget for because it lands as a
/// lump sum; instead we propose saving a fixed *monthly* set-aside so the cash is ready when the bill
/// falls due. Pure data — the UI/`GoalEngine` turns an accepted proposal into an actual `Goal`. All
/// amounts stay in the item's own currency (no FX) and integer minor units (OMR-safe).
public struct SinkingFundProposal: Hashable, Sendable, Identifiable {
    public let itemId: UUID
    public let name: String
    /// What the bill costs across one full year (the sinking-fund target if you save a year ahead).
    public let annualCost: Money
    /// The recommended amount to set aside every month so the annual cost is fully funded over 12 months
    /// (ceiling division — the last month rounds up so you are never short).
    public let monthlySetAside: Money
    /// The single charge amount you are saving toward (e.g. one yearly premium) — the goal's natural
    /// target when you'd rather fund just the *next* occurrence than a rolling year.
    public let perOccurrenceAmount: Money
    /// The item's frequency, so the UI can explain "billed yearly / quarterly".
    public let frequency: RecurrenceFrequency
    /// When the next lump-sum payment falls due — the deadline a derived goal would target.
    public let nextDueDate: Date

    public var id: UUID { itemId }

    public init(
        itemId: UUID, name: String, annualCost: Money, monthlySetAside: Money,
        perOccurrenceAmount: Money, frequency: RecurrenceFrequency, nextDueDate: Date
    ) {
        self.itemId = itemId
        self.name = name
        self.annualCost = annualCost
        self.monthlySetAside = monthlySetAside
        self.perOccurrenceAmount = perOccurrenceAmount
        self.frequency = frequency
        self.nextDueDate = nextDueDate
    }
}

/// NF-080 — one month's total committed subscription cost (the "monthly-equivalent" of every active debit
/// recurring item that existed in that month), per currency. Oldest → newest by `monthStart`. Cost is the
/// sum of each item's monthly-equivalent (`annualCost / 12`) once the item exists (`createdAt`), so the
/// series rises as the user accumulates subscriptions — the creep signal.
public struct SubscriptionTrendPoint: Hashable, Sendable, Identifiable {
    public let monthStart: Date
    public let currency: Currency
    /// Monthly-equivalent committed subscription cost in this month, minor units.
    public let committedMinor: Int64
    /// Number of distinct active subscriptions contributing in this month (the "you now pay for N" count).
    public let activeCount: Int

    public var id: Date { monthStart }
    public var committed: Money { Money(amountMinor: committedMinor, currency: currency) }

    public init(monthStart: Date, currency: Currency, committedMinor: Int64, activeCount: Int) {
        self.monthStart = monthStart
        self.currency = currency
        self.committedMinor = committedMinor
        self.activeCount = activeCount
    }
}

/// NF-080 — the headline "your subscriptions are creeping up" verdict for one currency: how the latest
/// month's committed subscription cost compares to the earliest in the window, with a percentage and the
/// month-over-month series behind it. `isCreeping` is true only when the rise clears a tolerance band so
/// flat/noisy data isn't alarmed about.
public struct SubscriptionCreepInsight: Hashable, Sendable, Identifiable {
    public let currency: Currency
    public let points: [SubscriptionTrendPoint]
    public let direction: UsageTrendDirection
    /// Earliest active month's committed cost (the baseline).
    public let startMinor: Int64
    /// Latest month's committed cost (today).
    public let endMinor: Int64

    public var id: String { currency.code }
    public var start: Money { Money(amountMinor: startMinor, currency: currency) }
    public var end: Money { Money(amountMinor: endMinor, currency: currency) }
    public var deltaMinor: Int64 { endMinor - startMinor }
    public var delta: Money { Money(amountMinor: deltaMinor, currency: currency) }
    public var isCreeping: Bool { direction == .rising }
    public var isEmpty: Bool { points.isEmpty }
    /// Percent change ×100 (e.g. 2500 == +25.00%); 0 when the baseline is zero. Integer math (no float money).
    public var changeTimes100: Int {
        guard startMinor > 0 else { return 0 }
        return Int((deltaMinor * 10_000) / startMinor)
    }

    public init(currency: Currency, points: [SubscriptionTrendPoint], direction: UsageTrendDirection, startMinor: Int64, endMinor: Int64) {
        self.currency = currency
        self.points = points
        self.direction = direction
        self.startMinor = startMinor
        self.endMinor = endMinor
    }
}

// MARK: - The service

/// Deterministic detectors over recurring items + transactions. Stateless and pure: the caller passes the
/// data, the service does the arithmetic. Defaults to `ReportingService.reportCalendar` so all date math
/// agrees with the rest of the app (Gregorian / Asia-Muscat, week starts Saturday).
public struct BillIntelligenceService: Sendable {

    public init() {}

    private var calendar: Calendar { ReportingService.reportCalendar }

    // MARK: - 29 Bill calendar

    /// Every active **debit** occurrence due on or before `from + days`, oldest first then name. Overdue
    /// occurrences (due before `from`) are included so a forgotten bill isn't hidden. A single item that
    /// recurs more than once inside the window contributes one entry per occurrence (e.g. a weekly bill
    /// over a 30-day window appears ~4 times), so the calendar is honest about how many payments land.
    public func billCalendar(
        items: [RecurringItem],
        within days: Int,
        from now: Date = Date(),
        calendar cal: Calendar? = nil
    ) -> [BillCalendarEntry] {
        let calendar = cal ?? self.calendar
        let start = calendar.startOfDay(for: now)
        guard let horizon = calendar.date(byAdding: .day, value: days, to: start) else { return [] }

        var entries: [BillCalendarEntry] = []
        for item in items where item.isActive && item.direction == .debit {
            guard let end = calendar.date(byAdding: .day, value: 1, to: horizon) else { continue }
            for due in item.occurrences(through: end, calendar: calendar) where due < end {
                let daysUntil = calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: due)).day ?? 0
                entries.append(BillCalendarEntry(
                    itemId: item.id, name: item.name, amount: item.amount, dueDate: due, daysUntil: daysUntil
                ))
            }
        }
        return entries.sorted { ($0.dueDate, $0.name) < ($1.dueDate, $1.name) }
    }

    // MARK: - 30 Free-trial-ending reminder

    /// Active items whose `trialEndDate` falls within `[from, from + days]` (a trial that already lapsed is
    /// excluded — there's nothing to remind about), soonest first. The amount shown is what the user will
    /// be charged once the trial converts. Items with no trial are ignored.
    public func trialsEnding(
        items: [RecurringItem],
        trialEndDates: [UUID: Date],
        within days: Int,
        from now: Date = Date(),
        calendar cal: Calendar? = nil
    ) -> [TrialEndingAlert] {
        let calendar = cal ?? self.calendar
        let start = calendar.startOfDay(for: now)
        guard let horizon = calendar.date(byAdding: .day, value: days, to: start) else { return [] }

        var alerts: [TrialEndingAlert] = []
        for item in items where item.isActive && item.direction == .debit {
            guard let end = trialEndDates[item.id] else { continue }
            let endDay = calendar.startOfDay(for: end)
            guard endDay >= start && endDay <= horizon else { continue }
            let daysUntil = calendar.dateComponents([.day], from: start, to: endDay).day ?? 0
            alerts.append(TrialEndingAlert(
                itemId: item.id, name: item.name, amount: item.amount, trialEndDate: end, daysUntil: daysUntil
            ))
        }
        return alerts.sorted { ($0.trialEndDate, $0.name) < ($1.trialEndDate, $1.name) }
    }

    // MARK: - 31 Price-increase detection

    /// Detect recurring charges whose amount rose between consecutive occurrences. Groups **debit**
    /// transactions by (normalized merchant, currency), orders each group by date, and flags any step-up
    /// larger than `minPercentTimes100` (default 5.00%). One `PriceChange` per upward step (so a price that
    /// rose twice yields two entries). Currencies never mix (no FX). A `minMinorDelta` floor suppresses
    /// trivial rounding noise.
    public func priceIncreases(
        transactions: [Transaction],
        minPercentTimes100: Int = 500,
        minMinorDelta: Int64 = 1,
        merchantNormalizer: (String) -> String = BillIntelligenceService.defaultNormalize
    ) -> [PriceChange] {
        var byKey: [String: [Transaction]] = [:]
        for tx in transactions where ReportingService.movement(tx) == .spend {
            guard let raw = tx.merchantName else { continue }
            let name = merchantNormalizer(raw)
            guard !name.isEmpty else { continue }
            let key = "\(name)|\(tx.amount.currency.code)"
            byKey[key, default: []].append(tx)
        }

        var changes: [PriceChange] = []
        for (_, group) in byKey {
            guard group.count >= 2 else { continue }
            let ordered = group.sorted { ($0.date, $0.createdAt) < ($1.date, $1.createdAt) }
            for i in 1..<ordered.count {
                let prev = ordered[i - 1]
                let curr = ordered[i]
                let delta = curr.amount.amountMinor - prev.amount.amountMinor
                guard delta >= minMinorDelta, prev.amount.amountMinor > 0 else { continue }
                let pct = Int((delta * 10_000) / prev.amount.amountMinor)
                guard pct >= minPercentTimes100 else { continue }
                changes.append(PriceChange(
                    merchant: curr.merchantName ?? merchantNormalizer(curr.merchantName ?? ""),
                    previousAmount: prev.amount, currentAmount: curr.amount,
                    previousDate: prev.date, currentDate: curr.date
                ))
            }
        }
        // Largest jump first, then most recent, then merchant — deterministic ordering.
        return changes.sorted {
            if $0.deltaMinor != $1.deltaMinor { return $0.deltaMinor > $1.deltaMinor }
            if $0.currentDate != $1.currentDate { return $0.currentDate > $1.currentDate }
            return $0.merchant < $1.merchant
        }
    }

    // MARK: - 32 Forgotten-subscription finder

    /// Active **debit** items that look forgotten: nothing in `transactions` matches the item's merchant
    /// within `staleDays`, so the user is likely still paying for something they no longer use (or that is
    /// silently billing without being tracked). Matching is by normalized merchant name == normalized item
    /// name. `from` defaults to now. Ordered by largest annualized cost (biggest potential saving first).
    public func forgottenSubscriptions(
        items: [RecurringItem],
        transactions: [Transaction],
        staleDays: Int = 90,
        from now: Date = Date(),
        calendar cal: Calendar? = nil,
        merchantNormalizer: (String) -> String = BillIntelligenceService.defaultNormalize
    ) -> [ForgottenSubscription] {
        let calendar = cal ?? self.calendar
        let start = calendar.startOfDay(for: now)
        guard let cutoff = calendar.date(byAdding: .day, value: -staleDays, to: start) else { return [] }

        // Last transaction date per normalized merchant (debits only).
        var lastSeen: [String: Date] = [:]
        for tx in transactions where ReportingService.movement(tx) == .spend {
            guard let raw = tx.merchantName else { continue }
            let name = merchantNormalizer(raw)
            guard !name.isEmpty else { continue }
            if let existing = lastSeen[name] { if tx.date > existing { lastSeen[name] = tx.date } }
            else { lastSeen[name] = tx.date }
        }

        var results: [ForgottenSubscription] = []
        for item in items where item.isActive && item.direction == .debit {
            let key = merchantNormalizer(item.name)
            let last = lastSeen[key]
            // Forgotten when: never seen, OR last seen before the cutoff.
            let isForgotten = (last == nil) || (last! < cutoff)
            guard isForgotten else { continue }
            let reference = last ?? item.createdAt
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: reference), to: start).day ?? 0
            results.append(ForgottenSubscription(
                itemId: item.id, name: item.name, amount: item.amount,
                daysSinceLastSeen: max(0, days),
                annualizedCost: Self.annualCost(of: item)
            ))
        }
        return results.sorted {
            if $0.annualizedCost.amountMinor != $1.annualizedCost.amountMinor {
                return $0.annualizedCost.amountMinor > $1.annualizedCost.amountMinor
            }
            return $0.name < $1.name
        }
    }

    // MARK: - 33 Duplicate-subscription detector

    /// Groups active **debit** items that share a normalized name within the SAME currency — two Netflix
    /// rows, an annual + a monthly of the same service, a free + a premium dupe. Only groups of 2+ are
    /// returned. `combinedAnnualCost` is the total yearly spend across the group (what's at stake), sorted
    /// largest first.
    public func duplicateSubscriptions(
        items: [RecurringItem],
        merchantNormalizer: (String) -> String = BillIntelligenceService.defaultNormalize
    ) -> [DuplicateSubscriptionGroup] {
        var byKey: [String: [RecurringItem]] = [:]
        for item in items where item.isActive && item.direction == .debit {
            let name = merchantNormalizer(item.name)
            guard !name.isEmpty else { continue }
            let key = "\(name)|\(item.amount.currency.code)"
            byKey[key, default: []].append(item)
        }

        var groups: [DuplicateSubscriptionGroup] = []
        for (key, group) in byKey where group.count >= 2 {
            let currency = group[0].amount.currency
            let totalMinor = group.reduce(Int64(0)) { $0 + Self.annualCost(of: $1).amountMinor }
            groups.append(DuplicateSubscriptionGroup(
                key: key,
                items: group.sorted { ($0.name, $0.createdAt) < ($1.name, $1.createdAt) },
                combinedAnnualCost: Money(amountMinor: totalMinor, currency: currency)
            ))
        }
        return groups.sorted {
            if $0.combinedAnnualCost.amountMinor != $1.combinedAnnualCost.amountMinor {
                return $0.combinedAnnualCost.amountMinor > $1.combinedAnnualCost.amountMinor
            }
            return $0.key < $1.key
        }
    }

    // MARK: - 34 Annual subscription cost projection

    /// Projected yearly cost of all active **debit** recurring items, per currency (no FX blend). Each
    /// frequency is annualized (weekly ×52, biweekly ×26, monthly ×12, quarterly ×4, yearly ×1). Returns
    /// one `AnnualProjection` per currency, sorted by code; each carries a per-item breakdown sorted by
    /// cost descending.
    public func annualProjection(items: [RecurringItem]) -> [AnnualProjection] {
        var linesByCurrency: [String: (currency: Currency, lines: [AnnualProjection.Line])] = [:]
        for item in items where item.isActive && item.direction == .debit {
            let annual = Self.annualCost(of: item)
            let code = annual.currency.code
            let line = AnnualProjection.Line(itemId: item.id, name: item.name, annualCost: annual)
            if linesByCurrency[code] != nil {
                linesByCurrency[code]!.lines.append(line)
            } else {
                linesByCurrency[code] = (annual.currency, [line])
            }
        }

        return linesByCurrency.values
            .map { entry in
                let totalMinor = entry.lines.reduce(Int64(0)) { $0 + $1.annualCost.amountMinor }
                let breakdown = entry.lines.sorted {
                    $0.annualCost.amountMinor != $1.annualCost.amountMinor
                        ? $0.annualCost.amountMinor > $1.annualCost.amountMinor
                        : $0.name < $1.name
                }
                return AnnualProjection(
                    currency: entry.currency,
                    total: Money(amountMinor: totalMinor, currency: entry.currency),
                    breakdown: breakdown
                )
            }
            .sorted { $0.currency.code < $1.currency.code }
    }

    // MARK: - 35 Cancellation checklist

    /// A deterministic, ordered checklist for cancelling a subscription. Returns localization KEYS (not
    /// rendered text) so the UI resolves bilingual copy. The steps are tailored slightly by frequency
    /// (yearly/quarterly items get a "cancel before the renewal date" emphasis since the next charge is a
    /// large lump sum).
    public func cancellationChecklist(for item: RecurringItem) -> [CancellationStep] {
        var keys: [String] = [
            "bills.cancel.step.locateAccount",
            "bills.cancel.step.findCancelOption",
            "bills.cancel.step.confirmCancellation",
            "bills.cancel.step.saveConfirmation",
        ]
        switch item.frequency {
        case .yearly, .quarterly:
            keys.insert("bills.cancel.step.beforeRenewal", at: 1)
        case .weekly, .biweekly, .monthly:
            break
        }
        keys.append("bills.cancel.step.markInactive")
        return keys.enumerated().map { CancellationStep(order: $0.offset, titleKey: $0.element) }
    }

    // MARK: - 36 Utility-usage trend

    /// A per-period cost trend for a single utility merchant in one currency. Buckets `transactions` (the
    /// merchant's debits) by `period` using the report calendar, contiguous with zero-filled gaps (same
    /// honesty rule as `ReportingService.report`), and classifies the overall direction by comparing the
    /// average of the first half of active points to the second half (±`flatBandTimes100` tolerance, default
    /// 5.00%). Empty input → an empty, `.flat` trend.
    public func utilityUsageTrend(
        merchant: String,
        currency: Currency,
        transactions: [Transaction],
        period: ReportPeriod = .monthly,
        flatBandTimes100: Int = 500,
        calendar cal: Calendar? = nil,
        merchantNormalizer: (String) -> String = BillIntelligenceService.defaultNormalize
    ) -> UtilityUsageTrend {
        let calendar = cal ?? self.calendar
        let target = merchantNormalizer(merchant)
        let spend = transactions.filter {
            ReportingService.movement($0) == .spend
                && $0.amount.currency == currency
                && merchantNormalizer($0.merchantName ?? "") == target
        }
        var minorByStart: [Date: Int64] = [:]
        for tx in spend {
            let start = calendar.dateInterval(of: period.calendarComponent, for: tx.date)?.start ?? tx.date
            minorByStart[start, default: 0] += tx.amount.amountMinor
        }
        guard let earliest = minorByStart.keys.min(), let latest = minorByStart.keys.max() else {
            return UtilityUsageTrend(merchant: merchant, currency: currency, points: [], direction: .flat, average: .zero(in: currency))
        }

        var points: [UtilityUsagePoint] = []
        var cursor = earliest
        var guardCount = 0
        while cursor <= latest && guardCount < 600 {
            let minor = minorByStart[cursor] ?? 0
            points.append(UtilityUsagePoint(periodStart: cursor, amount: Money(amountMinor: minor, currency: currency)))
            guard let next = calendar.date(byAdding: period.calendarComponent, value: 1, to: cursor), next > cursor else { break }
            cursor = next
            guardCount += 1
        }

        let active = points.filter { $0.amount.amountMinor > 0 }
        let totalMinor = points.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let avgMinor = active.isEmpty ? 0 : totalMinor / Int64(active.count)

        let direction = Self.classifyDirection(active.map(\.amount.amountMinor), flatBandTimes100: flatBandTimes100)
        return UtilityUsageTrend(
            merchant: merchant, currency: currency, points: points, direction: direction,
            average: Money(amountMinor: avgMinor, currency: currency)
        )
    }

    // MARK: - 37 Bill-vs-expected variance

    /// Compare each active **debit** recurring item's expected amount against the actual transaction that
    /// paid it. For each item we take the most recent matching debit (normalized merchant == normalized
    /// item name, same currency) within `windowDays` of the item's next due date, and report the signed
    /// delta. Only variances whose magnitude exceeds `minMinorDelta` (default 1 minor unit) are returned,
    /// largest absolute overcharge first.
    public func billVariances(
        items: [RecurringItem],
        transactions: [Transaction],
        windowDays: Int = 7,
        minMinorDelta: Int64 = 1,
        calendar cal: Calendar? = nil,
        merchantNormalizer: (String) -> String = BillIntelligenceService.defaultNormalize
    ) -> [BillVariance] {
        let calendar = cal ?? self.calendar
        var variances: [BillVariance] = []

        for item in items where item.isActive && item.direction == .debit {
            let key = merchantNormalizer(item.name)
            guard !key.isEmpty else { continue }
            let windowStart = calendar.date(byAdding: .day, value: -windowDays, to: item.nextDueDate) ?? item.nextDueDate
            let windowEnd = calendar.date(byAdding: .day, value: windowDays, to: item.nextDueDate) ?? item.nextDueDate

            let candidates = transactions.filter {
                ReportingService.movement($0) == .spend
                    && $0.amount.currency == item.amount.currency
                    && merchantNormalizer($0.merchantName ?? "") == key
                    && $0.date >= windowStart && $0.date <= windowEnd
            }
            // Most recent matching charge represents "what was actually billed this cycle".
            guard let actual = candidates.max(by: { ($0.date, $0.createdAt) < ($1.date, $1.createdAt) }) else { continue }
            let delta = actual.amount.amountMinor - item.amount.amountMinor
            guard abs(delta) >= minMinorDelta else { continue }
            variances.append(BillVariance(
                itemId: item.id, name: item.name, expected: item.amount, actual: actual.amount, billedDate: actual.date
            ))
        }
        return variances.sorted {
            if $0.deltaMinor != $1.deltaMinor { return $0.deltaMinor > $1.deltaMinor }
            return $0.name < $1.name
        }
    }

    // MARK: - NF-058 Sinking-fund auto-derived from bills

    /// Propose a monthly set-aside for each large, low-frequency recurring bill so its lump-sum payment is
    /// fully funded by the time it falls due — the deterministic, free version of "open a goal for my car
    /// insurance" without the user doing any of the math. Only **active debit** items whose frequency is
    /// `.yearly` or `.quarterly` (configurable via `eligibleFrequencies`) AND whose annual cost is at least
    /// `minAnnualMinor` (default 0, i.e. all eligible) qualify — short, small bills like a monthly streaming
    /// fee aren't worth a sinking fund. The annual cost is divided into 12 equal monthly set-asides
    /// (ceiling division, so the user is never short on the last month).
    ///
    /// Pure data: an accepted `SinkingFundProposal` is what the caller hands to goal creation
    /// (`GoalEngine`/`GoalStore`) — `annualCost`/`perOccurrenceAmount` are the natural targets and
    /// `nextDueDate` the deadline. Sorted by largest monthly set-aside first (biggest budgeting relief
    /// first). Currencies never mix.
    public func sinkingFundProposals(
        items: [RecurringItem],
        eligibleFrequencies: Set<RecurrenceFrequency> = [.yearly, .quarterly],
        minAnnualMinor: Int64 = 0
    ) -> [SinkingFundProposal] {
        var proposals: [SinkingFundProposal] = []
        for item in items where item.isActive && item.direction == .debit {
            guard eligibleFrequencies.contains(item.frequency) else { continue }
            let annual = Self.annualCost(of: item)
            guard annual.amountMinor >= minAnnualMinor, annual.amountMinor > 0 else { continue }
            // Single agreed monthly-equivalent (ceiling over 12): the fund is fully covered (never short
            // on month 12) and matches the subscription-cost trend so the two figures agree (RPT-38).
            let monthlyMinor = Self.monthlyEquivalentMinor(of: item)
            proposals.append(SinkingFundProposal(
                itemId: item.id,
                name: item.name,
                annualCost: annual,
                monthlySetAside: Money(amountMinor: monthlyMinor, currency: annual.currency),
                perOccurrenceAmount: item.amount,
                frequency: item.frequency,
                nextDueDate: item.nextDueDate
            ))
        }
        return proposals.sorted {
            if $0.monthlySetAside.amountMinor != $1.monthlySetAside.amountMinor {
                return $0.monthlySetAside.amountMinor > $1.monthlySetAside.amountMinor
            }
            return $0.name < $1.name
        }
    }

    /// The single largest sinking-fund opportunity (or `nil` when none qualify) — convenience for a Home
    /// "set aside X/month for [bill]" nudge that surfaces just the one most-worth-it bill.
    public func topSinkingFundProposal(
        items: [RecurringItem],
        eligibleFrequencies: Set<RecurrenceFrequency> = [.yearly, .quarterly],
        minAnnualMinor: Int64 = 0
    ) -> SinkingFundProposal? {
        sinkingFundProposals(items: items, eligibleFrequencies: eligibleFrequencies, minAnnualMinor: minAnnualMinor).first
    }

    // MARK: - NF-080 Subscription-creep insight + report

    /// Month-over-month trend of total **committed subscription cost** for one currency: for each month in
    /// `[from - months + 1 … from]`, the sum of every active debit recurring item's monthly-equivalent
    /// cost (`annualCost / 12`), counting an item only once it exists (`createdAt <= month end`). The series
    /// therefore *rises as the user accumulates subscriptions* — the "subscription creep" signal. Distinct
    /// from `annualProjection` (a single annual sum *now*) and `priceIncreases` (per-charge drift): this is
    /// the **portfolio total over time**.
    ///
    /// Deterministic and offline — derived purely from the recurring set's amounts, frequencies and
    /// `createdAt`; no transactions or network needed. `months` is clamped to `1...120`. Oldest → newest.
    public func subscriptionCostTrend(
        items: [RecurringItem],
        currency: Currency,
        months: Int = 6,
        from now: Date = Date(),
        calendar cal: Calendar? = nil
    ) -> [SubscriptionTrendPoint] {
        let calendar = cal ?? self.calendar
        let span = Swift.max(1, Swift.min(months, 120))
        // Month that contains `now`, then walk back `span - 1` whole months for the window start.
        guard let thisMonthStart = calendar.dateInterval(of: .month, for: now)?.start,
              let windowStart = calendar.date(byAdding: .month, value: -(span - 1), to: thisMonthStart)
        else { return [] }

        // Only this-currency active debits matter; precompute each one's monthly-equivalent once.
        let scoped: [(item: RecurringItem, monthlyMinor: Int64)] = items.compactMap { item in
            guard item.isActive, item.direction == .debit, item.amount.currency == currency else { return nil }
            let monthly = Self.monthlyEquivalentMinor(of: item)   // single agreed monthly-equivalent (RPT-38)
            guard monthly > 0 else { return nil }
            return (item, monthly)
        }

        var points: [SubscriptionTrendPoint] = []
        var cursor = windowStart
        var guardCount = 0
        while cursor <= thisMonthStart && guardCount < 240 {
            // An item is "active in this month" once it was created on/before the month's end.
            let monthEnd = calendar.date(byAdding: .month, value: 1, to: cursor) ?? cursor
            var totalMinor: Int64 = 0
            var count = 0
            for entry in scoped where entry.item.createdAt < monthEnd {
                totalMinor += entry.monthlyMinor
                count += 1
            }
            points.append(SubscriptionTrendPoint(
                monthStart: cursor, currency: currency, committedMinor: totalMinor, activeCount: count
            ))
            guard let next = calendar.date(byAdding: .month, value: 1, to: cursor), next > cursor else { break }
            cursor = next
            guardCount += 1
        }
        return points
    }

    /// The NF-080 headline: is the user's committed subscription cost creeping up? Wraps
    /// `subscriptionCostTrend` into a single verdict for one currency — baseline (earliest month) vs latest,
    /// with a rising/flat/falling classification (`creepBandTimes100` tolerance, default 5.00%, so flat or
    /// noisy data isn't flagged). `isCreeping == direction == .rising`. Empty when no qualifying subs.
    public func subscriptionCreep(
        items: [RecurringItem],
        currency: Currency,
        months: Int = 6,
        creepBandTimes100: Int = 500,
        from now: Date = Date(),
        calendar cal: Calendar? = nil
    ) -> SubscriptionCreepInsight {
        let points = subscriptionCostTrend(items: items, currency: currency, months: months, from: now, calendar: cal)
        guard let first = points.first, let last = points.last else {
            return SubscriptionCreepInsight(currency: currency, points: [], direction: .flat, startMinor: 0, endMinor: 0)
        }
        let direction = Self.classifyEndpoints(
            startMinor: first.committedMinor, endMinor: last.committedMinor, bandTimes100: creepBandTimes100
        )
        return SubscriptionCreepInsight(
            currency: currency, points: points, direction: direction,
            startMinor: first.committedMinor, endMinor: last.committedMinor
        )
    }

    /// Convenience: run `subscriptionCreep` for every currency present in the active debit recurring set,
    /// returning one insight per currency sorted by currency code (no FX blend — each currency stands
    /// alone, matching the rest of this service).
    public func subscriptionCreepByCurrency(
        items: [RecurringItem],
        months: Int = 6,
        creepBandTimes100: Int = 500,
        from now: Date = Date(),
        calendar cal: Calendar? = nil
    ) -> [SubscriptionCreepInsight] {
        var currencies: [String: Currency] = [:]
        for item in items where item.isActive && item.direction == .debit {
            currencies[item.amount.currency.code] = item.amount.currency
        }
        return currencies.values
            .map { subscriptionCreep(items: items, currency: $0, months: months, creepBandTimes100: creepBandTimes100, from: now, calendar: cal) }
            .filter { !$0.isEmpty }
            .sorted { $0.currency.code < $1.currency.code }
    }

    // MARK: - Shared helpers

    /// Annualized cost of one recurring item, in its own currency (minor units). Frequency multipliers are
    /// the standard count of occurrences per year. Integer math throughout (no float money).
    public static func annualCost(of item: RecurringItem) -> Money {
        let multiplier: Int64
        switch item.frequency {
        case .weekly:    multiplier = 52
        case .biweekly:  multiplier = 26
        case .monthly:   multiplier = 12
        case .quarterly: multiplier = 4
        case .yearly:    multiplier = 1
        }
        // Guard Int64 overflow (mirrors Money's overflow-reporting posture): a pathological/oversized
        // amount ×52 must not silently wrap to a negative annual cost. Clamp at the boundary instead.
        let (product, overflowed) = item.amount.amountMinor.multipliedReportingOverflow(by: multiplier)
        let annualMinor = overflowed
            ? (item.amount.amountMinor < 0 ? Int64.min : Int64.max)
            : product
        return Money(amountMinor: annualMinor, currency: item.amount.currency)
    }

    /// The single agreed monthly-equivalent (minor units) of an item's annualized cost. Ceiling over 12
    /// months so a sinking fund is fully covered (never short on month 12) — and used identically by the
    /// subscription-cost trend so the two "monthly" figures for the same item never disagree (RPT-38).
    static func monthlyEquivalentMinor(of item: RecurringItem) -> Int64 {
        let annual = annualCost(of: item).amountMinor
        guard annual > 0 else { return annual >= 0 ? 0 : (annual + 11) / 12 }
        // Ceiling division for non-negative annual (annual is > 0 here); safe from overflow since
        // annual is at most Int64.max and +11 could overflow only at the clamp boundary — guard it.
        let (bumped, overflowed) = annual.addingReportingOverflow(11)
        return overflowed ? annual / 12 : bumped / 12
    }

    /// Lowercased, whitespace-trimmed, internal-whitespace-collapsed merchant key. Deterministic and
    /// locale-independent so two spellings of the same merchant collide for dedupe/matching. Intentionally
    /// conservative (no fuzzy matching) — false merges are worse than a missed one for money.
    public static func defaultNormalize(_ name: String) -> String {
        let lowered = name.lowercased()
        let parts = lowered.split(whereSeparator: { $0.isWhitespace })
        return parts.joined(separator: " ")
    }

    /// Classify a sequence of period amounts as rising/falling/flat by comparing the mean of the first half
    /// to the mean of the second half, with a percentage tolerance band. Fewer than 2 points → `.flat`.
    static func classifyDirection(_ amounts: [Int64], flatBandTimes100: Int) -> UsageTrendDirection {
        guard amounts.count >= 2 else { return .flat }
        let mid = amounts.count / 2
        // For an odd count, drop the middle pivot so it doesn't bias the first-vs-second-half
        // comparison (RPT-39): [..<mid] vs [mid+1...]. For an even count the halves are equal.
        let secondStart = amounts.count.isMultiple(of: 2) ? mid : mid + 1
        let firstHalf = Array(amounts[..<mid])
        let secondHalf = Array(amounts[secondStart...])
        guard !firstHalf.isEmpty, !secondHalf.isEmpty else { return .flat }
        let firstAvg = firstHalf.reduce(Int64(0), +) / Int64(firstHalf.count)
        let secondAvg = secondHalf.reduce(Int64(0), +) / Int64(secondHalf.count)
        guard firstAvg > 0 else { return secondAvg > 0 ? .rising : .flat }
        let changeTimes100 = ((secondAvg - firstAvg) * 10_000) / firstAvg
        if changeTimes100 > Int64(flatBandTimes100) { return .rising }
        if changeTimes100 < -Int64(flatBandTimes100) { return .falling }
        return .flat
    }

    /// Classify a baseline → latest endpoint pair (NF-080 subscription creep) as rising/falling/flat with a
    /// percentage tolerance band. A zero baseline with a positive end is `.rising` (new spend appeared);
    /// both zero is `.flat`. Integer math (no float money).
    static func classifyEndpoints(startMinor: Int64, endMinor: Int64, bandTimes100: Int) -> UsageTrendDirection {
        guard startMinor > 0 else { return endMinor > 0 ? .rising : .flat }
        let changeTimes100 = ((endMinor - startMinor) * 10_000) / startMinor
        if changeTimes100 > Int64(bandTimes100) { return .rising }
        if changeTimes100 < -Int64(bandTimes100) { return .falling }
        return .flat
    }
}
