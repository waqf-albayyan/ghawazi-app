// Aggregates transactions into time-based report data (weekly/monthly totals, averages, trend).
import Foundation
import os   // C-1: OSAllocatedUnfairLock for the async-safe report-calendar cache

/// The time granularity of a report.
public enum ReportPeriod: String, CaseIterable, Hashable, Sendable, Identifiable {
    case weekly
    case monthly

    public var id: String { rawValue }

    /// The calendar component one bucket spans — also the step used to walk the trend.
    var calendarComponent: Calendar.Component {
        switch self {
        case .weekly:  return .weekOfYear
        case .monthly: return .month
        }
    }
}

/// B3 — coarser time granularities than `ReportPeriod` covers (a quarter or a full calendar year).
///
/// Deliberately kept as a SEPARATE type from `ReportPeriod` rather than two new cases on it:
/// `TimeReport.period` is typed `ReportPeriod`, and `AdvancedChartsView`'s premium trend chart switches
/// exhaustively over exactly its two existing cases (weekly/monthly). Widening `ReportPeriod` itself
/// would force that unrelated file to grow new cases it isn't built to render. `CoarseTimeReport` below
/// is the parallel result type for these two scopes.
public enum CoarseReportPeriod: String, CaseIterable, Hashable, Sendable, Identifiable {
    case quarterly
    case yearly

    public var id: String { rawValue }

    /// Number of calendar months one bucket spans.
    var monthsPerBucket: Int {
        switch self {
        case .quarterly: return 3
        case .yearly:    return 12
        }
    }
}

/// One time bucket in a trend: the period's start and the spend that fell inside it.
public struct ReportBucket: Hashable, Sendable, Identifiable {
    /// Start of the bucket (start of week / first of month), in the report's calendar.
    public let start: Date
    /// Spend (debits) inside this bucket, in the report's currency. Zero for a gap bucket.
    public let total: Money

    public var id: Date { start }

    public init(start: Date, total: Money) {
        self.start = start
        self.total = total
    }
}

/// A computed time-based spending report for **one currency**.
///
/// `buckets` are chronological (oldest → newest) and **contiguous**: gaps between active periods are
/// filled with zero buckets so the trend is honest and the average isn't inflated by skipping quiet
/// periods. `average` is the mean spend per bucket across the covered span.
public struct TimeReport: Hashable, Sendable {
    public let period: ReportPeriod
    public let currency: Currency
    public let buckets: [ReportBucket]
    public let total: Money
    /// Mean spend per **active** bucket — `total` divided by the number of buckets that actually had
    /// spend, NOT by every period in the span (ACC-27). Dividing by the full contiguous span (which
    /// includes zero-filled gap periods) understated typical spend: a user who spent in Jan and Mar but
    /// nothing in Feb would see total/3, implying a steady low monthly burn that never happened. The
    /// average people anchor budgets to should reflect periods they actually spent in; gap periods still
    /// appear in `buckets` for the trend, they just don't dilute this figure.
    public let average: Money

    public var isEmpty: Bool { buckets.isEmpty }

    /// The largest bucket total in minor units, for scaling a trend bar. Zero when empty.
    public var peakMinor: Int64 { buckets.map(\.total.amountMinor).max() ?? 0 }
}

/// B3 — the `TimeReport` counterpart for `CoarseReportPeriod` (quarterly/yearly). Same contiguous,
/// zero-filled, active-average discipline; kept as its own type for the reason documented on
/// `CoarseReportPeriod`.
public struct CoarseTimeReport: Hashable, Sendable {
    public let period: CoarseReportPeriod
    public let currency: Currency
    public let buckets: [ReportBucket]
    public let total: Money
    public let average: Money

    public var isEmpty: Bool { buckets.isEmpty }
    public var peakMinor: Int64 { buckets.map(\.total.amountMinor).max() ?? 0 }
}

/// Spend attributed to a single category (or to "uncategorized"), within one currency.
public struct CategorySpend: Hashable, Sendable, Identifiable {
    /// The category, or `nil` for transactions with no category assigned.
    public let categoryId: UUID?
    /// Total spend (debits) for this category, in the report's currency.
    public let total: Money
    /// Number of debit transactions in this category.
    public let count: Int

    /// Stable identity for `ForEach`: the category's uuid, or a fixed token for the uncategorized row.
    public var id: String { categoryId?.uuidString ?? "uncategorized" }
    public var isUncategorized: Bool { categoryId == nil }

    public init(categoryId: UUID?, total: Money, count: Int) {
        self.categoryId = categoryId
        self.total = total
        self.count = count
    }
}

/// B5 — spend attributed to a single account, within one currency. Mirrors `CategorySpend`.
///
/// `accountId` is `nil` for a collapsed "unassigned" bucket — a transaction whose `accountId` isn't in
/// the caller's `knownAccountIds` (a deleted account, or the ingestion fallback's placeholder id) —
/// rather than one unreadable row per orphaned id.
public struct AccountSpend: Hashable, Sendable, Identifiable {
    public let accountId: UUID?
    /// Total spend (debits) for this account, in the report's currency.
    public let total: Money
    /// Number of debit transactions on this account.
    public let count: Int

    /// Stable identity for `ForEach`: the account's uuid, or a fixed token for the unassigned row.
    public var id: String { accountId?.uuidString ?? "unassigned" }
    public var isUnassigned: Bool { accountId == nil }

    public init(accountId: UUID?, total: Money, count: Int) {
        self.accountId = accountId
        self.total = total
        self.count = count
    }
}

/// Buckets transactions into time periods and summarizes spend. Stateless and pure — the caller
/// passes the data, the service does the arithmetic — so it is trivially testable and reusable on
/// Android. Mirrors `BalanceService`'s currency discipline: one currency per report, never any
/// implicit FX. "Spend" means debits only; credits are income and excluded.
public struct ReportingService: Sendable {

    public init() {}

    /// The zone reporting anchors to when the user has expressed no preference. Oman is UTC+4 with no
    /// DST, which is why it was the original hardcoded value and why it remains the default.
    public static let defaultReportTimeZoneIdentifier = "Asia/Muscat"

    /// `UserDefaults` key for the report timezone (C-1). Absent ⇒ `defaultReportTimeZoneIdentifier`, so
    /// every existing install keeps byte-identical bucketing until someone deliberately changes it.
    public static let reportTimeZoneDefaultsKey = "ghawazi.reportTimeZone"

    /// A short, curated pick-list for the settings picker. Deliberately NOT
    /// `TimeZone.knownTimeZoneIdentifiers` (~400 entries): this is a calm settings surface, and the
    /// realistic need is "I live in a different Gulf/MENA country than Oman". A stored identifier outside
    /// this list is still honoured by `reportCalendar`, so the list can grow without a migration.
    public static let selectableReportTimeZoneIdentifiers = [
        "Asia/Muscat", "Asia/Dubai", "Asia/Riyadh", "Asia/Qatar", "Asia/Bahrain", "Asia/Kuwait",
        "Asia/Baghdad", "Asia/Amman", "Asia/Beirut", "Africa/Cairo", "Africa/Casablanca", "Europe/London",
    ]

