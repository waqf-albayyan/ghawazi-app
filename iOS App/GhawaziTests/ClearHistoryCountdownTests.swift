// S22 — pure tests for the "Clear history" 10-second confirmation countdown model. No async, no
// SwiftUI timing: just the deterministic tick/threshold arithmetic the view drives.
import XCTest
@testable import Ghawazi

final class ClearHistoryCountdownTests: XCTestCase {

    func testTotalSecondsIsTen() {
        XCTAssertEqual(ClearHistoryCountdown.totalSeconds, 10)
    }

    func testTickWalksTenToZeroAndClamps() {
        var remaining = ClearHistoryCountdown.totalSeconds
        var sequence: [Int] = [remaining]
        while remaining > 0 {
            remaining = ClearHistoryCountdown.tick(remaining)
            sequence.append(remaining)
        }
        XCTAssertEqual(sequence, [10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0])
        // Ticking past zero stays at zero (never goes negative).
        XCTAssertEqual(ClearHistoryCountdown.tick(0), 0)
    }

    func testShouldFireOnlyAtZeroOrBelow() {
        XCTAssertTrue(ClearHistoryCountdown.shouldFire(0))
        XCTAssertFalse(ClearHistoryCountdown.shouldFire(1))
        XCTAssertFalse(ClearHistoryCountdown.shouldFire(7))
        XCTAssertFalse(ClearHistoryCountdown.shouldFire(ClearHistoryCountdown.totalSeconds))
    }
}
