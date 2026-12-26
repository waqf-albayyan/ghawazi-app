// Islamic finance — the hawl (one full lunar year of wealth above nisab) clock and its reminder dates.
import Foundation

/// Computes the **hawl**: zakat falls due once wealth has stayed above the nisab for one full lunar
/// (Hijri) year. The clock starts the day wealth first crossed the nisab; when a full Hijri year has
/// elapsed, zakat is due and the clock rolls forward to the next year.
///
/// Pure and `Sendable` — no storage, no Apple-UI — so it is trivially testable and reusable on Android.
/// All date math uses an **Umm al-Qura Hijri calendar pinned to Asia/Muscat**, so the due date is a
/// real lunar-year span (≈ 354 days), not a 365-day approximation, and it agrees with the rest of the
/// app's time-zone discipline (mirrors `ReportingService.reportCalendar`).
public struct HawlClock: Sendable {

    public init() {}

    /// The Hijri calendar the hawl is measured in: Umm al-Qura (Oman/Gulf official), Asia/Muscat.
    public static let hijriCalendar: Calendar = {
        var c = Calendar(identifier: .islamicUmmAlQura)
        c.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .gmt
        return c
    }()

    /// The date one full Hijri year after `start` — the date zakat becomes due for a hawl that began on
    /// `start`. Falls back to a 354-day span only if the calendar can't add a year (it always can).
    public func dueDate(start: Date, calendar: Calendar = HawlClock.hijriCalendar) -> Date {
        calendar.date(byAdding: .year, value: 1, to: start)
            ?? start.addingTimeInterval(354 * 86_400)
    }

    // MARK: - SEC-311 — clock-rollback hardening
    //
    // Zakat gating is `now`-driven, so a rolled-back device clock could hide a due hawl (or reset a
    // countdown). The now-dependent entry points below accept an optional `highWater`: the last wall-clock
    // time the app ever trusted, persisted by `ClockHighWaterStore`. When the device reports a `now`
    // earlier than that mark by more than `clockRollbackSkew`, the clock is suspect and we fall back to the
    // last trusted time instead of the rolled-back device clock. `highWater == nil` (no reference yet, or
    // callers that don't gate on it) preserves the original behavior exactly — offline-first, never crash.

    /// How far the device clock may read *behind* the persisted high-water mark before it is treated as
    /// rolled back. A small tolerance absorbs benign NTP/timezone jitter without flagging it.
    public static let clockRollbackSkew: TimeInterval = 5 * 60

    /// The time to trust for hawl gating. If `now` is suspect — earlier than `highWater` by more than the
    /// skew — return the last trusted time (`highWater`) rather than the rolled-back device clock. With no
    /// high-water reference the device clock is used unchanged. Pure: the mark itself is owned by
    /// `ClockHighWaterStore`.
    public func trustedNow(_ now: Date, highWater: Date?) -> Date {
        guard let highWater, now < highWater.addingTimeInterval(-Self.clockRollbackSkew) else { return now }
        return highWater
    }

    /// Whether a full hawl has elapsed by `now` for a clock that started on `start`. Pass `highWater` (see
    /// SEC-311 note) to reject a rolled-back clock; on suspicion this degrades to the last trusted time, so
    /// a backwards clock can never falsely report a hawl as *not yet complete*.
    public func isComplete(
        start: Date,
        now: Date = Date(),
        highWater: Date? = nil,
        calendar: Calendar = HawlClock.hijriCalendar
    ) -> Bool {
        trustedNow(now, highWater: highWater) >= dueDate(start: start, calendar: calendar)
    }

    /// Whole days remaining until zakat is due (0 once due/overdue). `nil` is never returned — an
    /// already-due hawl reports `0` so the UI shows "due now" rather than a negative countdown. Pass
    /// `highWater` (see SEC-311 note) so a rolled-back clock can't inflate the countdown.
    public func daysUntilDue(
        start: Date,
        now: Date = Date(),
        highWater: Date? = nil,
        calendar: Calendar = HawlClock.hijriCalendar
    ) -> Int {
        let effectiveNow = trustedNow(now, highWater: highWater)
        let due = dueDate(start: start, calendar: calendar)
        guard due > effectiveNow else { return 0 }
        let days = calendar.dateComponents([.day], from: effectiveNow, to: due).day ?? 0
        return max(0, days)
    }

