// [comp pilot] merge target: iOS App/Ghawazi/Services/SpendConcentrationService.swift — implemented
// Deterministic "spend concentration" (Pareto) analysis: how much of a period's spend is driven by
// its few largest purchases. Pure, stateless, offline — mirrors InsightGenerator / ReportingService.
import Foundation

// merge-dep: `ReportingService` (spendingCurrencies, isTransfer, reportCalendar) and the domain
// types `Transaction` / `Money` / `Currency` are core Ghawazi module types available once this file
// is added to the target. `ReportingService.isTransfer` is `internal`, so this must compile inside the
// Ghawazi module (same discipline as InsightGenerator, which also calls it).

/// The window a concentration is computed over. `.thisMonth` matches InsightGenerator's framing (the
/// dashboard "this month" scope); `.allTime` runs over every transaction; `.custom` scopes to an
/// explicit interval (e.g. the span a Reports trend already covers).
public enum ConcentrationPeriod: Equatable, Sendable {
    case allTime
    case thisMonth
    case custom(DateInterval)

    /// Resolve the period to a date-membership test. Returns `nil` only when the period **cannot** be
    /// resolved (e.g. the calendar failed to produce the current month) — the caller then treats the
    /// analysis as unavailable, mirroring InsightGenerator returning `[]` on a nil month interval.
    fileprivate func membership(now: Date, calendar: Calendar) -> ((Date) -> Bool)? {
        switch self {
        case .allTime:
            return { _ in true }
        case .thisMonth:
            guard let interval = calendar.dateInterval(of: .month, for: now) else { return nil }
            return { $0 >= interval.start && $0 < interval.end && $0 <= now }
        case .custom(let interval):
            return { $0 >= interval.start && $0 < interval.end }
        }
    }
}

/// The result of a spend-concentration analysis, in **one** currency (the dominant spending currency —
/// no implicit FX). All money is integer minor units; use the `Money` accessors (`total`/`topSpend`/
/// `remaining`) for display so formatting stays in `Money.displayString`.
///
/// The headline "Pareto" figures:
/// - `topSharePercent` — the % of `total` driven by the top-`topCount` purchases.
/// - `largestSharePercent` — the % driven by the single largest purchase (the default concentration
///   concept: "your biggest buy alone is N% of your spend").
/// - `topShare(count:)` — the same share recomputed for an arbitrary count, so a UI slider ("top 3?
///   top 10?") needs no re-query.
public struct ConcentrationResult: Equatable, Sendable {
    /// The currency every figure is expressed in (the dominant spending currency).
    public let currency: Currency
    /// Total spend in the period (dominant-currency debits, transfers + excluded rows removed).
    public let totalMinor: Int64
    /// How many transactions form the "top" block — the requested N, capped at what actually exists.
    public let topCount: Int
    /// Sum of the top-`topCount` transactions, minor units.
    public let topMinor: Int64
    /// `totalMinor - topMinor`: everything outside the top block, minor units.
    public let remainingMinor: Int64
    /// `topMinor / totalMinor * 100`, in `0...100`. Zero when there is no spend.
    public let topSharePercent: Double
    /// The top-`topCount` transactions, largest first, with a deterministic tie-break (see the service).
    public let topTransactions: [Transaction]

    /// Every qualifying debit amount in the period, descending — backs `topShare(count:)` for counts
    /// beyond `topCount` without re-filtering the source transactions. Private: the public surface is
    /// the derived figures above.
    private let allSortedMinor: [Int64]

    fileprivate init(
        currency: Currency,
        totalMinor: Int64,
        topCount: Int,
        topMinor: Int64,
        remainingMinor: Int64,
        topSharePercent: Double,
        topTransactions: [Transaction],
        allSortedMinor: [Int64]
    ) {
        self.currency = currency
        self.totalMinor = totalMinor
        self.topCount = topCount
        self.topMinor = topMinor
        self.remainingMinor = remainingMinor
        self.topSharePercent = topSharePercent
        self.topTransactions = topTransactions
        self.allSortedMinor = allSortedMinor
    }

    // MARK: - Money accessors (keep formatting in Money.displayString)

    /// Total spend as `Money`.
    public var total: Money { Money(amountMinor: totalMinor, currency: currency) }
    /// The top block's spend as `Money`.
    public var topSpend: Money { Money(amountMinor: topMinor, currency: currency) }
    /// The remaining (non-top) spend as `Money`.
    public var remaining: Money { Money(amountMinor: remainingMinor, currency: currency) }

    // MARK: - Counts

    /// Every qualifying transaction in the period.
    public var transactionCount: Int { allSortedMinor.count }
    /// Transactions outside the top block (`transactionCount - topCount`).
    public var remainingCount: Int { transactionCount - topCount }

    // MARK: - Pareto shares

    /// The single largest purchase, or `nil` when the period had no spend.
    public var largest: Transaction? { topTransactions.first }

    /// The % of `total` driven by the single largest purchase — the default concentration concept.
    public var largestSharePercent: Double { topShare(count: 1) }

    /// The % of `total` driven by the `count` largest purchases, in `0...100`. `count` is clamped to
    /// `0...transactionCount`, so `topShare(count: 0) == 0` and `topShare(count: transactionCount) == 100`.
    /// Consistent with `topSharePercent`: `topShare(count: topCount) == topSharePercent`.
    public func topShare(count: Int) -> Double {
        guard totalMinor > 0 else { return 0 }
        let n = Swift.min(Swift.max(count, 0), allSortedMinor.count)
        let top = SpendConcentrationService.sumMinor(allSortedMinor.prefix(n))
        return Double(top) / Double(totalMinor) * 100
    }
}

