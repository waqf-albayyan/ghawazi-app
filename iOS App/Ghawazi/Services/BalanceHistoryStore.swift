// NF-039 — persisted balance-history timeline per account, so a sparkline can draw a trend.
//
// `BalanceLedger` keeps only the LATEST balance per account (one `Entry`). FB1-32 surfaces that single
// last-known figure but cannot draw a curve. This store appends every reconciled/confirmed balance to a
// bounded, dated history per account — turning the otherwise-discarded prior balances into a
// balance-over-time series the UI can sparkline.
//
// Deterministic, free, offline. Same at-rest posture as SH-038: balances are the single most sensitive
// number in the app, so the timeline lives in a FILE-PROTECTED, BACKUP-EXCLUDED JSON file (NOT
// `UserDefaults`), mirroring `DriftCaptureStore`/`BalanceLedgerStore`.
import Foundation

/// One dated balance point for an account — the unit of the per-account timeline.
public struct BalanceHistoryPoint: Codable, Hashable, Sendable, Identifiable {
    public var id: Date { date }
    public let date: Date
    public let balanceMinor: Int64
    public let currencyCode: String

    public init(date: Date, balanceMinor: Int64, currencyCode: String) {
        self.date = date
        self.balanceMinor = balanceMinor
        self.currencyCode = currencyCode
    }

    /// Re-hydrate the typed `Money` (the launch currencies are all in `Currency.knownScales`; an unknown
    /// 3-decimal code re-derives its scale, matching `BalanceLedger.snapshots()`).
    public var balance: Money {
        Money(amountMinor: balanceMinor, currency: Currency(code: currencyCode))
    }
}

/// The bounded balance timeline for every account. Pure value type, `Codable`, so a host persists it across
/// launches. Each account keeps at most `maxPointsPerAccount` newest points; identical consecutive balances
/// on the same calendar day are coalesced so a chatty reconcile stream doesn't bloat the curve.
public struct BalanceHistory: Codable, Sendable, Equatable {

    /// Keep the most recent N points per account; older history is less useful for a sparkline and a runaway
    /// reconcile stream shouldn't bloat storage.
    public static let maxPointsPerAccount = 365

    private var byAccount: [UUID: [BalanceHistoryPoint]] = [:]

    public init() {}

