// SEC-311 — clock-rollback detection for time-gated logic (notably HawlClock zakat cycles).
//
// Persists a **monotonic high-water timestamp**: the latest wall-clock time the app has ever trusted.
// The mark only ever moves forward. On a later read, if the device's wall clock reports a `now` that is
// earlier than the stored high-water (by more than a small skew), the clock has been rolled back and
// `now` is not trustworthy for time-gated decisions. Callers feed the high-water mark into
// `HawlClock`'s now-dependent entry points, which then fall back to the last trusted time rather than a
// rolled-back device clock.
//
// Offline-first and never-crash by design: no network, no throwing. An absent mark simply means "no
// reference yet", so nothing is treated as suspect and behavior is unchanged. UserDefaults reads/writes
// are thread-safe, so this store carries no isolation of its own.
import Foundation

public final class ClockHighWaterStore: @unchecked Sendable {

    private let defaults: UserDefaults
    nonisolated static let storageKey = "ghawazi.clockHighWater"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The persisted monotonic high-water timestamp, or `nil` if none has been recorded yet.
    public var highWaterMark: Date? {
        Self.load(defaults: defaults)
    }

    /// Advance the high-water mark to include `now` — it never moves backward — then return the trusted
    /// reference. Call on trusted foreground reads so the mark tracks real elapsed time. A rolled-back
    /// `now` (earlier than the current mark) leaves the mark untouched and returns the existing mark.
    @discardableResult
    public func advance(now: Date = Date()) -> Date {
        let current = Self.load(defaults: defaults)
        let next = max(current ?? now, now)
        if next != current {
            defaults.set(next.timeIntervalSince1970, forKey: Self.storageKey)
        }
        return next
    }

    /// Read the saved high-water mark without advancing it (and without a live instance). `nil` on a
    /// missing/never-set value.
    nonisolated public static func load(defaults: UserDefaults = .standard) -> Date? {
        let t = defaults.double(forKey: storageKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }
}