    /// The identifier reporting is currently anchored to. Falls back to the default when the stored
    /// value is absent or names a zone this OS does not know (a hand-edited plist, or a zone retired by
    /// a future tzdata update) — an unknown zone must never silently become GMT.
    public nonisolated static func reportTimeZoneIdentifier(defaults: UserDefaults = .standard) -> String {
        guard let stored = defaults.string(forKey: reportTimeZoneDefaultsKey),
              TimeZone(identifier: stored) != nil else {
            return defaultReportTimeZoneIdentifier
        }
        return stored
    }

    /// The one calendar all report/insight bucketing should agree on (ACC-22).
    ///
    /// Bucketing with `Calendar.current` means a late-night/early-morning transaction near a month or
    /// week boundary falls into a different bucket when the device is set to (or travels to) another
    /// zone than the bank-local time the message stated — silently shifting "this month" totals,
    /// month-over-month %, and weekly trend edges. Money is finance-grade integers; the date dimension
    /// must be pinned too. So it stays PINNED — the fix for C-1 is not to un-pin it, but to let the user
    /// choose *which* zone it is pinned to.
    ///
    /// C-1 (audit 2026-08-05): this was a `static let` hardcoded to Asia/Muscat, correct for the launch
    /// market and quietly wrong everywhere else — for a user in Casablanca (UTC+1) a 9pm purchase landed
    /// on tomorrow, with nothing on screen saying a zone was being applied. It now resolves from the
    /// user's preference, defaulting to Asia/Muscat so existing installs are unchanged. Bucketing is
    /// computed at read time, so changing the preference re-buckets all history consistently rather than
    /// leaving a seam between old and new rows.
    ///
    /// Still a `firstWeekday = 7` (Saturday) Gregorian calendar in every zone: the Gulf week convention
    /// is a separate concern from the zone, and `FeatureFlags.weekendDays` is the knob for that.
    public static var reportCalendar: Calendar {
        calendar(forTimeZone: reportTimeZoneIdentifier())
    }

    /// Build (or reuse) the pinned calendar for one zone identifier.
    ///
    /// Cached because `reportCalendar` is a DEFAULT ARGUMENT on `report`/`bucketStart`/`categoryBreakdown`
    /// and friends, so it is evaluated once per call — including inside per-transaction loops. Rebuilding
    /// a `Calendar` and re-parsing a `TimeZone` there would turn a former `static let` read into real work
    /// on the hot analytic path. The cache holds one entry (the zone changes at most when a user opens
    /// Settings) and uses `OSAllocatedUnfairLock` rather than `NSLock` because these accessors run inside
    /// `Task.detached` analytic work — `NSLock.lock()` is unavailable from async contexts and is exactly
    /// the pattern P-5 flags 44 times elsewhere.
    static func calendar(forTimeZone identifier: String) -> Calendar {
        if let cached = calendarCache.withLock({ $0 }), cached.timeZone.identifier == identifier {
            return cached
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier)
            ?? TimeZone(identifier: defaultReportTimeZoneIdentifier)
            ?? .gmt
        calendar.firstWeekday = 7   // Saturday (Gulf convention)
        calendarCache.withLock { [calendar] in $0 = calendar }
        return calendar
    }

    private static let calendarCache = OSAllocatedUnfairLock<Calendar?>(initialState: nil)

    /// This describes analytics only. Balance replay always uses the signed booked
    /// movement, even for internal pairs and rows the user hid from reports.
    enum Movement: Equatable, Sendable {
        case spend, income, refund, transfer, excluded, unresolved

        var contributesToFlow: Bool { self == .spend || self == .income || self == .refund }
    }

    static let canonicalTransfers = Set(SampleData.categories.filter { $0.direction == .transfer }.map(\.id))

    static func isTransfer(_ tx: Transaction, _ transferCategoryIds: Set<UUID>) -> Bool {
        if tx.linkedTransferId != nil || tx.direction == .transfer { return true }
        guard let id = tx.categoryId else { return false }
        return canonicalTransfers.contains(id) || transferCategoryIds.contains(id)
    }

    static func movement(_ tx: Transaction, transferCategoryIds: Set<UUID> = [],
                         accountCurrencies: [UUID: Currency] = [:]) -> Movement {
        guard tx.status.affectsBalance else { return .excluded }
        if let booked = accountCurrencies[tx.accountId], booked != tx.amount.currency { return .unresolved }
        if isTransfer(tx, transferCategoryIds) { return .transfer }
        guard !tx.excludedFromReports else { return .excluded }
        if tx.status == .reversed { return .refund }
        if tx.direction == .debit { return .spend }
        return ReportingService().classifyIncome(tx) == .refund ? .refund : .income
    }

    /// A time-based spending report for `currency` and `period`.
    ///
    /// Only debit transactions in `currency` participate. The trend spans from the earliest to the
    /// latest active bucket, contiguous with zero-filled gaps; an empty input yields an empty report
    /// (zero total/average).
    public func report(
        period: ReportPeriod,
        currency: Currency,
        transactions: [Transaction],
        calendar: Calendar = ReportingService.reportCalendar,
        transferCategoryIds: Set<UUID> = []
    ) -> TimeReport {
        // F4: transfer-category debits (ATM withdrawals, CDM deposits, account-to-account moves) are not
        // spending, so they never enter the spend report. The frozen transfer categories apply even without a supplied set.
        // Reports feeds this newest first. Resolve one Foundation interval per
        // run of dates in the same bucket, without requiring sorted input or
        // treating an exact end boundary as part of the preceding bucket.
        var interval: DateInterval?
        var minorByStart: [Date: Int64] = [:]
        for tx in transactions where tx.amount.currency == currency
            && Self.movement(tx, transferCategoryIds: transferCategoryIds) == .spend {
            let start: Date
            if let interval, tx.date >= interval.start, tx.date < interval.end {
                start = interval.start
            } else {
                interval = calendar.dateInterval(of: period.calendarComponent, for: tx.date)
                start = interval?.start ?? tx.date
            }
            minorByStart[start] = Self.saturatingAdd(minorByStart[start] ?? 0, tx.amount.amountMinor)
        }

        guard let earliest = minorByStart.keys.min(), let latest = minorByStart.keys.max() else {
            return TimeReport(
                period: period,
                currency: currency,
                buckets: [],
                total: .zero(in: currency),
                average: .zero(in: currency)
            )
        }

        var buckets: [ReportBucket] = []
        var cursor = earliest
        // Walk one period at a time so internal gaps appear as explicit zero buckets.
        while cursor <= latest && buckets.count < 1200 {
            let minor = minorByStart[cursor] ?? 0
            buckets.append(ReportBucket(start: cursor, total: Money(amountMinor: minor, currency: currency)))
            // RPT-01/RPT-02: advance by adding one period, then re-normalize onto the actual bucket-interval
            // start so the cursor always sits on the same grid `bucketStart` keys by. Adding `.weekOfYear`
            // near the 52/53→1 year-boundary reset can otherwise drift off the week grid, duplicating or
            // skipping a bucket. `next > cursor` guards against a degenerate calendar returning a
            // non-advancing date (a hard hang) — matching `BillIntelligenceService`.
            guard let stepped = calendar.date(byAdding: period.calendarComponent, value: 1, to: cursor) else { break }
            let next = bucketStart(for: stepped, period: period, calendar: calendar)
            guard next > cursor else { break }
            cursor = next
        }

        // Retain every active date even if an anomalous date would force
        // thousands of empty bars or the calendar stopped advancing.
        if buckets.last?.start != latest {
            buckets = Self.activeBuckets(minorByStart, currency: currency)
        }
        let totalMinor = Self.saturatingSum(buckets.map(\.total.amountMinor))
        // ACC-27: average over ACTIVE (non-zero) buckets, not every period in the span, so zero-filled
        // gap periods don't dilute the headline figure. `activeBuckets` ≥ 1 because we reached here only
        // when at least one bucket had spend.
        let activeBuckets = max(1, buckets.filter { $0.total.amountMinor > 0 }.count)
        let averageMinor = totalMinor / Int64(activeBuckets)

        return TimeReport(
            period: period,
            currency: currency,
            buckets: buckets,
            total: Money(amountMinor: totalMinor, currency: currency),
            average: Money(amountMinor: averageMinor, currency: currency)
        )
    }

