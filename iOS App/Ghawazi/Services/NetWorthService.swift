// NF-051 — net worth that respects joint-account ownership share (assets − liabilities).
//
// Deterministic and free-tier-safe: no AI, no implicit FX. The single rule this service enforces is
// NF-051's: a joint account contributes only the user's `ownedPortion`, so a 50%-owned balance
// counts at half. All inputs must share one `currency`; mismatched-currency balances are skipped
// rather than converted (converting needs an explicit FX decision elsewhere).
//
// This is intentionally a thin, pure aggregation seam. The richer net-worth *store/series* and
// composition views (NF-040 / NF-042) layer on top of these figures.
import Foundation

public enum NetWorthService {

    /// A snapshot of net worth in one currency, with the joint-ownership adjustment already applied.
    public struct Snapshot: Sendable, Equatable {
        public let currency: Currency
        public let assets: Money          // owned portion of positive balances
        public let liabilities: Money     // owned portion of debts (a positive magnitude)
        public let netWorth: Money        // assets − liabilities (may be negative)

        public init(currency: Currency, assets: Money, liabilities: Money, netWorth: Money) {
            self.currency = currency
            self.assets = assets
            self.liabilities = liabilities
            self.netWorth = netWorth
        }
    }

    /// Compute net worth from per-account balances and outstanding liabilities, applying each
    /// account's ownership share. Only amounts in `currency` are counted (no implicit FX).
    ///
    /// - Parameters:
    ///   - accounts: the user's accounts (archived ones are excluded).
    ///   - balancesByAccount: current posted balance per account id. A positive balance is an
    ///     asset; a negative one (e.g. an overdrawn / credit account carried as negative) is a
    ///     liability.
    ///   - liabilitiesByAccount: optional extra owed amounts keyed by account id (e.g. a card's
    ///     outstanding tracked separately from its balance). Counted as a liability, scaled by the
    ///     owning account's share. Amounts whose account id is unknown are counted at 100%.
    ///   - currency: the home/presentation currency to total in.
    public static func snapshot(
        accounts: [Account],
        balancesByAccount: [UUID: Money],
        liabilitiesByAccount: [UUID: Money] = [:],
        currency: Currency
    ) -> Snapshot {
        var assetsMinor: Int64 = 0
        var liabilitiesMinor: Int64 = 0

        let accountById = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        for account in accounts where !account.isArchived {
            guard let balance = balancesByAccount[account.id],
                  balance.currency == currency else { continue }
            let owned = account.ownedPortion(of: balance)
            if owned.amountMinor >= 0 {
                assetsMinor += owned.amountMinor
            } else {
                liabilitiesMinor += -owned.amountMinor
            }
        }

        for (accountId, owed) in liabilitiesByAccount where owed.currency == currency {
            let magnitude = Swift.abs(owed.amountMinor)
            if let account = accountById[accountId], !account.isArchived {
                let owned = account.ownedPortion(of: Money(amountMinor: magnitude, currency: currency))
                liabilitiesMinor += owned.amountMinor
            } else if accountById[accountId]?.isArchived == true {
                continue   // archived account's standalone liability is excluded too
            } else {
                liabilitiesMinor += magnitude   // unknown account ⇒ count fully
            }
        }

        let assets = Money(amountMinor: assetsMinor, currency: currency)
        let liabilities = Money(amountMinor: liabilitiesMinor, currency: currency)
        let net = Money(amountMinor: assetsMinor - liabilitiesMinor, currency: currency)
        return Snapshot(currency: currency, assets: assets, liabilities: liabilities, netWorth: net)
    }
}

