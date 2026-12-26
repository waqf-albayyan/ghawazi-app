// SH-016 — idle/grace auto-relock policy.
// The SwiftUI scene-phase wiring can't be asserted headlessly, so (mirroring PrivacyBlurTests) these pin
// the pure rule that decides *whether* a return-to-foreground must re-arm the lock: a brief switch under
// the grace window stays unlocked; a walk-away at/over the window re-locks.
import XCTest
@testable import Ghawazi

final class AppLockGracePolicyTests: XCTestCase {

    func testNeverBackgroundedDoesNotRelock() {
        // No timestamp this session (cold-launch locking is handled by AppLockService.init, not here).
        XCTAssertFalse(AppLockGracePolicy.shouldRelock(backgroundedAt: nil, now: Date()))
    }

    func testBriefSwitchUnderGraceDoesNotRelock() {
        let now = Date()
        let backgrounded = now.addingTimeInterval(-(AppLockGracePolicy.defaultGrace - 5))
        XCTAssertFalse(AppLockGracePolicy.shouldRelock(backgroundedAt: backgrounded, now: now))
    }

    func testAwayPastGraceRelocks() {
        let now = Date()
        let backgrounded = now.addingTimeInterval(-(AppLockGracePolicy.defaultGrace + 5))
        XCTAssertTrue(AppLockGracePolicy.shouldRelock(backgroundedAt: backgrounded, now: now))
    }

    func testAwayExactlyAtGraceRelocks() {
        // Boundary: at the window edge we re-lock (>= grace), so the window never silently extends.
        let now = Date()
        let backgrounded = now.addingTimeInterval(-AppLockGracePolicy.defaultGrace)
        XCTAssertTrue(AppLockGracePolicy.shouldRelock(backgroundedAt: backgrounded, now: now))
    }

    func testZeroGraceAlwaysRelocks() {
        // With a zero window the behavior collapses back to the pre-SH-016 "relock on every background".
        let now = Date()
        XCTAssertTrue(AppLockGracePolicy.shouldRelock(backgroundedAt: now, now: now, grace: 0))
    }
}