    /// B3 — a quarterly or yearly spend report (see `CoarseReportPeriod`). Overloads `report(period:...)`
    /// on the parameter type, so callers that already have a `CoarseReportPeriod` in hand read the same
    /// as the weekly/monthly call. Mirrors `report(period: ReportPeriod, ...)`'s bucketing discipline
    /// exactly (debits only, contiguous zero-filled buckets, ACC-27 active-bucket average) but groups by
    /// `monthsPerBucket` calendar months instead of a `Calendar.Component`, since Foundation's `Calendar`
    /// has no native quarter unit.
    public func report(
        period: CoarseReportPeriod,
        currency: Currency,
        transactions: [Transaction],
        calendar: Calendar = ReportingService.reportCalendar,
        transferCategoryIds: Set<UUID> = []
    ) -> CoarseTimeReport {
        let spend = transactions.filter {
            Self.movement($0, transferCategoryIds: transferCategoryIds) == .spend && $0.amount.currency == currency
        }

        // The start of the bucket containing `date`: month 1 for yearly; for quarterly, the calendar
        // quarter's first month (Jan/Apr/Jul/Oct), independent of any Hijri display preference — bucket
        // boundaries stay Gregorian (ACC-22), only the rendered label may switch calendar systems.
        func bucketStart(for date: Date) -> Date {
            let comps = calendar.dateComponents([.year, .month], from: date)
            guard let year = comps.year, let month = comps.month else { return calendar.startOfDay(for: date) }
            let bucketMonth = period == .yearly ? 1 : ((month - 1) / 3) * 3 + 1
            var start = DateComponents()
            start.year = year
            start.month = bucketMonth
            start.day = 1
            return calendar.date(from: start) ?? calendar.startOfDay(for: date)
        }

        var minorByStart: [Date: Int64] = [:]
        for tx in spend {
            let start = bucketStart(for: tx.date)
            minorByStart[start] = Self.saturatingAdd(minorByStart[start] ?? 0, tx.amount.amountMinor)
        }

        guard let earliest = minorByStart.keys.min(), let latest = minorByStart.keys.max() else {
            return CoarseTimeReport(
                period: period, currency: currency, buckets: [],
                total: .zero(in: currency), average: .zero(in: currency)
            )
        }

        var buckets: [ReportBucket] = []
        var cursor = earliest
        while cursor <= latest && buckets.count < 1200 {
            let minor = minorByStart[cursor] ?? 0
            buckets.append(ReportBucket(start: cursor, total: Money(amountMinor: minor, currency: currency)))
            guard let stepped = calendar.date(byAdding: .month, value: period.monthsPerBucket, to: cursor) else { break }
            let next = bucketStart(for: stepped)
            guard next > cursor else { break }
            cursor = next
        }

        // Retain every active date even if an anomalous date would force
        // thousands of empty bars or the calendar stopped advancing.
        if buckets.last?.start != latest {
            buckets = Self.activeBuckets(minorByStart, currency: currency)
        }
        let totalMinor = Self.saturatingSum(buckets.map(\.total.amountMinor))
        let activeBuckets = max(1, buckets.filter { $0.total.amountMinor > 0 }.count)
        return CoarseTimeReport(
            period: period, currency: currency, buckets: buckets,
            total: Money(amountMinor: totalMinor, currency: currency),
            average: Money(amountMinor: totalMinor / Int64(activeBuckets), currency: currency)
        )
    }

    /// Spend grouped by category, for `currency`, largest first.
    ///
    /// Only debit transactions in `currency` participate; transactions with no category fall into a
    /// single `nil`-id "uncategorized" entry. Ordered by total descending with a deterministic
    /// id tie-break (so the uncategorized entry, and equal totals, sort stably). The first entry's
    /// total is therefore the peak, which the UI uses to scale bars.
    ///
    /// Pass `in` to scope the breakdown to a date span (ACC-28 / PERF-32): the Reports screen should
    /// pass the same `[earliest bucket, latest bucket]` span the trend covers so the category column
    /// reconciles with the period-scoped "Total spent" (an all-time breakdown beside a weekly trend is a
    /// coherence trap users read as a bug). Omit it (`nil`) to keep the all-time behavior. Narrowing the
    /// span also lets the caller feed a smaller, pre-bounded set so the aggregation runs over the
    /// relevant window rather than every transaction ever recorded.
    public func categoryBreakdown(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil,
        transferCategoryIds: Set<UUID> = []
    ) -> [CategorySpend] {
        // F4: exclude transfer-category debits — a category breakdown of "spending" should not list ATM/
        // CDM/transfer moves. The frozen transfer categories apply even without a supplied set.
        let spend = transactions.filter { tx in
            Self.movement(tx, transferCategoryIds: transferCategoryIds) == .spend && tx.amount.currency == currency
                && (dateRange.map { $0.contains(tx.date) } ?? true)
        }

        var minorById: [UUID?: Int64] = [:]
        var countById: [UUID?: Int] = [:]
        // PERF-313: pre-size the accumulators for the worst case (every debit a distinct category) so the
        // aggregation loop doesn't rehash as it grows.
        minorById.reserveCapacity(spend.count)
        countById.reserveCapacity(spend.count)
        for tx in spend {
            minorById[tx.categoryId] = Self.saturatingAdd(minorById[tx.categoryId] ?? 0, tx.amount.amountMinor)
            countById[tx.categoryId, default: 0] += 1
        }

        return minorById
            .map { id, minor in
                CategorySpend(categoryId: id, total: Money(amountMinor: minor, currency: currency), count: countById[id] ?? 0)
            }
            .sorted {
                // RPT-03: total descending, then an EXPLICIT tie-break that sorts the uncategorized bucket
                // LAST. Comparing on `id` alone let "uncategorized" (lowercase 'u', 0x75) outrank hex-UUID
                // ids on equal totals, silently surfacing it above named categories. Named rows lead; equal
                // totals among named rows fall back to their id for stability.
                if $0.total.amountMinor != $1.total.amountMinor {
                    return $0.total.amountMinor > $1.total.amountMinor
                }
                if $0.isUncategorized != $1.isUncategorized {
                    return !$0.isUncategorized
                }
                return $0.id < $1.id
            }
    }