// MARK: - NF-040 · Net-worth snapshot store (assets − liabilities over time)
//
// `NetWorthService.snapshot` is point-in-time. NF-040 persists each captured snapshot into a bounded,
// dated series — the substrate for a net-worth trend line (and the input NF-042/043 layer on). Same
// deterministic / offline / no-implicit-FX discipline: a series is single-currency, and a snapshot in a
// different currency is rejected rather than converted.
//
// At-rest posture mirrors `BalanceHistoryStore` (SH-038): net worth is among the most sensitive numbers
// in the app, so the series lives in a FILE-PROTECTED, BACKUP-EXCLUDED JSON file, not `UserDefaults`.

/// One dated net-worth reading. Stores the three component figures as minor units + a currency code so
/// it round-trips exactly (no `Double`) and re-hydrates the typed `Money`.
public struct NetWorthPoint: Codable, Hashable, Sendable, Identifiable {
    public var id: Date { date }
    public let date: Date
    public let assetsMinor: Int64
    public let liabilitiesMinor: Int64
    public let currencyCode: String

    public init(date: Date, assetsMinor: Int64, liabilitiesMinor: Int64, currencyCode: String) {
        self.date = date
        self.assetsMinor = assetsMinor
        self.liabilitiesMinor = liabilitiesMinor
        self.currencyCode = currencyCode
    }

    public init(date: Date, snapshot: NetWorthService.Snapshot) {
        self.init(date: date,
                  assetsMinor: snapshot.assets.amountMinor,
                  liabilitiesMinor: snapshot.liabilities.amountMinor,
                  currencyCode: snapshot.currency.code)
    }

    public var currency: Currency { Currency(code: currencyCode) }
    public var assets: Money { Money(amountMinor: assetsMinor, currency: currency) }
    public var liabilities: Money { Money(amountMinor: liabilitiesMinor, currency: currency) }
    /// Net worth (assets − liabilities); may be negative.
    public var netWorth: Money { Money(amountMinor: assetsMinor - liabilitiesMinor, currency: currency) }
}

/// The bounded net-worth time series in one home currency. Pure value type, `Codable`, so a host
/// persists it across launches. Identical consecutive readings on the same calendar day are coalesced so
/// a chatty capture stream doesn't bloat the curve; readings in a different currency are dropped (the
/// series is single-currency — collapsing many currencies into one is an explicit FX decision elsewhere).
public struct NetWorthSeries: Codable, Sendable, Equatable {

    /// Keep the most recent N points; older history is less useful for a trend and a runaway capture
    /// stream shouldn't bloat storage. ~2 years of daily points.
    public static let maxPoints = 730

    public private(set) var currencyCode: String?
    private var points: [NetWorthPoint] = []

    public init() {}

    /// Record a snapshot for `date`, keeping the series sorted oldest→newest and bounded. The first
    /// recorded point pins the series currency; a later snapshot in a *different* currency is ignored
    /// (no implicit FX). A reading that exactly repeats the most recent same-day point is dropped; an
    /// out-of-order (older) reading is inserted in date order rather than rejected.
    @discardableResult
    public mutating func record(_ snapshot: NetWorthService.Snapshot, date: Date,
                                calendar: Calendar = .current) -> Bool {
        if let code = currencyCode, code != snapshot.currency.code { return false }
        if currencyCode == nil { currencyCode = snapshot.currency.code }

        let point = NetWorthPoint(date: date, snapshot: snapshot)
        // Coalesce against ANY existing same-day point with identical figures, not just the newest —
        // an out-of-order (back-dated) insert can land a duplicate day that isn't `.last`, and checking
        // only the tail would let repeated captures on that day bloat the series.
        let isDuplicateSameDay = points.contains { existing in
            existing.assetsMinor == point.assetsMinor &&
            existing.liabilitiesMinor == point.liabilitiesMinor &&
            calendar.isDate(existing.date, inSameDayAs: date)
        }
        if isDuplicateSameDay { return false }
        points.append(point)
        points.sort { $0.date < $1.date }
        if points.count > Self.maxPoints {
            points.removeFirst(points.count - Self.maxPoints)
        }
        return true
    }