    /// Append a balance reading for an account, keeping the per-account series sorted oldest→newest and
    /// bounded. A reading that exactly repeats the most recent same-day point is dropped (no visual change),
    /// so back-to-back reconciles on one day collapse to a single point. An out-of-order (older) reading is
    /// inserted in date order rather than rejected — a late-arriving message still belongs on the curve.
    public mutating func record(accountId: UUID, balance: Money, date: Date,
                                calendar: Calendar = .current) {
        let point = BalanceHistoryPoint(date: date, balanceMinor: balance.amountMinor,
                                        currencyCode: balance.currency.code)
        var series = byAccount[accountId] ?? []

        // Coalesce: drop if the newest point is the same balance on the same calendar day.
        if let last = series.last,
           last.balanceMinor == point.balanceMinor,
           last.currencyCode == point.currencyCode,
           calendar.isDate(last.date, inSameDayAs: date) {
            return
        }

        // The series is kept sorted oldest→newest, so instead of append-then-sort (O(n log n)) we insert at
        // the correct position. Fast path: an in-order (newest) reading — the overwhelmingly common case —
        // appends at the end in O(1). An out-of-order (older) reading binary-searches its slot. The upper-bound
        // search (`<=`) keeps equal-date points in append order, matching the previous stable sort.
        if let last = series.last, point.date < last.date {
            var lo = 0, hi = series.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if series[mid].date <= point.date { lo = mid + 1 } else { hi = mid }
            }
            // Coalesce out-of-order inserts too: the `series.last` check above only guards the newest tail,
            // so a late-arriving reading that duplicates a same-day, same-balance, same-currency point already
            // sitting in the middle would otherwise add a redundant flat-step point. Drop it if the neighbour
            // at the insertion slot (its nearest same-or-earlier point) is that same-day duplicate.
            if lo > 0 {
                let neighbour = series[lo - 1]
                if neighbour.balanceMinor == point.balanceMinor,
                   neighbour.currencyCode == point.currencyCode,
                   calendar.isDate(neighbour.date, inSameDayAs: date) {
                    return
                }
            }
            series.insert(point, at: lo)
        } else {
            series.append(point)
        }
        if series.count > Self.maxPointsPerAccount {
            series.removeFirst(series.count - Self.maxPointsPerAccount)
        }
        byAccount[accountId] = series
    }

    /// The per-account timeline, oldest→newest (empty if none). The raw stored series.
    public func points(accountId: UUID) -> [BalanceHistoryPoint] {
        byAccount[accountId] ?? []
    }

    /// The series a sparkline should draw: the trailing run of points whose currency matches the newest
    /// point. If an account was re-designated to a different currency over time, the stored series can hold
    /// points in more than one currency; plotting them together would put e.g. OMR (×1000) and USD (×100)
    /// minor units on one axis, so a 1.000 OMR point dwarfs a 1.00 USD point and distorts the trend. Drawing
    /// only the latest-currency run keeps the axis single-scale. Empty if none; equals `points` when the
    /// whole series shares one currency (the common case).
    public func sparklinePoints(accountId: UUID) -> [BalanceHistoryPoint] {
        let series = byAccount[accountId] ?? []
        guard let latestCurrency = series.last?.currencyCode else { return series }
        // Walk back from the newest point while the currency matches; the first earlier point in a different
        // currency marks the boundary of the latest run.
        var start = series.count
        while start > 0, series[start - 1].currencyCode == latestCurrency {
            start -= 1
        }
        return Array(series[start...])
    }

    /// Whether an account has at least two points (a single point can't draw a trend line).
    public func hasTrend(accountId: UUID) -> Bool {
        (byAccount[accountId]?.count ?? 0) >= 2
    }

    /// Signed change between the first and last recorded point for an account (newest − oldest), or `nil`
    /// when there are fewer than two same-currency points. Used for a "▲ +12.500 over 30d" trend label.
    public func netChange(accountId: UUID) -> Money? {
        guard let series = byAccount[accountId], let first = series.first, let last = series.last,
              series.count >= 2, first.currencyCode == last.currencyCode else { return nil }
        return Money(amountMinor: last.balanceMinor - first.balanceMinor,
                     currency: Currency(code: last.currencyCode))
    }
}

/// File-protected, backup-excluded persistence for the balance-history timeline (SH-038 posture). Mirrors
/// `BalanceLedgerStore`: a `nonisolated` load/save used by the background ingestion composition root and the
/// UI. Stored beside the ledger in Application Support.
public enum BalanceHistoryStore {

    /// `…/Application Support/Ghawazi/balance-history.json` in the app container.
    nonisolated public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("balance-history.json")
    }

    public static func load(fileURL: URL = defaultFileURL) -> BalanceHistory {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(BalanceHistory.self, from: data) else {
            return BalanceHistory()
        }
        return decoded
    }

    public static func save(_ history: BalanceHistory, fileURL: URL = defaultFileURL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(history) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// Serializes the `load → record → save` compound so two near-simultaneous appends (the background
    /// ingestion path holds no live instance) can't each read the same on-disk history and have the second
    /// `save` clobber the first — which would silently drop a balance point. Guards `append` only; `load`/`save`
    /// are individually atomic on disk.
    nonisolated(unsafe) private static let appendLock = NSLock()

    /// Convenience: append one reading and persist (load → record → save), for the ingestion path that holds
    /// no live instance. Pass the same `fileURL` you load from. Serialized behind `appendLock` so concurrent
    /// appends don't lose updates.
    public static func append(accountId: UUID, balance: Money, date: Date,
                              fileURL: URL = defaultFileURL, calendar: Calendar = .current) {
        appendLock.lock()
        defer { appendLock.unlock() }
        var history = load(fileURL: fileURL)
        history.record(accountId: accountId, balance: balance, date: date, calendar: calendar)
        save(history, fileURL: fileURL)
    }

    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
