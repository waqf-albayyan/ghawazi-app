// Auto trip detection: spot a run of foreign-currency spending and suggest a Trip for it.
import Foundation

/// A trip the detector *suggests* from the transaction history — never auto-committed. The user
/// confirms it (so a single foreign online purchase doesn't masquerade as travel). Pure value type.
public struct TripSuggestion: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let tripCurrencyCode: String
    public let homeCurrencyCode: String
    public let startDate: Date
    public let endDate: Date
    /// Number of foreign debits that formed this run (the confidence signal).
    public let transactionCount: Int
    /// Total spent in the trip currency across the run.
    public let totalMinor: Int64

    public init(tripCurrencyCode: String, homeCurrencyCode: String, startDate: Date, endDate: Date,
                transactionCount: Int, totalMinor: Int64) {
        self.id = UUID()
        self.tripCurrencyCode = tripCurrencyCode.uppercased()
        self.homeCurrencyCode = homeCurrencyCode.uppercased()
        self.startDate = startDate
        self.endDate = endDate
        self.transactionCount = transactionCount
        self.totalMinor = totalMinor
    }

    /// Build a manual-confirmable `Trip` from this suggestion (detection = .auto).
    public func makeTrip(name: String) -> Trip {
        Trip(name: name, tripCurrencyCode: tripCurrencyCode, homeCurrencyCode: homeCurrencyCode,
             startDate: startDate, endDate: endDate, detection: .auto)
    }
}

/// Tunable thresholds for what counts as a "trip" vs incidental foreign spend. Deterministic — no AI.
public struct TripDetectionRules: Sendable, Equatable {
    /// A run must have at least this many foreign debits to be a trip (filters one-off online buys).
    public var minTransactions: Int
    /// Two foreign debits in the same currency within this many days belong to the same run; a larger
    /// gap starts a new run (so two separate trips to the same country aren't merged).
    public var maxGapDays: Int

    public init(minTransactions: Int = 3, maxGapDays: Int = 4) {
        self.minTransactions = minTransactions
        self.maxGapDays = maxGapDays
    }

    public static let `default` = TripDetectionRules()
}

/// Detects probable trips from transaction history. Pure, Sendable, deterministic. Groups foreign
/// debits (currency ≠ home) by currency, then splits each currency's stream into runs separated by
/// gaps > `maxGapDays`; a run with ≥ `minTransactions` debits becomes a suggestion.
public struct TripDetector: Sendable {

    public init() {}

    /// Suggested trips from `transactions`, excluding any window already covered by an `existingTrips`
    /// trip in the same currency (so confirmed/auto trips aren't re-suggested). Newest run first.
    public func detect(
        transactions: [Transaction],
        homeCurrencyCode: String,
        existingTrips: [Trip] = [],
        rules: TripDetectionRules = .default,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [TripSuggestion] {
        let home = homeCurrencyCode.uppercased()
        // Foreign debits only, grouped by currency.
        var byCurrency: [String: [Transaction]] = [:]
        for tx in transactions where TripBudgetService.includesDebit(tx) {
            let currency = (tx.originalAmount ?? tx.amount).currency.code
            guard currency != home else { continue }
            byCurrency[currency, default: []].append(tx)
        }

        var suggestions: [TripSuggestion] = []
        for (code, txs) in byCurrency {
            let sorted = txs.sorted { $0.date < $1.date }
            var run: [Transaction] = []

            func flush() {
                guard run.count >= rules.minTransactions else { run = []; return }
                let start = calendar.startOfDay(for: run.first!.date)
                let end = run.last!.date
                let total = run.reduce(Int64(0)) {
                    ReportingService.saturatingAdd($0, ($1.originalAmount ?? $1.amount).amountMinor)
                }
                // FX-14: overlap must be compared on **day** boundaries on BOTH sides, matching the
                // day-granular detection elsewhere. Truncating only `start` (not `end`, and not the
                // trip's bounds) mixed truncated/raw instants, so an existing same-currency trip could
                // fail to suppress a re-suggestion (duplicate) — worst when start == end (same-day run).
                let runStartDay = start
                let runEndDay = calendar.startOfDay(for: end)
                let runRange = runStartDay...max(runStartDay, runEndDay)
                // Skip if an existing trip in this currency already overlaps this run's day window.
                let overlaps = existingTrips.contains { trip in
                    guard trip.tripCurrencyCode == code else { return false }
                    let tripLo = calendar.startOfDay(for: trip.dateRange.lowerBound)
                    let tripHi = calendar.startOfDay(for: trip.dateRange.upperBound)
                    return runRange.overlaps(tripLo...max(tripLo, tripHi))
                }
                if !overlaps {
                    suggestions.append(TripSuggestion(
                        tripCurrencyCode: code, homeCurrencyCode: home,
                        startDate: start, endDate: end,
                        transactionCount: run.count, totalMinor: total))
                }
                run = []
            }

            for tx in sorted {
                if let last = run.last {
                    let gap = calendar.dateComponents([.day],
                        from: calendar.startOfDay(for: last.date),
                        to: calendar.startOfDay(for: tx.date)).day ?? 0
                    if gap > rules.maxGapDays { flush() }
                }
                run.append(tx)
            }
            flush()
        }

        return suggestions.sorted { $0.startDate > $1.startDate }
    }
}
