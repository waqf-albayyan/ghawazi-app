// SH-017 — in-session inactivity timeout (opt-in foreground re-lock).
// Done-when: with the lock enabled and a positive window, an idle foregrounded app re-locks after the
// window elapses, while it stays unlocked before then; the window is off by default and persists.
import XCTest
@testable import Ghawazi

@MainActor
final class AppLockInactivityTests: XCTestCase {

    /// Deterministic stand-in for LocalAuthentication (mirrors AppLockServiceTests).
    private final class FakeAuthenticator: BiometricAuthenticator, @unchecked Sendable {
        var available: Bool
        var result: Bool
        init(available: Bool = true, result: Bool = true) {
            self.available = available
            self.result = result
        }
        func canEvaluate() -> Bool { available }
        func authenticate(reason: String) async -> Bool { result }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "applock-inactivity-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Default / off

    func testInactivityOffByDefault() {
        let service = AppLockService(authenticator: FakeAuthenticator(), defaults: defaults)
        XCTAssertEqual(service.inactivityMinutes, 0)
        XCTAssertFalse(service.isInactivityTimeoutEnabled)
        XCTAssertFalse(service.shouldLockForInactivity(now: Date()))
    }

    func testNoteActivityIsNoOpWhenOff() {
        let service = AppLockService(authenticator: FakeAuthenticator(), defaults: defaults)
        service.enable()
        service.noteActivity()
        XCTAssertNil(service.lastActivityAt, "no activity tracking when the inactivity window is 0")
    }

    // MARK: - Persistence

    func testInactivityMinutesPersistAcrossInstances() {
        let first = AppLockService(authenticator: FakeAuthenticator(), defaults: defaults)
        first.enable()
        first.setInactivityMinutes(5)

        let relaunched = AppLockService(authenticator: FakeAuthenticator(), defaults: defaults)
        XCTAssertEqual(relaunched.inactivityMinutes, 5)
    }

    func testSetNegativeClampsToOff() {
        let service = AppLockService(authenticator: FakeAuthenticator(), defaults: defaults)
        service.enable()
        service.setInactivityMinutes(-3)
        XCTAssertEqual(service.inactivityMinutes, 0)
        XCTAssertFalse(service.isInactivityTimeoutEnabled)
    }

    // MARK: - Timeout behavior

    func testStaysUnlockedBeforeWindowElapses() async {
        let service = AppLockService(authenticator: FakeAuthenticator(result: true), defaults: defaults)
        service.enable()
        _ = await service.unlock()
        service.setInactivityMinutes(2)

        let start = Date()
        service.noteActivity(at: start)
        let oneMinuteLater = start.addingTimeInterval(60)   // < 2-minute window

        let shouldLock = service.shouldLockForInactivity(now: oneMinuteLater)
        XCTAssertFalse(shouldLock)
        XCTAssertFalse(service.lockIfInactive(now: oneMinuteLater))
        XCTAssertFalse(service.isLocked)
    }

    func testReLocksAfterWindowElapses() async {
        let service = AppLockService(authenticator: FakeAuthenticator(result: true), defaults: defaults)
        service.enable()
        _ = await service.unlock()
        service.setInactivityMinutes(2)

        let start = Date()
        service.noteActivity(at: start)
        let threeMinutesLater = start.addingTimeInterval(180)   // >= 2-minute window

        let shouldLock = service.shouldLockForInactivity(now: threeMinutesLater)
        XCTAssertTrue(shouldLock)
        XCTAssertTrue(service.lockIfInactive(now: threeMinutesLater))
        XCTAssertTrue(service.isLocked, "an idle foregrounded app re-locks after the window")
    }

    func testNeverInteractedDoesNotLock() {
        let service = AppLockService(authenticator: FakeAuthenticator(), defaults: defaults)
        service.enable()
        service.setInactivityMinutes(1)
        // No noteActivity() call -> no baseline -> never auto-locks.
        XCTAssertFalse(service.shouldLockForInactivity(now: Date().addingTimeInterval(600)))
    }

    func testDisabledFeatureNeverLocksForInactivity() {
        let service = AppLockService(authenticator: FakeAuthenticator(), defaults: defaults)
        // Feature off (never enabled) even though a window value was set.
        service.setInactivityMinutes(1)
        XCTAssertFalse(service.isInactivityTimeoutEnabled)
        XCTAssertFalse(service.shouldLockForInactivity(now: Date().addingTimeInterval(600)))
    }
}
