// S22 — pure model for the "Clear history" 10-second confirmation countdown. Apple-UI-free and
// deterministic so the tick/threshold logic is unit-testable without SwiftUI timing.
import Foundation

public enum ClearHistoryCountdown {
    /// Seconds the user must wait (and may cancel within) before the erase fires.
    public static let totalSeconds = 10

    /// One tick: returns the next remaining value, clamped at 0.
    public static func tick(_ remaining: Int) -> Int { max(0, remaining - 1) }

    /// True once the countdown has fully elapsed and the erase should run.
    public static func shouldFire(_ remaining: Int) -> Bool { remaining <= 0 }
}
