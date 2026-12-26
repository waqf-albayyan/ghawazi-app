// SH-015 — PIN-pad lockout & escalating backoff. Pure logic over in-memory stores + a deterministic
// hasher and an injected `now:` clock, so no Keychain and no real time are touched.
//
// PIN values are 6+ digits and non-trivial to satisfy the SH-022 policy.
import XCTest
@testable import Ghawazi

final class DuressPINLockoutTests: XCTestCase {

    /// Deterministic hasher: hash = salt ‖ utf8(pin) (no real crypto, fully reproducible).
    private struct FakeHasher: PINHasher {
        func hash(pin: String, salt: Data) -> Data { salt + Data(pin.utf8) }
    }

    private func service(_ attempts: PINAttemptState = .zero) -> DuressPINService {
        DuressPINService(
            store: InMemoryPINStore(),
            hasher: FakeHasher(),
            attempts: InMemoryPINAttemptStore(attempts)
        )
    }

    // MARK: - PINLockoutPolicy (pure)

    func testFreeAttemptsHaveNoBackoff() {
        XCTAssertEqual(PINLockoutPolicy.backoffDelay(forFailures: 0), 0)
        XCTAssertEqual(PINLockoutPolicy.backoffDelay(forFailures: 3), 0)
    }

    func testBackoffEscalatesPastFreeWindow() {
        XCTAssertEqual(PINLockoutPolicy.backoffDelay(forFailures: 4), 5)
        XCTAssertEqual(PINLockoutPolicy.backoffDelay(forFailures: 5), 10)
        XCTAssertEqual(PINLockoutPolicy.backoffDelay(forFailures: 6), 20)
        XCTAssertEqual(PINLockoutPolicy.backoffDelay(forFailures: 7), 40)
    }

    func testHardLockoutAtThreshold() {
        XCTAssertEqual(
            PINLockoutPolicy.backoffDelay(forFailures: PINLockoutPolicy.hardLockoutThreshold),
            PINLockoutPolicy.hardLockoutDuration
        )
        XCTAssertEqual(
            PINLockoutPolicy.backoffDelay(forFailures: PINLockoutPolicy.hardLockoutThreshold + 5),
            PINLockoutPolicy.hardLockoutDuration
        )
    }

    func testIsLockedOutRespectsClock() {
        let now = Date()
        let state = PINAttemptState(consecutiveFailures: 5, lockedUntil: now.addingTimeInterval(10))
        XCTAssertTrue(PINLockoutPolicy.isLockedOut(state, now: now))
        XCTAssertFalse(PINLockoutPolicy.isLockedOut(state, now: now.addingTimeInterval(11)))
    }

    func testRemainingLockoutNeverNegative() {
        let now = Date()
        let state = PINAttemptState(consecutiveFailures: 5, lockedUntil: now.addingTimeInterval(-1))
        XCTAssertEqual(PINLockoutPolicy.remainingLockout(state, now: now), 0)
    }

    // MARK: - attemptUnlock (rate-limited)

    func testCorrectPINResolvesAndResetsCounter() throws {
        let s = service(PINAttemptState(consecutiveFailures: 2))
        try s.setRealPIN("482190")
        let result = s.attemptUnlock("482190")
        XCTAssertEqual(result, .resolved(.real))
        XCTAssertEqual(s.attemptState.consecutiveFailures, 0)
    }

    func testWrongPINIncrementsCounter() throws {
        let s = service()
        try s.setRealPIN("482190")
        let r1 = s.attemptUnlock("903517")
        XCTAssertEqual(r1, .incorrect(failures: 1, lockoutRemaining: 0))
        let r2 = s.attemptUnlock("903518")
        XCTAssertEqual(r2, .incorrect(failures: 2, lockoutRemaining: 0))
    }

    func testWrongPINArmsBackoffAfterFreeWindow() throws {
        let now = Date()
        let s = service(PINAttemptState(consecutiveFailures: PINLockoutPolicy.freeAttempts))
        try s.setRealPIN("482190")
        // The 4th consecutive failure arms the first escalating delay (5s).
        let result = s.attemptUnlock("903517", now: now)
        XCTAssertEqual(result, .incorrect(failures: 4, lockoutRemaining: 5))
        XCTAssertTrue(s.isLockedOut(now: now))
    }

    func testLockoutRefusesWithoutSpendingGuess() throws {
        let now = Date()
        let s = service(PINAttemptState(
            consecutiveFailures: 4,
            lockedUntil: now.addingTimeInterval(5)
        ))
        try s.setRealPIN("482190")
        // Even the CORRECT PIN is refused while in cool-down, and the counter is untouched.
        let result = s.attemptUnlock("482190", now: now)
        XCTAssertEqual(result, .lockedOut(remaining: 5))
        XCTAssertEqual(s.attemptState.consecutiveFailures, 4)
    }

    func testCorrectPINSucceedsAfterCooldownExpires() throws {
        let now = Date()
        let s = service(PINAttemptState(
            consecutiveFailures: 4,
            lockedUntil: now.addingTimeInterval(5)
        ))
        try s.setRealPIN("482190")
        let later = now.addingTimeInterval(6)   // cool-down elapsed
        let result = s.attemptUnlock("482190", now: later)
        XCTAssertEqual(result, .resolved(.real))
        XCTAssertEqual(s.attemptState.consecutiveFailures, 0)
    }

    func testDuressPINAlsoResetsCounter() throws {
        let s = service(PINAttemptState(consecutiveFailures: 2))
        try s.setRealPIN("482190")
        try s.setDuressPIN("730462")
        let result = s.attemptUnlock("730462")
        XCTAssertEqual(result, .resolved(.duress))
        XCTAssertEqual(s.attemptState.consecutiveFailures, 0)
    }

    func testResetAttemptsClearsState() throws {
        let s = service(PINAttemptState(consecutiveFailures: 5, lockedUntil: Date().addingTimeInterval(60)))
        try s.setRealPIN("482190")
        s.resetAttempts()
        XCTAssertEqual(s.attemptState.consecutiveFailures, 0)
        XCTAssertFalse(s.isLockedOut())
    }
}