    // MARK: - B5 Account breakdown

    /// Spend grouped by account, for `currency`, largest first (B5 — "where does this card's money
    /// go"). Mirrors `categoryBreakdown` exactly: only debit transactions in `currency` participate,
    /// transfer-category debits are excluded the same way (F4), and `in dateRange:` scopes the window
    /// identically. Pass `nil` to keep the all-time behavior, matching `categoryBreakdown`.
    ///
    /// A transaction's `accountId` collapses into the single `nil` "unassigned" row when it isn't
    /// present in `knownAccountIds` — the caller's set of account ids that actually resolve to a
    /// displayable account — mirroring how `categoryBreakdown` collapses a missing category into one
    /// uncategorized row rather than showing one row per stray id. An empty `knownAccountIds` (the
    /// default) treats every transaction as unassigned, since there is then nothing to distinguish a
    /// real account from an orphaned reference.
    public func accountBreakdown(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil,
        transferCategoryIds: Set<UUID> = [],
        knownAccountIds: Set<UUID> = []
    ) -> [AccountSpend] {
        let spend = transactions.filter { tx in
            Self.movement(tx, transferCategoryIds: transferCategoryIds) == .spend && tx.amount.currency == currency
                && (dateRange.map { $0.contains(tx.date) } ?? true)
        }

        var minorById: [UUID?: Int64] = [:]
        var countById: [UUID?: Int] = [:]
        minorById.reserveCapacity(spend.count)
        countById.reserveCapacity(spend.count)
        for tx in spend {
            let id: UUID? = knownAccountIds.contains(tx.accountId) ? tx.accountId : nil
            minorById[id] = Self.saturatingAdd(minorById[id] ?? 0, tx.amount.amountMinor)
            countById[id, default: 0] += 1
        }

        return minorById
            .map { id, minor in
                AccountSpend(accountId: id, total: Money(amountMinor: minor, currency: currency), count: countById[id] ?? 0)
            }
            .sorted {
                // Same tie-break discipline as categoryBreakdown: total descending, unassigned last,
                // then id ascending for stability.
                if $0.total.amountMinor != $1.total.amountMinor {
                    return $0.total.amountMinor > $1.total.amountMinor
                }
                if $0.isUnassigned != $1.isUnassigned {
                    return !$0.isUnassigned
                }
                return $0.id < $1.id
            }
    }

