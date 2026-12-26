// What-leaves-my-phone ledger store (Task 107). Append-only, on-device, bounded.
//
// Every egress choke point in the app calls `record(...)`; the Settings "What leaves my phone" screen
// reads `events()`. The ledger is the single honest, user-auditable answer to the trust question.
//
// DESIGN
//  • Persisted as JSON in UserDefaults (matches the app's lightweight-store convention; no schema).
//  • `@unchecked Sendable` with an `NSLock`, like `Telemetry`, so the UI and the background ingestion
//    path can both append safely to one shared log.
//  • Bounded to `maxEvents` newest entries so the log can't grow without limit.
//  • `nonisolated` read accessor mirrors the FeatureFlags pattern for off-main-actor callers.
import Foundation

/// Append-only, on-device record of data egress events. Never transmits anything itself.
public final class DataEgressLedger: @unchecked Sendable {

    /// UserDefaults key for the serialized event array.
    nonisolated public static let storageKey = "ghawazi.privacy.egressLedger"

    /// Keep at most this many newest events (privacy + bounded storage). Older entries roll off.
    public static let maxEvents = 500

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Append one egress event, trimming the log to `maxEvents` newest entries.
    ///
    /// Trimming is by date, not insertion order: a caller may pass an arbitrary `date:`
    /// (backfill, clock skew), so we sort ascending and drop the lowest-date entries first,
    /// guaranteeing `maxEvents` always retains the chronologically newest events.
    public func record(_ event: DataEgressEvent) {
        lock.lock(); defer { lock.unlock() }
        var all = decode()
        all.append(event)
        if all.count > Self.maxEvents {
            all.sort { $0.date < $1.date }
            all.removeFirst(all.count - Self.maxEvents)
        }
        encode(all)
    }

    /// Convenience: record an egress with a kind and optional descriptors.
    public func record(
        _ kind: DataEgressKind,
        detail: String? = nil,
        destination: String? = nil,
        date: Date = Date()
    ) {
        record(DataEgressEvent(kind: kind, date: date, detail: detail, destination: destination))
    }

    /// All events, newest first.
    public func events() -> [DataEgressEvent] {
        lock.lock(); defer { lock.unlock() }
        return decode().sorted { $0.date > $1.date }
    }

    /// Distinct kinds that have ever been recorded (for a compact summary).
    public func recordedKinds() -> Set<DataEgressKind> {
        Set(events().map(\.kind))
    }

    /// True when nothing has ever left the device — the default, privacy-positive state.
    public var isEmpty: Bool { events().isEmpty }

    /// Clear the ledger (e.g. right-to-erasure). Idempotent.
    public func clear() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: Self.storageKey)
    }

    // MARK: - SH-041 Age-based pruning

    /// Remove all events whose date is strictly older than `date`.
    ///
    /// The `date` parameter is always used as the cutoff — `Date()` is **never** called here so
    /// that callers (including the privacy dashboard and tests) can supply a fixed reference point.
    /// Thread-safe (acquires the internal lock).
    public func pruneOlderThan(_ date: Date) {
        lock.lock(); defer { lock.unlock() }
        let kept = decode().filter { $0.date >= date }
        encode(kept)
    }

    /// Convenience: remove events older than `daysBack` days relative to `now`.
    ///
    /// Defaults mirror the 90-day drift TTL. Passes the computed cutoff to `pruneOlderThan(_:)`
    /// so the core logic stays wall-clock-free and fully testable with fixed dates.
    ///
    /// If the calendar cannot compute the cutoff, this fails safe by pruning nothing rather
    /// than defaulting the cutoff to `now` (which would drop the entire ledger).
    public func prune(daysBack: Int = 90, now: Date = Date()) {
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -daysBack, to: now) else { return }
        pruneOlderThan(cutoff)
    }

    /// Read the ledger without a live instance — for off-main-actor callers (background ingestion path).
    nonisolated public static func persistedEvents(defaults: UserDefaults = .standard) -> [DataEgressEvent] {
        guard let data = defaults.data(forKey: storageKey),
              let events = try? JSONDecoder().decode([DataEgressEvent].self, from: data) else { return [] }
        return events.sorted { $0.date > $1.date }
    }

    // MARK: - Persistence (caller holds lock)

    private func decode() -> [DataEgressEvent] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let events = try? JSONDecoder().decode([DataEgressEvent].self, from: data) else { return [] }
        return events
    }

    private func encode(_ events: [DataEgressEvent]) {
        guard let data = try? JSONEncoder().encode(events) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
