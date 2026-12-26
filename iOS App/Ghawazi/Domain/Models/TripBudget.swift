// Task 83 — a trip with a single-currency budget, plus the pure tracker the Live Activity renders from.
//
// `TripBudgetTracker` is stateless / `Sendable` and pinned to the report calendar (Asia/Muscat,
// Gregorian) so the trip window's day boundaries agree with every other aggregation in the app. Spend is
// debits in the trip's currency inside [startDate, endDate] (end inclusive) — one currency per trip, no
// implicit FX, mirroring `ReportingService`. The Live Activity's ContentState is built from
// `TripProgress`, so the on-glance numbers are exactly what the tests assert.
import Foundation

/// A user-defined trip with a spending budget in one currency.
public struct TripBudget: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var budget: Money
    public var startDate: Date
    public var endDate: Date

    public init(id: UUID = UUID(), name: String, budget: Money, startDate: Date, endDate: Date) {
        self.id = id
        self.name = name
        self.budget = budget
        self.startDate = startDate
        self.endDate = endDate
    }

    public var currency: Currency { budget.currency }
}

/// The computed glance for a trip: spent vs budget, remaining (can be negative), a clamped 0…1 fraction
/// for a progress bar, and an over-budget flag. Single currency throughout.
public struct TripProgress: Hashable, Sendable {
    public let trip: TripBudget
    public let spent: Money
    public let transactionCount: Int

    public init(trip: TripBudget, spent: Money, transactionCount: Int) {
        self.trip = trip
        self.spent = spent
        self.transactionCount = transactionCount
    }

    /// Budget minus spend; negative when over budget.
    public var remaining: Money {
        Money(amountMinor: trip.budget.amountMinor - spent.amountMinor, currency: trip.currency)
    }

    public var isOverBudget: Bool { spent.amountMinor > trip.budget.amountMinor }

    /// Spent / budget, clamped to 0…1 for the bar. A zero (or negative) budget with any spend reads 1.
    public var fraction: Double {
        guard trip.budget.amountMinor > 0 else { return spent.amountMinor > 0 ? 1.0 : 0.0 }
        let raw = Double(spent.amountMinor) / Double(trip.budget.amountMinor)
        return min(1.0, max(0.0, raw))
    }
}

/// Pure tracker — the caller passes transactions, this does the date+currency filtering and the sum.
public struct TripBudgetTracker: Sendable {

    public init() {}

    public func progress(
        for trip: TripBudget,
        transactions: [Transaction],
        calendar: Calendar = ReportingService.reportCalendar
    ) -> TripProgress {
        // Inclusive window: [startOfDay(start) … endOfDay(end)] so a tx on the last day counts.
        let lower = calendar.startOfDay(for: trip.startDate)
        let endStart = calendar.startOfDay(for: trip.endDate)
        let upper = calendar.date(byAdding: .day, value: 1, to: endStart).map { $0.addingTimeInterval(-1) } ?? trip.endDate
        let currency = trip.currency

        var minor: Int64 = 0
        var count = 0
        for tx in transactions where tx.direction == .debit && tx.amount.currency == currency {
            if tx.date >= lower && tx.date <= upper {
                minor += tx.amount.amountMinor
                count += 1
            }
        }
        return TripProgress(trip: trip, spent: Money(amountMinor: minor, currency: currency), transactionCount: count)
    }
}