/// Computes spend concentration from a transaction list. Pure and stateless (mirrors
/// `InsightGenerator` / `ReportingService`) so it is trivially testable and reusable on Android.
/// `now` / `calendar` are injected so "this month" is deterministic. Spending discipline matches
/// InsightGenerator exactly: debits only, in the single dominant spending currency (no implicit FX),
/// with transfer-category moves and report-excluded rows removed.
public enum SpendConcentrationService {

    /// The default size of the "top" block for the headline share — a small, fixed count keeps the
    /// result deterministic and the copy honest ("your top 5 purchases…"). Callers wanting the classic
    /// single-purchase concentration use `largestSharePercent` / `topShare(count: 1)`.
    public static let defaultTopCount = 5

    /// Analyze spend concentration over `period` in the dominant spending currency.
    ///
    /// Returns `nil` when there is no qualifying spend (no debits at all, or none surviving the
    /// transfer / excluded / currency / period filters, or the period couldn't be resolved) — the
    /// caller renders nothing, never a lying placeholder.
    ///
    /// - Parameters:
    ///   - transactions: the full set; the dominant currency is chosen the same way Reports/Home do.
    ///   - topCount: how many largest purchases form the "top" block (default `defaultTopCount`).
    ///   - now / calendar: injected for deterministic period bucketing (pinned Gulf calendar by default).
    ///   - transferCategoryIds: categories treated as money moved, not spent (ATM/CDM/account moves).
    ///   - period: the window to analyze (default `.thisMonth`, matching the dashboard scope).
    /// - Note: The "dominant currency" is `spendingCurrencies(in:).first` — the ISO-code-first currency Reports/Home use, not the most-spent currency.
    public static func concentration(
        transactions: [Transaction],
        topCount: Int = defaultTopCount,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,   // pinned zone, not .current (ACC-22)
        transferCategoryIds: Set<UUID> = [],
        period: ConcentrationPeriod = .thisMonth
    ) -> ConcentrationResult? {
        let service = ReportingService()
        // One currency only, chosen the same way Reports/Home pick their default (OMR-first by code).
        guard let currency = service.spendingCurrencies(in: transactions).first,
              let inPeriod = period.membership(now: now, calendar: calendar) else {
            return nil
        }

        // Same spend definition as InsightGenerator / ReportingService: dominant-currency debits, with
        // declined attempts (money never left the account), transfer-category moves (ATM/CDM/account-to-
        // account) and report-excluded rows removed, scoped to the period. The declined exclusion keeps
        // this service's largest equal to `ReportingService.largestDebit`, which also drops declined.
        let debits = transactions.filter {
            $0.direction == .debit
                && $0.amount.currency == currency
                && !$0.excludedFromReports
                && $0.status.affectsBalance
                && !ReportingService.isTransfer($0, transferCategoryIds)
                && inPeriod($0.date)
        }
        guard !debits.isEmpty else { return nil }

        // Deterministic descending order: amount first, then the same tie-break ladder as
        // ReportingService.largestDebit (newest date, then createdAt, then id) so the #1 element equals
        // largestDebit's result and the whole ordering is stable across recomputes for identical data.
        let sorted = debits.sorted(by: isMoreConcentrated)
        let sortedMinor = sorted.map { $0.amount.amountMinor }

        let totalMinor = sumMinor(sortedMinor)
        let n = Swift.min(Swift.max(topCount, 0), sorted.count)
        let topTransactions = Array(sorted.prefix(n))
        let topMinor = sumMinor(topTransactions.map { $0.amount.amountMinor })
        // topMinor ≤ totalMinor by construction, so this can't underflow.
        let remainingMinor = totalMinor - topMinor
        let sharePercent = totalMinor > 0 ? Double(topMinor) / Double(totalMinor) * 100 : 0

        return ConcentrationResult(
            currency: currency,
            totalMinor: totalMinor,
            topCount: n,
            topMinor: topMinor,
            remainingMinor: remainingMinor,
            topSharePercent: sharePercent,
            topTransactions: topTransactions,
            allSortedMinor: sortedMinor
        )
    }

    // MARK: - Private

    /// `true` when `a` is "more concentrated" (sorts before `b`): larger amount wins; ties break by
    /// newest date, then newest createdAt, then greater id — the same ladder `ReportingService.largestDebit`
    /// uses, so `sorted(by:).first == largestDebit`. Fully deterministic and id-based, per InsightGenerator.
    private static func isMoreConcentrated(_ a: Transaction, _ b: Transaction) -> Bool {
        if a.amount.amountMinor != b.amount.amountMinor { return a.amount.amountMinor > b.amount.amountMinor }
        if a.date != b.date { return a.date > b.date }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id.uuidString > b.id.uuidString
    }

    /// Saturating sum over minor units, mirroring ReportingService's RPT-41 overflow discipline: a
    /// pathological dataset clamps to the Int64 bound rather than wrapping to a garbage negative total.
    static func sumMinor<S: Sequence>(_ values: S) -> Int64 where S.Element == Int64 {
        values.reduce(Int64(0)) { acc, v in
            let (sum, overflow) = acc.addingReportingOverflow(v)
            guard overflow else { return sum }
            return v < 0 ? Int64.min : Int64.max
        }
    }
}
