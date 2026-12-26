// Trip mode — a named travel window in a foreign currency, with an optional budget & daily allowance.
import Foundation

/// A travel period the user is in (or planning). When a trip is **active**, ingestion can tag
/// transactions to it and the Home screen can switch into "trip mode" (showing trip spend instead of
/// the all-time view). A trip is a pure value type — integer minor units throughout, no FX hidden
/// inside it — so it is offline-first and trivially testable.
///
/// `homeCurrencyCode` is the user's base currency at the time of the trip (for converting foreign spend
/// back home in reports); `tripCurrencyCode` is the destination currency. Conversion is always explicit
/// via `FXConverter` + a stored `ExchangeRate`; the trip itself never converts.
public struct Trip: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    /// Destination currency (what the user spends on the trip), ISO code.
    public var tripCurrencyCode: String
    /// The user's home currency at trip time, ISO code (for "back home" reporting).
    public var homeCurrencyCode: String
    /// Inclusive travel window. A transaction whose date falls in here is "on this trip".
    public var startDate: Date
    public var endDate: Date
    /// Optional total budget for the trip, in the TRIP currency. `nil` = no budget set (free users can
    /// still run trip mode without a budget; the budget/allowance figures are Premium — see `TripBudget`).
    public var budgetMinor: Int64?
    /// Premium: a per-day allowance, in the TRIP currency. `nil` = derive from `budgetMinor / days`.
    public var dailyAllowanceMinor: Int64?
    /// How this trip came to exist — manual or auto-detected (task 91). Display + dedupe signal.
    public var detection: Detection
    public let createdAt: Date

    public enum Detection: String, Codable, Sendable {
        case manual
        case auto
    }

    public init(
        id: UUID = UUID(),
        name: String,
        tripCurrencyCode: String,
        homeCurrencyCode: String,
        startDate: Date,
        endDate: Date,
        budgetMinor: Int64? = nil,
        dailyAllowanceMinor: Int64? = nil,
        detection: Detection = .manual,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.tripCurrencyCode = tripCurrencyCode.uppercased()
        self.homeCurrencyCode = homeCurrencyCode.uppercased()
        self.startDate = startDate
        self.endDate = endDate
        self.budgetMinor = budgetMinor
        self.dailyAllowanceMinor = dailyAllowanceMinor
        self.detection = detection
        self.createdAt = createdAt
    }

    /// The trip's spending currency, resolved with its known scale.
    public var tripCurrency: Currency { Currency(code: tripCurrencyCode) }
    /// The user's home currency, resolved with its known scale.
    public var homeCurrency: Currency { Currency(code: homeCurrencyCode) }

    /// Inclusive date span, clamped so start ≤ end.
    public var dateRange: ClosedRange<Date> {
        startDate <= endDate ? startDate...endDate : endDate...startDate
    }

    /// Whether `date` falls inside the trip window. FX-01/FX-22: compare on **day** boundaries in the
    /// report calendar, not raw instants — otherwise a trip whose `endDate` is stored at midnight excludes
    /// every transaction later that same day (and `isActive` is true only for the exact start instant).
    public func covers(_ date: Date, calendar: Calendar = ReportingService.reportCalendar) -> Bool {
        let lo = calendar.startOfDay(for: dateRange.lowerBound)
        let hi = calendar.startOfDay(for: dateRange.upperBound)
        let d = calendar.startOfDay(for: date)
        return d >= lo && d <= hi
    }

    /// Whether the trip is active at `now` (inside its window, day-inclusive).
    public func isActive(at now: Date = Date()) -> Bool { covers(now) }

    /// Total whole days the trip spans, inclusive (min 1), in the report calendar.
    public func dayCount(calendar: Calendar = ReportingService.reportCalendar) -> Int {
        let start = calendar.startOfDay(for: dateRange.lowerBound)
        let end = calendar.startOfDay(for: dateRange.upperBound)
        let days = calendar.dateComponents([.day], from: start, to: end).day ?? 0
        return max(1, days + 1)
    }

    /// Days elapsed from the trip start up to and including `now`. **0 before the trip starts** (a
    /// planned/future trip hasn't begun, so no day has elapsed — FX-17), then clamped to [1, dayCount]
    /// once on the trip. Used to pace the daily allowance ("you're on day 3 of 7").
    public func daysElapsed(now: Date = Date(), calendar: Calendar = ReportingService.reportCalendar) -> Int {
        let start = calendar.startOfDay(for: dateRange.lowerBound)
        let today = calendar.startOfDay(for: now)
        // Before departure: nothing has elapsed. Returning 1 here (the old behaviour) made a not-yet-started
        // trip look like it were on day 1, so paced-allowance/average-per-day showed pressure before travel.
        if today < start { return 0 }
        let day = calendar.startOfDay(for: min(max(now, dateRange.lowerBound), dateRange.upperBound))
        let elapsed = (calendar.dateComponents([.day], from: start, to: day).day ?? 0) + 1
        return min(max(1, elapsed), dayCount(calendar: calendar))
    }
}
