// PE-081 — foreground-refresh debounce policy.
// The SwiftUI scene-phase wiring in RootTabView can't be asserted headlessly, so (mirroring
// AppLockGracePolicyTests) these pin the pure rule that decides *whether* a return-to-foreground triggers
// the coalesced refresh: a `.active` within the debounce window of the last refresh is a no-op, while a
// forced (cold-launch) pass and the first refresh of a session always proceed. This prevents the
// cold-launch back-to-back `.active` stampede that previously spawned four full-table/network Tasks each
// time.
import XCTest
@testable import Ghawazi

final class ForegroundRefreshPolicyTests: XCTestCase {

    private let debounce: TimeInterval = 2

    func testForceAlwaysRefreshes() {
        // The cold-launch `.task` forces a refresh regardless of any prior timestamp/window.
        let now = Date()
        let recent = now.addingTimeInterval(-0.1)
        XCTAssertTrue(ForegroundRefreshPolicy.shouldRefresh(last: recent, now: now, debounce: debounce, force: true))
    }

    func testFirstRefreshOfSessionProceeds() {
        // No prior refresh this session → proceed.
        XCTAssertTrue(ForegroundRefreshPolicy.shouldRefresh(last: nil, now: Date(), debounce: debounce, force: false))
    }

    func testRepeatWithinWindowIsCoalesced() {
        // A second `.active` half a second after the last refresh is collapsed into a no-op.
        let now = Date()
        let last = now.addingTimeInterval(-0.5)
        XCTAssertFalse(ForegroundRefreshPolicy.shouldRefresh(last: last, now: now, debounce: debounce, force: false))
    }

    func testAtDebounceBoundaryRefreshes() {
        // Boundary: exactly at the window edge we refresh (>= debounce), so the window never silently extends.
        let now = Date()
        let last = now.addingTimeInterval(-debounce)
        XCTAssertTrue(ForegroundRefreshPolicy.shouldRefresh(last: last, now: now, debounce: debounce, force: false))
    }

    func testPastWindowRefreshes() {
        let now = Date()
        let last = now.addingTimeInterval(-(debounce + 1))
        XCTAssertTrue(ForegroundRefreshPolicy.shouldRefresh(last: last, now: now, debounce: debounce, force: false))
    }
}
