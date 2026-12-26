// Task 84 — pure, idempotent EventKit sync planning.
//
// Turning upcoming bills into calendar reminders has one trap: re-running the sync must UPDATE the same
// events rather than create duplicates. We solve that purely — each event gets a STABLE external
// identifier derived from the source id + its due day, so a re-plan yields the same identifiers and the
// writer can match-and-update. Events are all-day at the start of the due day in the report calendar
// (Asia/Muscat), future-only, sorted. The EventKit writer (`CalendarSyncService`) is a thin shell over
// this; the planning — the part with all the logic — needs no entitlement and is fully unit-tested.
import Foundation

/// A bill / recurring item to mirror into the calendar.
public struct CalendarSyncSource: Hashable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let amount: Money
    public let dueDate: Date

    public init(id: UUID, title: String, amount: Money, dueDate: Date) {
        self.id = id
        self.title = title
        self.amount = amount
        self.dueDate = dueDate
    }
}

/// A planned calendar event — a value the EventKit writer turns into an `EKEvent`.
public struct CalendarEventPlan: Hashable, Sendable, Identifiable {
    /// Stable across re-syncs for the same source+due-day, so the writer updates instead of duplicating.
    public let externalIdentifier: String
    public let title: String
    public let notes: String
    /// All-day event date (start of the due day in the report calendar).
    public let date: Date

    public var id: String { externalIdentifier }

    public init(externalIdentifier: String, title: String, notes: String, date: Date) {
        self.externalIdentifier = externalIdentifier
        self.title = title
        self.notes = notes
        self.date = date
    }
}

public struct CalendarSyncPlanner: Sendable {

    /// Namespacing prefix so the app can find/clean up only the events it created.
    public static let identifierPrefix = "ghawazi.bill."

    public init() {}

    /// A stable identifier for a source's event: prefix + source id + the due day (yyyyMMdd in the report
    /// calendar). Including the day means a MOVED due date produces a new identifier (a genuinely
    /// different reminder), while the same bill on the same day always maps to the same event.
    public static func externalIdentifier(
        for source: CalendarSyncSource,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: source.dueDate)
        let day = String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        return "\(identifierPrefix)\(source.id.uuidString).\(day)"
    }

    /// Plan calendar events for the future-due sources, sorted by date then identifier (deterministic).
    /// Past-due sources are skipped — a reminder for a bill that's already due is noise.
    public func plan(
        sources: [CalendarSyncSource],
        from now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,
        locale: Locale = .current
    ) -> [CalendarEventPlan] {
        let isArabic = locale.language.languageCode?.identifier == "ar"
        let todayStart = calendar.startOfDay(for: now)

        return sources
            .filter { calendar.startOfDay(for: $0.dueDate) >= todayStart }
            .map { source in
                let date = calendar.startOfDay(for: source.dueDate)
                let title = isArabic
                    ? "استحقاق: \(source.title)"
                    : "Bill due: \(source.title)"
                // SEC-346: never write the amount into event notes — calendars are frequently shared/synced,
                // which would leak the financial value. Use a non-financial note only.
                let notes = isArabic
                    ? "استحقاق فاتورة — غوازي"
                    : "Bill due — Ghawazi"
                return CalendarEventPlan(
                    externalIdentifier: Self.externalIdentifier(for: source, calendar: calendar),
                    title: title,
                    notes: notes,
                    date: date
                )
            }
            .sorted {
                $0.date != $1.date ? $0.date < $1.date : $0.externalIdentifier < $1.externalIdentifier
            }
    }
}
