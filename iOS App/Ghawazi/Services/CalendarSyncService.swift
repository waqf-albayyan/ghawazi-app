// Task 84 — thin EventKit writer over CalendarSyncPlanner. All the logic is in the (tested, pure)
// planner; this only talks to EKEventStore behind an injectable seam, so it stays testable and compiles
// even before the EventKit usage-description keys are added. The real write needs
// NSCalendarsWriteOnlyAccessUsageDescription (iOS 17 write-only) / NSCalendarsFullAccessUsageDescription
// in Info.plist plus runtime permission (see deferReason).
import Foundation
#if canImport(EventKit)
@preconcurrency import EventKit
#endif

/// Abstracts the calendar backend so the service is unit-testable with no EventKit dependency.
public protocol CalendarWriting: Sendable {
    /// Request write access; returns whether it was granted.
    func requestAccess() async -> Bool
    /// Create-or-update an all-day event for the plan. Implementations match by the plan's
    /// `externalIdentifier` to avoid duplicates on re-sync.
    func upsert(_ plan: CalendarEventPlan) throws
}

public enum CalendarSyncError: Error, Equatable, Sendable {
    case accessDenied
}

/// Drives a `CalendarWriting` backend from planned events. Pure orchestration; returns how many events
/// it wrote so the UI can confirm ("Synced 4 bills").
public struct CalendarSyncService: Sendable {
    private let writer: any CalendarWriting
    private let planner: CalendarSyncPlanner

    public init(writer: any CalendarWriting, planner: CalendarSyncPlanner = CalendarSyncPlanner()) {
        self.writer = writer
        self.planner = planner
    }

    @discardableResult
    public func sync(sources: [CalendarSyncSource], now: Date = Date()) async throws -> Int {
        guard await writer.requestAccess() else { throw CalendarSyncError.accessDenied }
        let plans = planner.plan(sources: sources, from: now)
        for plan in plans { try writer.upsert(plan) }
        return plans.count
    }
}

#if canImport(EventKit)
/// Live EventKit backend. Matches existing events by storing the plan's `externalIdentifier` in the
/// event's `url` (a `ghawazi://bill/<id>` marker) — EKEvent has no first-class external id for
/// app-created events on the default calendar, so we key off `url` and match it exactly, searching a
/// window around the due date to update rather than duplicate. The visible `notes` body carries only the
/// plan text; the marker never accumulates there on re-sync.
public struct EventKitCalendarWriter: CalendarWriting {
    private let store: EKEventStore

    public init(store: EKEventStore = EKEventStore()) {
        self.store = store
    }

    /// Stable marker URL for a plan's external identifier, e.g. `ghawazi://bill/<id>`.
    private static func markerURL(for externalIdentifier: String) -> URL? {
        var components = URLComponents()
        components.scheme = "ghawazi"
        components.host = "bill"
        components.path = "/\(externalIdentifier)"
        return components.url
    }

    public func requestAccess() async -> Bool {
        guard !LocalAcceptancePolicy.isEnabled else { return false }
        return await withCheckedContinuation { continuation in
            if #available(iOS 17.0, *) {
                store.requestWriteOnlyAccessToEvents { granted, _ in continuation.resume(returning: granted) }
            } else {
                store.requestAccess(to: .event) { granted, _ in continuation.resume(returning: granted) }
            }
        }
    }

    public func upsert(_ plan: CalendarEventPlan) throws {
        guard !LocalAcceptancePolicy.isEnabled else { throw CalendarSyncError.accessDenied }
        // SYS-08: key the dedup marker off `event.url` and match it exactly, not a `notes` substring.
        // The old marker (`[externalIdentifier]` appended into `notes`) collided across events sharing a
        // day and re-accumulated in the visible body on every re-sync. Match by URL first, then fall back
        // to the legacy notes marker so events created by the prior implementation are still found and
        // migrated onto the URL key (rather than duplicated).
        let url = Self.markerURL(for: plan.externalIdentifier)
        let legacyMarker = "[\(plan.externalIdentifier)]"
        // SYS-07: bound the all-day window with the Gulf (Asia/Muscat) report calendar, not `Calendar.current`.
        // A device in another timezone otherwise computes a day boundary offset from the one the due date
        // was planned in, so the event lands on the wrong day / the search predicate misses the existing one.
        let dayEnd = ReportingService.reportCalendar.date(byAdding: .day, value: 1, to: plan.date) ?? plan.date
        let predicate = store.predicateForEvents(withStart: plan.date, end: dayEnd, calendars: nil)
        let candidates = store.events(matching: predicate)
        let existing = candidates.first { $0.url == url }
            ?? candidates.first { $0.notes?.contains(legacyMarker) == true }

        let event = existing ?? EKEvent(eventStore: store)
        event.title = plan.title
        event.notes = plan.notes
        event.url = url
        event.isAllDay = true
        event.startDate = plan.date
        event.endDate = dayEnd
        if event.calendar == nil { event.calendar = store.defaultCalendarForNewEvents }
        try store.save(event, span: .thisEvent, commit: true)
    }
}
#endif