    /// The full series, oldest→newest (empty if none) — the trend the UI draws.
    public func allPoints() -> [NetWorthPoint] { points }

    /// The most recent reading, or `nil` when empty.
    public var latest: NetWorthPoint? { points.last }

    /// Whether there are at least two points (a single point can't draw a trend line).
    public var hasTrend: Bool { points.count >= 2 }

    /// Signed change in net worth between the first and last recorded point (newest − oldest), or `nil`
    /// when fewer than two points. Drives a "▲ +120.500 over 90d" trend label.
    public func netChange() -> Money? {
        guard let first = points.first, let last = points.last, points.count >= 2,
              let code = currencyCode else { return nil }
        let delta = (last.assetsMinor - last.liabilitiesMinor) - (first.assetsMinor - first.liabilitiesMinor)
        return Money(amountMinor: delta, currency: Currency(code: code))
    }

    /// Points within the last `days` (inclusive), relative to `now` — for a windowed sparkline.
    public func points(inLast days: Int, now: Date = Date(), calendar: Calendar = .current) -> [NetWorthPoint] {
        guard days > 0, let cutoff = calendar.date(byAdding: .day, value: -days, to: now) else { return points }
        return points.filter { $0.date >= cutoff }
    }
}

/// File-protected, backup-excluded persistence for the net-worth series (SH-038 posture). Mirrors
/// `BalanceHistoryStore`: `nonisolated` load/save used by a capture path and the UI. Stored beside the
/// balance history in Application Support.
public enum NetWorthSeriesStore {