    /// The reminder dates leading up to the due date — used to schedule local notifications (no network).
    /// Returns the offsets that are still in the future relative to `now`, soonest first, always
    /// including the due date itself. Defaults to a 30-day and 7-day heads-up plus the due day.
    public func reminderDates(
        start: Date,
        now: Date = Date(),
        leadDays: [Int] = [30, 7],
        calendar: Calendar = HawlClock.hijriCalendar
    ) -> [Date] {
        let due = dueDate(start: start, calendar: calendar)
        var dates: [Date] = []
        for lead in leadDays.sorted(by: >) {
            if let d = calendar.date(byAdding: .day, value: -lead, to: due), d > now {
                dates.append(d)
            }
        }
        if due > now { dates.append(due) }
        return dates.sorted()
    }

    /// Roll a completed hawl forward: the start date of the *next* hawl after a due date has passed.
    /// Advances by whole Hijri years until the resulting due date is in the future, so a clock that was
    /// ignored for several years lands on the correct upcoming cycle rather than the first missed one.
    public func nextCycleStart(
        start: Date,
        now: Date = Date(),
        highWater: Date? = nil,
        calendar: Calendar = HawlClock.hijriCalendar
    ) -> Date {
        // SEC-311: advance only against a trusted time, so a rolled-back clock can't drag the cycle
        // backwards to a stale year.
        let now = trustedNow(now, highWater: highWater)
        var cycleStart = start
        var due = dueDate(start: cycleStart, calendar: calendar)
        // Bound the loop defensively (Hijri years are ≥ 354 days, so this terminates quickly).
        var guardCount = 0
        while due <= now, guardCount < 10_000 {
            cycleStart = due
            due = dueDate(start: cycleStart, calendar: calendar)
            guardCount += 1
        }
        return cycleStart
    }

    // MARK: - NF-088 — wire the hawl reminders into local notifications
    //
    // `reminderDates(start:)` already produces the 30/7/0-day Hijri-anchored fire dates, but until now
    // nothing turned them into schedulable alerts. The pieces below close that gap **deterministically
    // and offline-only** (local `UNCalendarNotificationTrigger`s — no network), so the user is actually
    // told zakat is coming due.
    //
    // Opt-in routing note (mirrors NF-049/NF-055): `AlertKind` is switched exhaustively with no
    // `default` in two hub files this module may not edit (`NotificationPreferences.isEnabled` and
    // `NotificationService.isEnabled`). Adding a dedicated `.hawlDue` / `.zakatReminder` case there would
    // break their compilation, so — exactly as the account-guard alerts already do — these decisions ride
    // the closest existing opt-in bucket (`.plannedPaymentReminder`, a date-anchored "something is due"
    // reminder) while staying user-distinguishable via their own `hawl.`/`zakat.` id prefixes and their
    // own title/body keys. A dedicated AlertKind + Settings toggle is the ideal end state and is reported
    // in `hubNeeds`.

    /// Which heads-up a single hawl reminder is — used to pick the localized copy and a stable id band so
    /// the same milestone never re-schedules twice.
    public enum HawlReminderLead: String, CaseIterable, Sendable, Hashable {
        case thirtyDay  // 30-day heads-up
        case sevenDay   // 7-day heads-up
        case due        // the hawl due date itself

        /// Maps a lead-day offset (days *before* the due date) to its band; `0` is the due date itself.
        /// Anything else is treated as a generic heads-up keyed by its day count.
        static func classify(daysBeforeDue: Int) -> HawlReminderLead {
            switch daysBeforeDue {
            case 0:  return .due
            case 7:  return .sevenDay
            case 30: return .thirtyDay
            default: return daysBeforeDue >= 30 ? .thirtyDay : .sevenDay
            }
        }
    }

    /// One scheduled-able hawl reminder: when it should fire and which milestone it marks. Pure value
    /// type (no Apple-UI), so the same list is reusable on Android.
    public struct HawlReminder: Equatable, Sendable, Identifiable {
        /// The hawl due date this reminder counts down to (lets the caller render an exact Hijri date).
        public let dueDate: Date
        /// When the notification should fire.
        public let fireDate: Date
        /// Which heads-up this is.
        public let lead: HawlReminderLead
        /// A stable identifier, unique per (due-date, lead) so re-running the scheduler is idempotent and
        /// never double-fires the same milestone.
        public var id: String {
            "hawl.\(lead.rawValue).\(Int(dueDate.timeIntervalSince1970))"
        }

        public init(dueDate: Date, fireDate: Date, lead: HawlReminderLead) {
            self.dueDate = dueDate
            self.fireDate = fireDate
            self.lead = lead
        }
    }

