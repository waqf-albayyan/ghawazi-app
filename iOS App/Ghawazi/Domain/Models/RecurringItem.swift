// Optional model for recurring bills/subscriptions/installments and their due schedule.
import Foundation

/// How often a recurring item falls due. String raw values are fixed — changing them breaks
/// persisted data.
public enum RecurrenceFrequency: String, Codable, Hashable, Sendable, CaseIterable {
    case weekly    = "weekly"
    case biweekly  = "biweekly"
    case monthly   = "monthly"
    case quarterly = "quarterly"
    case yearly    = "yearly"

    /// The date one period after `date`, via calendar arithmetic so month/quarter/year lengths vary
    /// correctly (e.g. a monthly bill on Jan 31 lands on the right day in February).
    public func nextDate(after date: Date, calendar: Calendar = .current) -> Date {
        let component: Calendar.Component
        let value: Int
        switch self {
        case .weekly:    component = .day;   value = 7
        case .biweekly:  component = .day;   value = 14
        case .monthly:   component = .month; value = 1
        case .quarterly: component = .month; value = 3
        case .yearly:    component = .year;  value = 1
        }
        return calendar.date(byAdding: component, value: value, to: date) ?? date
    }
}

/// NF-095 — Lunar (Hijri) recurrence cadence for bills, salary, rent, and charity commitments that
/// recur on the Islamic calendar (e.g. a salary paid every Hijri month, an annual zakat/sadaqah due
/// on the same Hijri date each year).
///
/// Kept as a SEPARATE value type rather than adding cases to `RecurrenceFrequency`, because several
/// other files switch exhaustively over that enum without a `default` — extending it there would
/// break their compile. Mirroring the pattern `SpendingEnvelope` already uses, this opt-in override
/// lives on `RecurringItem.hijriRecurrence` and, when present, supersedes the Gregorian `frequency`
/// for advancing the schedule.
///
/// Storage stays Gregorian-anchored: `nextDueDate` remains a plain `Date`. Only the *arithmetic* that
/// moves it forward is performed in the Hijri calendar, so backups/sync payloads are unchanged and
/// fully offline.
public enum HijriRecurrence: String, Codable, Hashable, Sendable, CaseIterable {
    /// One Hijri (lunar) month after the current occurrence.
    case hijriMonthly = "hijriMonthly"
    /// One Hijri (lunar) year after the current occurrence.
    case hijriYearly  = "hijriYearly"

    /// The Gregorian `Date` one Hijri period after `date`, computed in the Umm al-Qura Hijri calendar
    /// (`HawlClock.hijriCalendar`) so lunar-month/year lengths are honored. Falls back to `date`
    /// unchanged if the calendar cannot produce a result.
    public func nextDate(after date: Date, calendar: Calendar = HawlClock.hijriCalendar) -> Date {
        let component: Calendar.Component
        switch self {
        case .hijriMonthly: component = .month
        case .hijriYearly:  component = .year
        }
        return calendar.date(byAdding: component, value: 1, to: date) ?? date
    }
}

/// A recurring obligation — a subscription, bill, or installment — and when it next falls due.
///
/// `direction` is usually `.debit` (a bill you pay) but `.credit` supports recurring income such as
/// salary; the "due" total counts only outgoing (debit) items. `nextDueDate` advances one period at a
/// time as occurrences are paid/recorded (see `advancedToNextOccurrence`). `isActive` lets a user
/// pause an item without losing it.
public struct RecurringItem: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var amount: Money
    public var frequency: RecurrenceFrequency
    public var direction: TransactionDirection
    public var accountId: UUID?
    public var categoryId: UUID?
    public var nextDueDate: Date
    /// Task 30 — when a free trial converts to a paid charge. `nil` for items with no trial. Additive
    /// optional so older backups/sync payloads still decode (`decodeIfPresent`).
    public var trialEndDate: Date?
    /// NF-095 — when set, the schedule advances by a Hijri (lunar) cadence instead of the Gregorian
    /// `frequency`. `nil` for ordinary Gregorian items. Additive optional so older backups/sync
    /// payloads decode unchanged (synthesized `Codable` treats a missing key as `nil`).
    public var hijriRecurrence: HijriRecurrence?
    public var isActive: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        amount: Money,
        frequency: RecurrenceFrequency,
        direction: TransactionDirection = .debit,
        accountId: UUID? = nil,
        categoryId: UUID? = nil,
        nextDueDate: Date,
        trialEndDate: Date? = nil,
        hijriRecurrence: HijriRecurrence? = nil,
        isActive: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.amount = amount
        self.frequency = frequency
        self.direction = direction
        self.accountId = accountId
        self.categoryId = categoryId
        self.nextDueDate = nextDueDate
        self.trialEndDate = trialEndDate
        self.hijriRecurrence = hijriRecurrence
        self.isActive = isActive
        self.createdAt = createdAt
    }

    /// Active and due on or before `date` (overdue included).
    public func isDue(by date: Date) -> Bool {
        isActive && nextDueDate <= date
    }

    /// Whole days from `now` until the next occurrence; negative when overdue.
    public func daysUntilDue(from now: Date = Date(), calendar: Calendar = .current) -> Int {
        let start = calendar.startOfDay(for: now)
        let due = calendar.startOfDay(for: nextDueDate)
        return calendar.dateComponents([.day], from: start, to: due).day ?? 0
    }

    /// `true` when this item rolls forward on a Hijri (lunar) cadence (NF-095) rather than the
    /// Gregorian `frequency`.
    public var usesHijriRecurrence: Bool { hijriRecurrence != nil }

    /// A copy whose `nextDueDate` is moved to the following occurrence — used once an occurrence is
    /// paid/recorded, so the schedule rolls forward without creating a new item.
    ///
    /// When `hijriRecurrence` is set (NF-095) the next date is computed in the Hijri calendar; the
    /// passed `calendar` is only used for the Gregorian path so existing callers are unaffected.
    public func advancedToNextOccurrence(calendar: Calendar = .current) -> RecurringItem {
        var copy = self
        copy.nextDueDate = projectedNextDueDate(calendar: calendar)
        return copy
    }

    /// NF-095 — the Gregorian `Date` of the occurrence that follows `nextDueDate`, without mutating
    /// the item. Honors the Hijri override when present. Useful for previewing the upcoming schedule
    /// (e.g. "next 3 due dates") in list/detail views.
    public func projectedNextDueDate(calendar: Calendar = .current) -> Date {
        nextOccurrence(after: nextDueDate, calendar: calendar)
    }

    func nextOccurrence(after date: Date, calendar: Calendar) -> Date {
        if let hijri = hijriRecurrence {
            return hijri.nextDate(after: date)
        }
        return frequency.nextDate(after: date, calendar: calendar)
    }

    /// Walk the same sequence as a succession of paid occurrences. The upper limit
    /// admits over 300 years of weekly bills but bounds malformed imported dates.
    func occurrences(through horizon: Date, calendar: Calendar, limit: Int = 16_384) -> [Date] {
        var dates: [Date] = []
        var cursor = nextDueDate
        while cursor <= horizon && dates.count < limit {
            dates.append(cursor)
            let next = nextOccurrence(after: cursor, calendar: calendar)
            guard next > cursor else { break }
            cursor = next
        }
        return dates
    }
}