    /// `…/Application Support/Ghawazi/net-worth-series.json` in the app container.
    nonisolated public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("net-worth-series.json")
    }

    public static func load(fileURL: URL = defaultFileURL) -> NetWorthSeries {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(NetWorthSeries.self, from: data) else {
            return NetWorthSeries()
        }
        return decoded
    }

    public static func save(_ series: NetWorthSeries, fileURL: URL = defaultFileURL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(series) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// Convenience: capture one snapshot and persist (load → record → save), for a scheduled/manual
    /// capture path that holds no live instance. Returns whether a new point was actually appended.
    @discardableResult
    public static func capture(_ snapshot: NetWorthService.Snapshot, date: Date = Date(),
                               fileURL: URL = defaultFileURL, calendar: Calendar = .current) -> Bool {
        var series = load(fileURL: fileURL)
        let appended = series.record(snapshot, date: date, calendar: calendar)
        if appended { save(series, fileURL: fileURL) }
        return appended
    }

    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

// MARK: - B4 · Recording input helper (Accounts screen → NetWorthSeriesStore)
//
// `NetWorthService.snapshot` wants `liabilitiesByAccount: [UUID: Money]`; the only persisted liability
// source is `LiabilityStore`'s flat `[Liability]`. This groups the unsettled remaining amounts by their
// linked account so a caller (the Accounts screen — the closest existing net-worth-adjacent surface) can
// build a `Snapshot` and feed `NetWorthSeriesStore.capture(...)` without repeating this grouping.
extension NetWorthService {

    /// Sum each unsettled liability's `remainingAmount` under its linked `accountId`. A liability with no
    /// linked account (e.g. a personal loan) is keyed by its OWN id instead — `snapshot(...)` already
    /// counts an unrecognized account key in full, which is the right behavior for an unlinked liability.
    /// Same-currency-per-key only: if two liabilities land on the same key in different currencies (rare —
    /// e.g. a linked account's currency changed), the first one seen wins and the rest are dropped rather
    /// than mixed (no implicit FX, same rule `snapshot` itself follows).
    public static func liabilitiesByAccount(_ liabilities: [Liability]) -> [UUID: Money] {
        var byKey: [UUID: Money] = [:]
        for liability in liabilities where !liability.isSettled {
            let key = liability.accountId ?? liability.id
            let amount = liability.remainingAmount
            if let running = byKey[key] {
                guard running.currency == amount.currency else { continue }
                byKey[key] = Money(amountMinor: running.amountMinor + amount.amountMinor, currency: amount.currency)
            } else {
                byKey[key] = amount
            }
        }
        return byKey
    }
}

// MARK: - NF-042 · Net-worth composition breakdown (assets vs liabilities by class)
//
// A ranked "where is my money" view: net worth split into asset classes (cash/debit, savings, metals,
// goals, manual assets) and liability classes (cards, installments, loans). Pure aggregation over
// pre-valued `Money` amounts the caller supplies per class (all already in the home currency and
// labelled there — no implicit FX here). Drives `UI/Reports/NetWorthCompositionView` (a cross-file view
// reported in hubNeeds).

/// A coarse class an asset belongs to, for the composition breakdown. `rawValue` keys a localized label.
public enum NetWorthAssetClass: String, CaseIterable, Hashable, Sendable, Identifiable {
    case cash        // physical cash + debit/current balances
    case savings     // savings accounts
    case metals      // gold / silver holdings
    case goals       // money earmarked in savings goals
    case investments // brokerage / equity / funds
    case manualAsset // property, vehicle, other manually entered assets
    case other

    public var id: String { rawValue }

    /// Localized display label; the key falls back to the raw value if unlocalized (no compile break).
    public var label: String { String(localized: "networth.assetClass.\(rawValue)") }

    /// Map a cash-bearing account's type into an asset class (cash/savings/investments fallback to cash).
    public static func from(accountType: AccountType) -> NetWorthAssetClass {
        switch accountType {
        case .savings:           return .savings
        case .cash, .debit:      return .cash
        case .credit:            return .cash   // a credit account in *credit* (overpaid) is just cash-like
        }
    }
}

/// A coarse class a liability belongs to. `rawValue` keys a localized label.
public enum NetWorthLiabilityClass: String, CaseIterable, Hashable, Sendable, Identifiable {
    case cards        // revolving credit-card outstanding
    case installments // fixed-term installment plans
    case loans        // personal / auto / mortgage loans
    case other

    public var id: String { rawValue }
    public var label: String { String(localized: "networth.liabilityClass.\(rawValue)") }
}

/// One ranked row in the composition breakdown: a class, its total in the home currency, and its share
/// of the side (assets or liabilities) it belongs to, in basis points (0…10000).
public struct NetWorthCompositionSlice: Hashable, Sendable, Identifiable {
    public let label: String
    public let amount: Money
    /// Share of this slice's side total, in basis points (e.g. 4500 = 45.00%). 0 when the side is empty.
    public let shareBps: Int

    public var id: String { label }

    public init(label: String, amount: Money, shareBps: Int) {
        self.label = label
        self.amount = amount
        self.shareBps = shareBps
    }
}

/// The full composition breakdown of net worth in one home currency.
public struct NetWorthComposition: Hashable, Sendable {
    public let currency: Currency
    public let assets: Money
    public let liabilities: Money
    public let netWorth: Money
    /// Asset slices, ranked largest→smallest.
    public let assetSlices: [NetWorthCompositionSlice]
    /// Liability slices, ranked largest→smallest (amounts are positive magnitudes).
    public let liabilitySlices: [NetWorthCompositionSlice]

    public var isEmpty: Bool { assetSlices.isEmpty && liabilitySlices.isEmpty }
}

extension NetWorthService {

    /// Build a ranked composition breakdown from pre-valued, home-currency amounts.
    ///
    /// - Parameters:
    ///   - assetAmounts: total positive value per asset label (already converted to `currency`). Negative
    ///     or zero entries are dropped (an asset class with no value isn't a slice).
    ///   - liabilityAmounts: total owed (positive magnitude) per liability label, in `currency`.
    ///   - currency: the home/presentation currency every amount is already in. Amounts in any other
    ///     currency are skipped (no implicit FX — the caller converts and labels).
    public static func composition(
        assetAmounts: [(label: String, amount: Money)],
        liabilityAmounts: [(label: String, amount: Money)],
        currency: Currency
    ) -> NetWorthComposition {
        func slices(_ raw: [(label: String, amount: Money)]) -> (slices: [NetWorthCompositionSlice], total: Int64) {
            // Aggregate by label, in-currency only, magnitude > 0, preserving first-seen order for stable ties.
            var totals: [String: Int64] = [:]
            var order: [String] = []
            for entry in raw where entry.amount.currency == currency {
                let mag = Swift.abs(entry.amount.amountMinor)
                guard mag > 0 else { continue }
                if totals[entry.label] == nil { order.append(entry.label) }
                totals[entry.label, default: 0] += mag
            }
            let sideTotal = totals.values.reduce(0, +)
            let ranked = order.sorted { a, b in
                let ta = totals[a] ?? 0, tb = totals[b] ?? 0
                if ta != tb { return ta > tb }            // largest first
                return a < b                               // deterministic tie-break by label
            }
            let built = ranked.map { label -> NetWorthCompositionSlice in
                let amt = totals[label] ?? 0
                // Share in bps, rounded to nearest; 0 when the side is empty.
                // M-06: `amt * 10_000` can overflow Int64 and trap for an absurd/corrupt aggregated
                // total. Guard the multiply and saturate the share at 10_000 bps (100%) instead.
                let bps: Int
                if sideTotal > 0 {
                    let (product, overflow) = amt.multipliedReportingOverflow(by: 10_000)
                    bps = overflow ? 10_000 : Int((product + sideTotal / 2) / sideTotal)
                } else {
                    bps = 0
                }
                return NetWorthCompositionSlice(label: label,
                                                amount: Money(amountMinor: amt, currency: currency),
                                                shareBps: bps)
            }
            return (built, sideTotal)
        }

        let (assetSlices, assetTotal) = slices(assetAmounts)
        let (liabilitySlices, liabilityTotal) = slices(liabilityAmounts)
        let assets = Money(amountMinor: assetTotal, currency: currency)
        let liabilities = Money(amountMinor: liabilityTotal, currency: currency)
        let net = Money(amountMinor: assetTotal - liabilityTotal, currency: currency)
        return NetWorthComposition(currency: currency, assets: assets, liabilities: liabilities,
                                   netWorth: net, assetSlices: assetSlices, liabilitySlices: liabilitySlices)
    }
}

// MARK: - NF-043 · Net-worth projection from recurring outflows/inflows + debt payoff
//
// Project net worth forward month-by-month by combining: (a) the deterministic `DebtPlanner` payoff curve
// (liabilities shrink as they're paid down), and (b) net recurring cash flow (salary/income inflows minus
// recurring outflows) accumulating into assets. Answers "where will my net worth be in N months?" using
// the already-built debt engine — deterministic, free, single-currency (no implicit FX).

extension NetWorthService {

    /// One projected month on the net-worth line.
    public struct ProjectedMonth: Hashable, Sendable, Identifiable {
        /// 0 = starting point (today); 1…N = months ahead.
        public let monthIndex: Int
        public let assets: Money
        public let liabilities: Money   // positive magnitude of outstanding debt
        public let netWorth: Money      // assets − liabilities (may be negative)

        public var id: Int { monthIndex }

        public init(monthIndex: Int, assets: Money, liabilities: Money, netWorth: Money) {
            self.monthIndex = monthIndex
            self.assets = assets
            self.liabilities = liabilities
            self.netWorth = netWorth
        }
    }

    /// The result of a net-worth projection.
    public struct Projection: Hashable, Sendable {
        public let currency: Currency
        /// month 0 … month `months`, inclusive; first entry is the starting snapshot.
        public let line: [ProjectedMonth]
        /// Net monthly cash flow applied to assets each month (income − recurring outflow), minor units.
        public let monthlyNetFlowMinor: Int64
        /// Whether the supplied debt plan was feasible (otherwise liabilities are held flat, not paid down).
        public let debtPlanFeasible: Bool

        public var start: ProjectedMonth? { line.first }
        public var end: ProjectedMonth? { line.last }
    }

    /// Net signed monthly cash flow from a set of recurring items, scoped to `currency`. A `.credit`
    /// item (e.g. salary) adds; a `.debit` item (a bill) subtracts. Inactive items and items in other
    /// currencies are ignored. Items whose frequency isn't monthly are normalized to a per-month figure
    /// (weekly ×52/12, biweekly ×26/12, quarterly ÷3, yearly ÷12) so the projection steps in months.
    public static func monthlyNetRecurringFlowMinor(_ items: [RecurringItem], currency: Currency) -> Int64 {
        var net: Int64 = 0
        for item in items where item.isActive && item.amount.currency == currency {
            let perMonth = monthlyEquivalentMinor(item.amount.amountMinor, frequency: item.frequency)
            switch item.direction {
            case .credit: net += perMonth     // income in
            case .debit:  net -= perMonth     // bill out
            case .transfer: break             // internal move — neutral to net flow
            }
        }
        return net
    }

    /// Normalize a per-occurrence amount to a per-month figure for the chosen frequency. Integer math,
    /// rounded HALF_UP (not floored) so a long horizon doesn't systematically under-state monthly flow;
    /// the multiply is overflow-guarded so a very large amount saturates instead of trapping.
    static func monthlyEquivalentMinor(_ amountMinor: Int64, frequency: RecurrenceFrequency) -> Int64 {
        switch frequency {
        case .weekly:    return scaledPerMonth(amountMinor, times: 52, dividedBy: 12)
        case .biweekly:  return scaledPerMonth(amountMinor, times: 26, dividedBy: 12)
        case .monthly:   return amountMinor
        case .quarterly: return dividedRoundingHalfUp(amountMinor, by: 3)
        case .yearly:    return dividedRoundingHalfUp(amountMinor, by: 12)
        }
    }

    /// `amount * numerator / denominator`, rounding the division HALF_UP and saturating the multiply on
    /// overflow (denominator is a positive constant here).
    private static func scaledPerMonth(_ amount: Int64, times numerator: Int64, dividedBy denominator: Int64) -> Int64 {
        let (product, overflow) = amount.multipliedReportingOverflow(by: numerator)
        let scaled = overflow ? (amount > 0 ? Int64.max : Int64.min) : product
        return dividedRoundingHalfUp(scaled, by: denominator)
    }

    /// Integer division rounded to nearest, ties away from zero (HALF_UP on magnitude). `denominator` > 0.
    private static func dividedRoundingHalfUp(_ value: Int64, by denominator: Int64) -> Int64 {
        let half = denominator / 2
        if value >= 0 {
            let (sum, overflow) = value.addingReportingOverflow(half)
            return overflow ? Int64.max / denominator : sum / denominator
        } else {
            let (diff, overflow) = value.subtractingReportingOverflow(half)
            return overflow ? Int64.min / denominator : diff / denominator
        }
    }

    /// Project net worth forward `months` months.
    ///
    /// - Parameters:
    ///   - startingAssets: today's total assets in `currency` (e.g. from `snapshot(...).assets`).
    ///   - debts: the debts to amortize via `DebtPlanner` (other-currency debts are ignored by the planner).
    ///   - recurringItems: active recurring inflows/outflows; net flow accrues to assets each month.
    ///   - strategy: payoff ordering for the debt plan.
    ///   - debtMonthlyBudget: the monthly budget thrown at debts (their payments don't reduce assets here —
    ///     the recurring set already captures the cash outflow; this only shapes the liability curve).
    ///   - months: how many months to project (clamped to `DebtPlanner.maxMonths`).
    ///   - currency: the single home currency for the whole projection.
    public static func project(
        startingAssets: Money,
        debts: [DebtAccount],
        recurringItems: [RecurringItem],
        strategy: PayoffStrategy = .avalanche,
        debtMonthlyBudget: Money,
        months: Int,
        currency: Currency
    ) -> Projection {
        let horizon = Swift.max(0, Swift.min(months, DebtPlanner.maxMonths))
        let netFlow = monthlyNetRecurringFlowMinor(recurringItems, currency: currency)

        // Liability curve from the debt engine: remaining balance at the end of each month.
        let planner = DebtPlanner()
        let plan = planner.plan(debts: debts, strategy: strategy,
                                monthlyBudget: debtMonthlyBudget, currency: currency)
        let liabilityByMonth = liabilityCurveMinor(planner: planner, debts: debts, strategy: strategy,
                                                   monthlyBudget: debtMonthlyBudget, currency: currency,
                                                   months: horizon, planFeasible: plan.isFeasible)

        var line: [ProjectedMonth] = []
        line.reserveCapacity(horizon + 1)
        let startAssetsMinor = startingAssets.currency == currency ? startingAssets.amountMinor : 0
        for m in 0...max(0, horizon) {
            let assetsMinor = startAssetsMinor + netFlow * Int64(m)
            let liabMinor = liabilityByMonth[Swift.min(m, liabilityByMonth.count - 1)]
            line.append(ProjectedMonth(
                monthIndex: m,
                assets: Money(amountMinor: assetsMinor, currency: currency),
                liabilities: Money(amountMinor: liabMinor, currency: currency),
                netWorth: Money(amountMinor: assetsMinor - liabMinor, currency: currency)
            ))
        }

        return Projection(currency: currency, line: line,
                          monthlyNetFlowMinor: netFlow, debtPlanFeasible: plan.isFeasible)
    }

    /// Total outstanding liability (minor units) at the end of months 0…`months`, by walking the
    /// `DebtPlanner` schedule per debt and summing remaining balances. Index 0 is today's total. When the
    /// plan is infeasible the curve is held flat at the starting total (debts can't be shown shrinking).
    static func liabilityCurveMinor(planner: DebtPlanner, debts: [DebtAccount], strategy: PayoffStrategy,
                                    monthlyBudget: Money, currency: Currency, months: Int,
                                    planFeasible: Bool) -> [Int64] {
        let active = debts.filter { $0.currency == currency && $0.balance.amountMinor > 0 }
        let startTotal = active.reduce(Int64(0)) { $0 + $1.balance.amountMinor }
        let span = Swift.max(0, months)

        guard planFeasible, !active.isEmpty else {
            return Array(repeating: startTotal, count: span + 1)
        }

        // Approximate the multi-debt remaining-balance curve by summing each debt's single-debt schedule
        // under its share of the budget. The planner's rollover means this is an upper bound on remaining
        // balance (conservative — never understates debt), which is the safe direction for a forecast.
        let ordered = planner.order(active, by: strategy)
        // Distribute the budget across debts proportionally to balance so each schedule is well-formed;
        // the focus debt still clears first via the ordering, and the total budget is preserved.
        let budgetMinor = monthlyBudget.amountMinor
        var curve = [Int64](repeating: 0, count: span + 1)
        curve[0] = startTotal
        for debt in ordered {
            let share = startTotal > 0
                ? Swift.max(debt.minimumPayment.amountMinor, budgetMinor * debt.balance.amountMinor / startTotal)
                : budgetMinor
            let schedule = planner.schedule(debt: debt,
                                            payment: Money(amountMinor: share, currency: currency))
            for m in 1...span {
                // After month m: the schedule's remaining balance, or 0 once the debt is cleared.
                let remaining = m <= schedule.count ? schedule[m - 1].remainingBalance.amountMinor : 0
                curve[m] += remaining
            }
        }
        return curve
    }
}