    /// The future hawl reminders for a clock started on `start`, classified by milestone. Built on top of
    /// `reminderDates` so the date math stays in one place; only dates still ahead of `now` are returned,
    /// soonest first.
    public func reminders(
        start: Date,
        now: Date = Date(),
        leadDays: [Int] = [30, 7],
        calendar: Calendar = HawlClock.hijriCalendar
    ) -> [HawlReminder] {
        let due = dueDate(start: start, calendar: calendar)
        return reminderDates(start: start, now: now, leadDays: leadDays, calendar: calendar).map { fire in
            let daysBefore = max(0, calendar.dateComponents([.day], from: fire, to: due).day ?? 0)
            return HawlReminder(
                dueDate: due,
                fireDate: fire,
                lead: HawlReminderLead.classify(daysBeforeDue: daysBefore)
            )
        }
    }

    /// A Hijri (Umm al-Qura, Asia/Muscat) presentation string for the due date — used as a notification
    /// body argument so the user reads the obligation date in the calendar the hawl is actually measured
    /// in, regardless of the device locale's default calendar.
    public func dueDateDisplay(_ due: Date, locale: Locale = .current) -> String {
        let f = DateFormatter()
        f.calendar = HawlClock.hijriCalendar
        f.timeZone = HawlClock.hijriCalendar.timeZone
        f.locale = locale
        f.dateStyle = .long
        f.timeStyle = .none
        return f.string(from: due)
    }

    /// The **decision builder** NF-088 asks for: turns the upcoming hawl reminders into localizable
    /// `AlertDecision`s ready for `NotificationService.schedule(_:at:)`. Deterministic, offline-only.
    ///
    /// `nisabAboveStillHolds` lets the caller suppress reminders once wealth has dropped back below the
    /// nisab (the hawl resets in that case, so a stale reminder would be wrong); default `true` keeps the
    /// builder pure for callers that gate elsewhere.
    public func reminderDecisions(
        start: Date,
        now: Date = Date(),
        nisabAboveStillHolds: Bool = true,
        leadDays: [Int] = [30, 7],
        locale: Locale = .current,
        calendar: Calendar = HawlClock.hijriCalendar
    ) -> [AlertDecision] {
        guard nisabAboveStillHolds else { return [] }
        return reminders(start: start, now: now, leadDays: leadDays, calendar: calendar).map { reminder in
            let dueString = dueDateDisplay(reminder.dueDate, locale: locale)
            switch reminder.lead {
            case .due:
                return AlertDecision(
                    kind: .plannedPaymentReminder, // opt-in routing — see note above
                    id: reminder.id,
                    titleKey: "notif.zakat.due.title",
                    bodyKey: "notif.zakat.due.body",
                    bodyArguments: [dueString]
                )
            case .sevenDay, .thirtyDay:
                let days = reminder.lead == .sevenDay ? 7 : 30
                return AlertDecision(
                    kind: .plannedPaymentReminder, // opt-in routing — see note above
                    id: reminder.id,
                    titleKey: "notif.hawl.upcoming.title",
                    bodyKey: "notif.hawl.upcoming.body",
                    bodyArguments: [String(days), dueString]
                )
            }
        }
    }
}

#if canImport(UserNotifications)
import UserNotifications

extension HawlClock {
    /// The **scheduler hook** NF-088 asks for, expressed without editing the notification hub: pairs each
    /// hawl `AlertDecision` with a calendar trigger that fires on its reminder date, so a thin
    /// `NotificationService` convenience (reported in `hubNeeds`) can loop
    /// `await schedule(decision, at: trigger)`. Past-due fire dates are dropped (a calendar trigger can't
    /// fire in the past). Calendar/time-zone match the Hijri clock so the local fire time is correct.
    ///
    /// Returned in (decision, trigger) pairs rather than scheduled here directly, because `HawlClock` is
    /// storage-/permission-free by design; the caller owns `UNUserNotificationCenter` and the opt-in gate.
    public func reminderSchedule(
        start: Date,
        now: Date = Date(),
        nisabAboveStillHolds: Bool = true,
        leadDays: [Int] = [30, 7],
        locale: Locale = .current,
        calendar: Calendar = HawlClock.hijriCalendar
    ) -> [(decision: AlertDecision, trigger: UNCalendarNotificationTrigger)] {
        let decisions = reminderDecisions(
            start: start,
            now: now,
            nisabAboveStillHolds: nisabAboveStillHolds,
            leadDays: leadDays,
            locale: locale,
            calendar: calendar
        )
        let dates = reminders(start: start, now: now, leadDays: leadDays, calendar: calendar)
        // `reminderDecisions` and `reminders` derive from the same source list, so they align 1:1.
        return zip(decisions, dates).compactMap { decision, reminder in
            guard reminder.fireDate > now else { return nil }
            let components = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute],
                from: reminder.fireDate
            )
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            return (decision, trigger)
        }
    }
}
#endif