    /// The single largest debit in `currency` (the "largest purchase" insight), with a **deterministic
    /// tie-break** (ACC-30) so the result is stable across recomputes for identical data.
    ///
    /// `max(by:)` on amount alone returns an unspecified element when two debits share the largest
    /// amount (common: two equal transfers), so the merchant shown could flip between loads with no
    /// underlying change. We break ties by newest `date`, then `createdAt`, then transaction `id` —
    /// mirroring the id tie-break `categoryBreakdown` uses — so the "fact" never silently changes.
    /// Returns `nil` when there are no debits in `currency`.
    public func largestDebit(currency: Currency, transactions: [Transaction], transferCategoryIds: Set<UUID> = []) -> Transaction? {
        transactions
            // F4: a "largest purchase" must exclude transfer-category debits (an ATM withdrawal isn't a
            // purchase) and anything opted out of reports. The frozen transfer categories apply even without a supplied set.
            .filter { Self.movement($0, transferCategoryIds: transferCategoryIds) == .spend && $0.amount.currency == currency }
            .max { lhs, rhs in
                if lhs.amount.amountMinor != rhs.amount.amountMinor {
                    return lhs.amount.amountMinor < rhs.amount.amountMinor
                }
                if lhs.date != rhs.date { return lhs.date < rhs.date }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    /// Distinct currencies that appear on debit transactions, sorted by code. Lets the UI offer a
    /// currency switch only when spending spans more than one (no implicit FX means one report each).
    public func spendingCurrencies(in transactions: [Transaction]) -> [Currency] {
        var seen = Set<String>()
        var result: [Currency] = []
        for tx in transactions where Self.movement(tx) == .spend {
            let currency = tx.amount.currency
            if seen.insert(currency.code).inserted { result.append(currency) }
        }
        return result.sorted { $0.code < $1.code }
    }

    /// J2-01 — the currency a headline metric/insight/projection should compute in, when only ONE
    /// currency can be shown. `spendingCurrencies` sorts alphabetically, which several call sites
    /// wrongly treated as "OMR-first": a single 20 AED debit made `.first` return AED and every key
    /// metric compute in AED while real OMR spending vanished. This instead ranks currencies by actual
    /// debit VOLUME, so one small foreign transaction can never outrank the currency the user actually
    /// spends in.
    ///
    /// Volume is summed over the trailing 90 days (relative to now) so the figure reflects *recent*
    /// spending habits; if that window has no qualifying debits at all we fall back to all-time volume
    /// (a fresh account with only older history still gets a sensible answer instead of `nil`).
    /// Excludes `excludedFromReports`, `.declined`, and transfer-category debits — the same "spend" rule
    /// `report`/`categoryBreakdown` use.
    ///
    /// Ties (equal volume) are broken deterministically: the user's home currency
    /// (`HomeCurrency.current()`) wins first, then OMR, then the lowest currency code — so the result
    /// never flip-flops across recomputes for identical data.
    public func dominantSpendingCurrency(in transactions: [Transaction], transferCategoryIds: Set<UUID> = []) -> Currency? {
        let spend = transactions.filter {
            Self.movement($0, transferCategoryIds: transferCategoryIds) == .spend
        }
        guard !spend.isEmpty else { return nil }

        func volumesByCode(_ txs: [Transaction]) -> (minor: [String: Int64], currency: [String: Currency]) {
            var minorByCode: [String: Int64] = [:]
            var currencyByCode: [String: Currency] = [:]
            for tx in txs {
                let code = tx.amount.currency.code
                minorByCode[code] = Self.saturatingAdd(minorByCode[code] ?? 0, tx.amount.amountMinor)
                currencyByCode[code] = tx.amount.currency
            }
            return (minorByCode, currencyByCode)
        }

        let windowStart = Date().addingTimeInterval(-90 * 24 * 60 * 60)
        let recent = spend.filter { $0.date >= windowStart }
        var (minorByCode, currencyByCode) = volumesByCode(recent)
        if minorByCode.isEmpty {
            // The trailing-90-day window had no qualifying debits at all — fall back to all-time volume
            // rather than returning nil (a fresh account whose only history is older still resolves).
            (minorByCode, currencyByCode) = volumesByCode(spend)
        }
        guard !minorByCode.isEmpty else { return nil }

        let peakVolume = minorByCode.values.max() ?? 0
        let winners = minorByCode.keys.filter { minorByCode[$0] == peakVolume }
        guard winners.count > 1 else { return currencyByCode[winners[0]] }

        // Deterministic tie-break: home currency, then OMR, then lowest code.
        let home = HomeCurrency.current()
        if winners.contains(home.code) { return currencyByCode[home.code] }
        if winners.contains("OMR") { return currencyByCode["OMR"] }
        return currencyByCode[winners.sorted().first!]
    }

    // MARK: - FB2-43 Weekend vs weekday split

    /// Spend split into weekend vs weekday, for one currency. `weekendDays` are Calendar weekday numbers
    /// (1=Sun … 7=Sat); the Gulf default is Friday(6)+Saturday(7) but the user can change it. Daily
    /// averages divide by the number of DISTINCT days that had spend in each class, so "per weekend day"
    /// vs "per weekday" is a fair comparison regardless of how many of each fall in the span.
    public struct WeekendSplit: Hashable, Sendable {
        public let currency: Currency
        public let weekendTotal: Money
        public let weekendCount: Int
        public let weekendActiveDays: Int
        public let weekdayTotal: Money
        public let weekdayCount: Int
        public let weekdayActiveDays: Int

        public var weekendDailyAverage: Money {
            Money(amountMinor: weekendActiveDays == 0 ? 0 : weekendTotal.amountMinor / Int64(weekendActiveDays), currency: currency)
        }
        public var weekdayDailyAverage: Money {
            Money(amountMinor: weekdayActiveDays == 0 ? 0 : weekdayTotal.amountMinor / Int64(weekdayActiveDays), currency: currency)
        }
        public var isEmpty: Bool { weekendCount == 0 && weekdayCount == 0 }
    }

    /// J3-04 — `transferCategoryIds` excludes transfer-category debits (ATM/CDM/account moves are not
    /// spending, matching every other spend aggregation in this file); `in dateRange:` optionally scopes
    /// the split to the same span the caller's trend covers (e.g. the visible report's bucket span) so
    /// the weekend/weekday split reconciles with what's on screen instead of always being all-time.
    /// `nil` (the default) keeps the prior all-time behavior.
    public func weekendWeekdaySplit(
        currency: Currency,
        transactions: [Transaction],
        weekendDays: Set<Int>,
        calendar: Calendar = ReportingService.reportCalendar,
        in dateRange: ClosedRange<Date>? = nil,
        transferCategoryIds: Set<UUID> = []
    ) -> WeekendSplit {
        let spend = transactions.filter { tx in
            Self.movement(tx, transferCategoryIds: transferCategoryIds) == .spend && tx.amount.currency == currency
                && (dateRange.map { $0.contains(tx.date) } ?? true)
        }
        var weMinor: Int64 = 0, wdMinor: Int64 = 0
        var weCount = 0, wdCount = 0
        var weDays = Set<Date>(), wdDays = Set<Date>()
        for tx in spend {
            let weekday = calendar.component(.weekday, from: tx.date)
            let day = calendar.startOfDay(for: tx.date)
            if weekendDays.contains(weekday) {
                weMinor = Self.saturatingAdd(weMinor, tx.amount.amountMinor); weCount += 1; weDays.insert(day)
            } else {
                wdMinor = Self.saturatingAdd(wdMinor, tx.amount.amountMinor); wdCount += 1; wdDays.insert(day)
            }
        }
        return WeekendSplit(
            currency: currency,
            weekendTotal: Money(amountMinor: weMinor, currency: currency), weekendCount: weCount, weekendActiveDays: weDays.count,
            weekdayTotal: Money(amountMinor: wdMinor, currency: currency), weekdayCount: wdCount, weekdayActiveDays: wdDays.count
        )
    }

    // MARK: - FB2-41 Pay-cycle bucketing (optional)

    /// The start of the salary cycle containing `date`, given a payday day-of-month (1…31): the most
    /// recent payday on or before `date`. If `date`'s day-of-month is on/after the (month-clamped) payday,
    /// the cycle began this month; otherwise it began on the previous month's payday.
    ///
    /// S9: days 29–31 (and "last day", i.e. 31) are honoured by clamping the requested day to the actual
    /// length of each candidate month — so a payday of 31 lands on Feb-28/29, Apr-30, etc., and behaviour
    /// for any payday ≤ 28 is byte-identical to before (every month has ≥ 28 days).
    public func payCycleStart(for date: Date, payday: Int, calendar: Calendar = ReportingService.reportCalendar) -> Date {
        let requested = min(max(payday, 1), 31)
        let comps = calendar.dateComponents([.year, .month, .day], from: date)

        // The requested payday clamped to a specific month's length (e.g. 31 → 28 in a non-leap February).
        func paydayDate(year: Int?, month: Int?) -> Date? {
            var first = DateComponents()
            first.year = year
            first.month = month
            first.day = 1
            guard let firstOfMonth = calendar.date(from: first),
                  let range = calendar.range(of: .day, in: .month, for: firstOfMonth) else { return nil }
            var anchor = first
            anchor.day = min(requested, range.count)
            return calendar.date(from: anchor)
        }

        let thisMonthPayday = paydayDate(year: comps.year, month: comps.month) ?? calendar.startOfDay(for: date)
        let thisMonthDay = calendar.component(.day, from: thisMonthPayday)
        if (comps.day ?? thisMonthDay) >= thisMonthDay {
            return calendar.startOfDay(for: thisMonthPayday)
        }
        let prevMonthDate = calendar.date(byAdding: .month, value: -1, to: thisMonthPayday) ?? thisMonthPayday
        let prevComps = calendar.dateComponents([.year, .month], from: prevMonthDate)
        let prev = paydayDate(year: prevComps.year, month: prevComps.month) ?? prevMonthDate
        return calendar.startOfDay(for: prev)
    }

    /// A trend bucketed by SALARY CYCLE (payday→next payday) instead of the calendar month. Same
    /// contiguous/zero-filled/active-average discipline as `report`. Returns an empty report with no spend.
    public func payCycleReport(
        payday: Int,
        currency: Currency,
        transactions: [Transaction],
        calendar: Calendar = ReportingService.reportCalendar,
        transferCategoryIds: Set<UUID> = []
    ) -> TimeReport {
        // RPT-04: mirror `report`/`categoryBreakdown` — transfer-category debits (ATM/CDM/account moves)
        // and report-excluded rows are not spend, so they must not inflate pay-cycle buckets. Default
        // empty set preserves prior behavior for callers that don't pass a transfer set.
        let spend = transactions.filter { Self.movement($0, transferCategoryIds: transferCategoryIds) == .spend && $0.amount.currency == currency }
        var minorByStart: [Date: Int64] = [:]
        for tx in spend {
            let start = payCycleStart(for: tx.date, payday: payday, calendar: calendar)
            minorByStart[start] = Self.saturatingAdd(minorByStart[start] ?? 0, tx.amount.amountMinor)
        }
        guard let earliest = minorByStart.keys.min(), let latest = minorByStart.keys.max() else {
            return TimeReport(period: .monthly, currency: currency, buckets: [],
                              total: .zero(in: currency), average: .zero(in: currency))
        }
        var buckets: [ReportBucket] = []
        var cursor = earliest
        while cursor <= latest && buckets.count < 1200 {
            let minor = minorByStart[cursor] ?? 0
            buckets.append(ReportBucket(start: cursor, total: Money(amountMinor: minor, currency: currency)))
            // bug-62: re-clamp the payday for the following month rather than blindly adding one calendar
            // month. Adding a month to a clamped payday (Feb 28 for payday 31) yields Mar 28 — before the
            // real Mar 31 payday — so that month's key is missed and its spend dropped from the total. Anchor
            // on the LAST day of the next calendar month (guaranteed on/after that month's clamped payday),
            // then re-derive the month-length-clamped payday via payCycleStart, which lands on Mar 31 exactly.
            guard let nextMonth = calendar.date(byAdding: .month, value: 1, to: cursor),
                  let nextMonthRange = calendar.range(of: .day, in: .month, for: nextMonth)
            else { break }
            var lastComps = calendar.dateComponents([.year, .month], from: nextMonth)
            lastComps.day = nextMonthRange.count
            guard let nextMonthLast = calendar.date(from: lastComps) else { break }
            let next = payCycleStart(for: nextMonthLast, payday: payday, calendar: calendar)
            guard next > cursor else { break }
            cursor = next
        }
        // Retain every active date even if an anomalous date would force
        // thousands of empty bars or the calendar stopped advancing.
        if buckets.last?.start != latest {
            buckets = Self.activeBuckets(minorByStart, currency: currency)
        }
        let totalMinor = Self.saturatingSum(buckets.map(\.total.amountMinor))
        let activeBuckets = max(1, buckets.filter { $0.total.amountMinor > 0 }.count)
        return TimeReport(
            period: .monthly, currency: currency, buckets: buckets,
            total: Money(amountMinor: totalMinor, currency: currency),
            average: Money(amountMinor: totalMinor / Int64(activeBuckets), currency: currency)
        )
    }

    // MARK: - NF-070 Income-source breakdown report

    /// A coarse, **deterministic** classification of where income (a credit) came from. Mirrors the
    /// category report but for the income side, where users have no per-credit category — the source is
    /// derived from signals the app already holds, never AI. Order is the display/tie-break order.
    public enum IncomeSource: Int, CaseIterable, Hashable, Sendable, Identifiable {
        /// Recurring employment pay — a non-business credit whose merchant/note reads as salary/payroll.
        case salary
        /// Business / freelance income — any credit flagged `isBusiness` (task 121 scope).
        case freelance
        /// Money coming back (refund / reversal / cashback) — a non-business credit that reads as such.
        case refund
        /// Everything else: transfers in, gifts, interest, unclassifiable credits.
        case other

        public var id: Int { rawValue }

        /// A stable localization key for the row label (missing key renders the key — no compile break).
        public var labelKey: String {
            switch self {
            case .salary:    return "income.source.salary"
            case .freelance: return "income.source.freelance"
            case .refund:    return "income.source.refund"
            case .other:     return "income.source.other"
            }
        }
    }

    /// Income attributed to a single `IncomeSource`, within one currency. Mirrors `CategorySpend`.
    public struct IncomeSourceSpend: Hashable, Sendable, Identifiable {
        public let source: IncomeSource
        /// Total income (credits) classified to this source, in the report's currency.
        public let total: Money
        /// Number of credit transactions classified to this source.
        public let count: Int
        /// Contiguous monthly trend (oldest → newest, zero-filled gaps) for this source — the MoM view.
        public let monthlyTrend: [ReportBucket]

        public var id: Int { source.rawValue }

        public init(source: IncomeSource, total: Money, count: Int, monthlyTrend: [ReportBucket]) {
            self.source = source
            self.total = total
            self.count = count
            self.monthlyTrend = monthlyTrend
        }

        /// This source's share of the report total, 0…1; `nil` when the report total is zero.
        public func share(of reportTotalMinor: Int64) -> Double? {
            reportTotalMinor > 0 ? Double(total.amountMinor) / Double(reportTotalMinor) : nil
        }
    }

    /// Income (credits) grouped by deterministic `IncomeSource`, for `currency`, largest first.
    ///
    /// Mirrors `categoryBreakdown` on the income side (NF-070): only credit transactions in `currency`
    /// participate, optionally scoped to `dateRange`. Each source carries a contiguous zero-filled
    /// monthly trend so the UI can draw a MoM sparkline per source. Classification is deterministic
    /// (`classifyIncome`) — never AI — so the breakdown is stable and offline. Sources with no income in
    /// the window are omitted; the result is sorted by total descending with a stable source-order
    /// tie-break.
    public func incomeSourceBreakdown(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [IncomeSourceSpend] {
        let income = transactions.filter { tx in
            tx.direction == .credit && Self.movement(tx).contributesToFlow && tx.amount.currency == currency
                && (dateRange.map { $0.contains(tx.date) } ?? true)
        }
        guard !income.isEmpty else { return [] }

        var minorBySource: [IncomeSource: Int64] = [:]
        var countBySource: [IncomeSource: Int] = [:]
        var monthMinorBySource: [IncomeSource: [Date: Int64]] = [:]
        for tx in income {
            let source = classifyIncome(tx)
            minorBySource[source] = Self.saturatingAdd(minorBySource[source] ?? 0, tx.amount.amountMinor)
            countBySource[source, default: 0] += 1
            let monthStart = calendar.dateInterval(of: .month, for: tx.date)?.start ?? tx.date
            monthMinorBySource[source, default: [:]][monthStart] = Self.saturatingAdd(monthMinorBySource[source]?[monthStart] ?? 0, tx.amount.amountMinor)
        }

        return minorBySource
            .map { source, minor in
                IncomeSourceSpend(
                    source: source,
                    total: Money(amountMinor: minor, currency: currency),
                    count: countBySource[source] ?? 0,
                    monthlyTrend: contiguousMonthlyTrend(monthMinorBySource[source] ?? [:], currency: currency, calendar: calendar)
                )
            }
            .sorted {
                $0.total.amountMinor != $1.total.amountMinor
                    ? $0.total.amountMinor > $1.total.amountMinor
                    : $0.source.rawValue < $1.source.rawValue
            }
    }

    /// Distinct currencies that appear on income (credits), sorted by code — lets the UI offer a currency
    /// switch only when income spans more than one (no implicit FX, one report per currency).
    public func incomeCurrencies(in transactions: [Transaction]) -> [Currency] {
        var seen = Set<String>()
        var result: [Currency] = []
        for tx in transactions where tx.direction == .credit && Self.movement(tx).contributesToFlow {
            let currency = tx.amount.currency
            if seen.insert(currency.code).inserted { result.append(currency) }
        }
        return result.sorted { $0.code < $1.code }
    }

    /// Deterministically classify one credit into an `IncomeSource`. `isBusiness` wins (it's an explicit
    /// user flag); otherwise a keyword scan of the merchant name + note picks salary vs refund, defaulting
    /// to `.other`. Case/locale-insensitive on lowercased text; English + Arabic keywords so mixed-input
    /// messages classify too. No network, no AI — same discipline as the rest of the file.
    public func classifyIncome(_ tx: Transaction) -> IncomeSource {
        guard tx.direction == .credit else { return .other }
        if tx.status == .reversed { return .refund }
        if tx.isBusiness { return .freelance }
        let haystack = [(tx.merchantName ?? ""), (tx.note ?? "")]
            .joined(separator: " ")
            .lowercased()
        guard !haystack.trimmingCharacters(in: .whitespaces).isEmpty else { return .other }
        for kw in Self.refundKeywords where haystack.contains(kw) { return .refund }
        for kw in Self.salaryKeywords where haystack.contains(kw) { return .salary }
        return .other
    }

    // ease-21: broadened to catch common Omani/Gulf bank-statement payroll wording so genuine salary
    // credits aren't bucketed as .other. "sal" is the abbreviation banks print for salary; MSA terms
    // for salary/wages/entitlement are included alongside the fuller words already present.
    private static let salaryKeywords: [String] = [
        "salary", "salaries", "sal ", " sal", "payroll", "wage", "wages", "pay slip", "payslip",
        "راتب", "رواتب", "أجر", "مرتب", "مرتبات", "استحقاق"
    ]
    private static let refundKeywords: [String] = [
        "refund", "reversal", "reversed", "cashback", "cash back", "rebate", "chargeback",
        "استرداد", "استرجاع", "مرتجع", "عكس"
    ]

    // MARK: - NF-084 Hour-of-day × weekday spend heatmap (AN-9 buckets)

    /// A 7×24 spend heatmap: a `weekdayIndex` (0…6) × `hour` (0…23) grid of spend totals, plus the row
    /// (weekday) and column (hour) marginals — the data behind a "you spend most Thu evenings" heatmap
    /// report (NF-084) and the AN-9 hour/weekday buckets other surfaces reuse.
    ///
    /// `weekdayIndex` is normalized so 0 == the report calendar's `firstWeekday` (Saturday for Asia/Muscat),
    /// making the grid read left-to-right in local week order. `cellMinor(weekday:hour:)` is the accessor;
    /// `peakCellMinor` scales the colour ramp. All integer minor units, one currency, debits only.
    public struct SpendHeatmap: Hashable, Sendable {
        public let currency: Currency
        /// The calendar weekday number (1=Sun…7=Sat) that maps to local column/row index 0.
        public let firstWeekday: Int
        /// Row-major `[weekday 0…6][hour 0…23]` spend in minor units. Always 7×24, zero-filled.
        public let grid: [[Int64]]
        /// Per-weekday totals (index 0…6), minor units. Always 7 long.
        public let weekdayTotalsMinor: [Int64]
        /// Per-hour totals (index 0…23), minor units. Always 24 long.
        public let hourTotalsMinor: [Int64]
        /// Total spend across the whole grid, minor units.
        public let totalMinor: Int64
        /// Number of debit transactions counted.
        public let count: Int

        public var isEmpty: Bool { count == 0 }

        /// Spend in one cell, minor units. Out-of-range indices return 0 (defensive).
        public func cellMinor(weekday: Int, hour: Int) -> Int64 {
            guard grid.indices.contains(weekday), grid[weekday].indices.contains(hour) else { return 0 }
            return grid[weekday][hour]
        }
        public func cell(weekday: Int, hour: Int) -> Money {
            Money(amountMinor: cellMinor(weekday: weekday, hour: hour), currency: currency)
        }

        /// Largest single-cell spend, for scaling the heatmap colour ramp. Zero when empty.
        public var peakCellMinor: Int64 { grid.flatMap { $0 }.max() ?? 0 }

        /// The busiest (weekday, hour) cell by spend, with a deterministic tie-break (earliest weekday,
        /// then earliest hour) — the "you spend most …" headline. `nil` when empty.
        public var peakCell: (weekday: Int, hour: Int)? {
            guard !isEmpty else { return nil }
            var best: (w: Int, h: Int, v: Int64)? = nil
            for w in 0..<7 {
                for h in 0..<24 where grid[w][h] > 0 {
                    if best == nil || grid[w][h] > best!.v { best = (w, h, grid[w][h]) }
                }
            }
            return best.map { ($0.w, $0.h) }
        }
    }

    /// Build the 7×24 spend heatmap (NF-084 / AN-9). Only debits in `currency` participate; the hour and
    /// weekday are read in the report calendar's time zone so a late-night transaction lands in the local
    /// hour the user perceives, not a device-zone-shifted one. Empty input yields an all-zero heatmap.
    public func spendHeatmap(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> SpendHeatmap {
        let spend = transactions.filter { tx in
            Self.movement(tx) == .spend && tx.amount.currency == currency
                && (dateRange.map { $0.contains(tx.date) } ?? true)
        }
        var grid = Array(repeating: Array(repeating: Int64(0), count: 24), count: 7)
        var weekdayTotals = Array(repeating: Int64(0), count: 7)
        var hourTotals = Array(repeating: Int64(0), count: 24)
        var totalMinor: Int64 = 0
        let firstWeekday = calendar.firstWeekday
        for tx in spend {
            let comps = calendar.dateComponents([.weekday, .hour], from: tx.date)
            let calWeekday = comps.weekday ?? firstWeekday   // 1…7
            let hour = min(max(comps.hour ?? 0, 0), 23)
            // Normalize so index 0 == calendar.firstWeekday, week reads left-to-right in local order.
            let wIndex = ((calWeekday - firstWeekday) % 7 + 7) % 7
            let minor = tx.amount.amountMinor
            grid[wIndex][hour] = Self.saturatingAdd(grid[wIndex][hour], minor)
            weekdayTotals[wIndex] = Self.saturatingAdd(weekdayTotals[wIndex], minor)
            hourTotals[hour] = Self.saturatingAdd(hourTotals[hour], minor)
            totalMinor = Self.saturatingAdd(totalMinor, minor)
        }
        return SpendHeatmap(
            currency: currency,
            firstWeekday: firstWeekday,
            grid: grid,
            weekdayTotalsMinor: weekdayTotals,
            hourTotalsMinor: hourTotals,
            totalMinor: totalMinor,
            count: spend.count
        )
    }

    // MARK: - NF-085 Spend distribution / percentile report

    /// One bucket of a transaction-size histogram: the half-open minor-unit range `[lowerMinor, upperMinor)`
    /// for non-top buckets. The top bucket is closed and inclusive, with `upperMinor == largest` (RPT-07)
    /// so the advertised ranges cover the full [smallest, largest] span rather than stopping short of it.
    /// `upperMinor == nil` is the optional's unused sentinel — the histogram never emits it.
    public struct SpendHistogramBucket: Hashable, Sendable, Identifiable {
        public let lowerMinor: Int64
        public let upperMinor: Int64?
        public let count: Int
        /// Sum of transaction amounts in this bucket, minor units.
        public let totalMinor: Int64

        public var id: Int64 { lowerMinor }
    }

    /// A transaction-size distribution for one currency (NF-085): percentiles + a histogram, answering
    /// "lots of small buys or a few big ones?". Distinct from a single median figure — this is the shape.
    public struct SpendDistribution: Hashable, Sendable {
        public let currency: Currency
        /// Debit count in the window.
        public let count: Int
        public let total: Money
        public let mean: Money
        /// Median transaction size (p50) — the typical buy, robust to outliers.
        public let median: Money
        /// 90th-percentile transaction size — the "big buy" threshold.
        public let p90: Money
        public let smallest: Money
        public let largest: Money
        /// Histogram over transaction size, ascending by lower bound. Empty when there are no debits.
        public let histogram: [SpendHistogramBucket]

        public var isEmpty: Bool { count == 0 }

        /// The tallest histogram bar's count, for scaling bars. Zero when empty.
        public var peakBucketCount: Int { histogram.map(\.count).max() ?? 0 }
    }

    /// Compute the spend-size distribution for `currency` (NF-085). Percentiles use the
    /// nearest-rank method on the sorted debit amounts (deterministic, no interpolation ambiguity). The
    /// histogram uses `bucketCount` (clamped 1…24) equal-width buckets spanning [smallest, largest]; when
    /// all amounts are equal a single bucket holds them all. Empty input yields a zeroed distribution.
    public func spendDistribution(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil,
        bucketCount: Int = 8
    ) -> SpendDistribution {
        let amounts = transactions
            .filter { tx in
                Self.movement(tx) == .spend && tx.amount.currency == currency
                    && (dateRange.map { $0.contains(tx.date) } ?? true)
            }
            .map { $0.amount.amountMinor }
            .sorted()

        guard let smallest = amounts.first, let largest = amounts.last else {
            let z = Money.zero(in: currency)
            return SpendDistribution(
                currency: currency, count: 0, total: z, mean: z, median: z, p90: z,
                smallest: z, largest: z, histogram: []
            )
        }

        let n = amounts.count
        let totalMinor = Self.saturatingSum(amounts)
        // RPT-08: round the mean HALF-UP instead of truncating toward zero, so tiny minor-unit sets don't
        // print a mean below the median/smallest (e.g. two debits 1+2 → 3/2 truncates to 1, misreads as a
        // bug). Sign-guarded and overflow-safe (totalMinor may be clamped to Int64.max by RPT-41).
        let half = Int64(n) / 2
        let bias = totalMinor < 0 ? -half : half
        let (biased, biasOverflow) = totalMinor.addingReportingOverflow(bias)
        let meanMinor = (biasOverflow ? totalMinor : biased) / Int64(n)
        let medianMinor = percentileNearestRank(amounts, fraction: 0.5)
        let p90Minor = percentileNearestRank(amounts, fraction: 0.9)

        // Equal-width histogram over [smallest, largest].
        let buckets = max(1, min(bucketCount, 24))
        let span = largest - smallest
        var counts = Array(repeating: 0, count: buckets)
        var sums = Array(repeating: Int64(0), count: buckets)
        if span == 0 {
            counts[0] = n
            sums[0] = totalMinor
        } else {
            let width = span / Int64(buckets)   // integer width; remainder folded into top bucket below
            for amount in amounts {
                var idx = width > 0 ? Int((amount - smallest) / width) : 0
                if idx >= buckets { idx = buckets - 1 }   // largest (and any remainder overflow) → top bucket
                counts[idx] += 1
                sums[idx] = Self.saturatingAdd(sums[idx], amount)   // RPT-41: overflow-safe bucket sum
            }
        }

        var histogram: [SpendHistogramBucket] = []
        let width = span == 0 ? 0 : span / Int64(buckets)
        for i in 0..<buckets {
            let lower = smallest + width * Int64(i)
            let isTop = (i == buckets - 1)
            // RPT-07: integer `width` truncates, so `smallest + width*(buckets-1) + width` can stop below
            // `largest` (the folded remainder). Close the top bucket at `largest` (inclusive) instead of
            // marking it open-ended, so the advertised ranges cover the full [smallest, largest] span and a
            // bar chart drawn from lowerMinor/upperMinor scales correctly.
            histogram.append(SpendHistogramBucket(
                lowerMinor: lower,
                upperMinor: isTop ? largest : lower + width,
                count: counts[i],
                totalMinor: sums[i]
            ))
        }

        return SpendDistribution(
            currency: currency,
            count: n,
            total: Money(amountMinor: totalMinor, currency: currency),
            mean: Money(amountMinor: meanMinor, currency: currency),
            median: Money(amountMinor: medianMinor, currency: currency),
            p90: Money(amountMinor: p90Minor, currency: currency),
            smallest: Money(amountMinor: smallest, currency: currency),
            largest: Money(amountMinor: largest, currency: currency),
            histogram: histogram
        )
    }

    // MARK: - Private

    /// RPT-41: saturating add on minor units, mirroring `Money.adding`'s overflow discipline (ACC-20).
    /// The reducers here summed with raw `+`, so a pathological/huge dataset could wrap `Int64` and poison
    /// `total`/`average`/`peak`/heatmap/distribution silently. Instead of wrapping we clamp to the `Int64`
    /// bound — a saturated headline reads as "impossibly large" rather than a garbage negative total.
    static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return sum }
        return rhs < 0 ? Int64.min : Int64.max
    }

    /// Saturating sum over a sequence of minor units (see `saturatingAdd`).
    static func saturatingSum<S: Sequence>(_ values: S) -> Int64 where S.Element == Int64 {
        values.reduce(Int64(0)) { saturatingAdd($0, $1) }
    }

    /// Nearest-rank percentile on an already-sorted ascending array. `fraction` is clamped to 0…1.
    /// Returns 0 for an empty array. Rank = ceil(fraction * n), 1-based, clamped to [1, n].
    private func percentileNearestRank(_ sorted: [Int64], fraction: Double) -> Int64 {
        guard !sorted.isEmpty else { return 0 }
        let f = min(max(fraction, 0), 1)
        let rank = Int((Double(sorted.count) * f).rounded(.up))
        let idx = min(max(rank, 1), sorted.count) - 1
        return sorted[idx]
    }

    /// Turn a `[monthStart: minor]` map into a contiguous, zero-filled monthly trend (oldest → newest),
    /// matching the bucketing discipline used by `report`/`payCycleReport`. Empty map → empty trend.
    private static func activeBuckets(_ amounts: [Date: Int64], currency: Currency) -> [ReportBucket] {
        amounts.keys.sorted().map { ReportBucket(start: $0, total: Money(amountMinor: amounts[$0] ?? 0, currency: currency)) }
    }

    private func contiguousMonthlyTrend(_ minorByMonth: [Date: Int64], currency: Currency, calendar: Calendar) -> [ReportBucket] {
        guard let earliest = minorByMonth.keys.min(), let latest = minorByMonth.keys.max() else { return [] }
        var trend: [ReportBucket] = []
        var cursor = earliest
        while cursor <= latest {
            if trend.count >= 1200 { return Self.activeBuckets(minorByMonth, currency: currency) }
            let minor = minorByMonth[cursor] ?? 0
            trend.append(ReportBucket(start: cursor, total: Money(amountMinor: minor, currency: currency)))
            guard let next = calendar.date(byAdding: .month, value: 1, to: cursor) else { break }
            cursor = next
        }
        return trend
    }

    /// The start of the bucket containing `date` for `period`, using `calendar` (its `firstWeekday`
    /// and time zone decide week/month boundaries). Falls back to `date` if the interval is unknown.
    private func bucketStart(for date: Date, period: ReportPeriod, calendar: Calendar) -> Date {
        calendar.dateInterval(of: period.calendarComponent, for: date)?.start ?? date
    }
}
