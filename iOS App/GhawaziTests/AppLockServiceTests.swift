// v0.10.1-alpha — Face ID relock.
// Done-when: reopening requires Face ID when enabled. The biometric call is faked so the lock state
// machine is verified deterministically: cold-launch starts locked, leaving the foreground re-arms,
// a successful prompt unlocks, a failed prompt stays locked, and the on/off preference persists.
import XCTest
@testable import Ghawazi

@MainActor
final class AppLockServiceTests: XCTestCase {

    // MARK: - Test double

    /// Deterministic stand-in for LocalAuthentication. `result` decides whether a prompt "succeeds";
    /// `evaluations` counts prompts so we can assert one actually happened.
    private final class FakeAuthenticator: BiometricAuthenticator, @unchecked Sendable {
        var available: Bool
        var result: Bool
        private(set) var evaluations = 0

        init(available: Bool = true, result: Bool = true) {
            self.available = available
            self.result = result
        }

        func canEvaluate() -> Bool { available }
        func authenticate(reason: String) async -> Bool { evaluations += 1; return result }
    }

    // Keep the real Keychain implementation but isolate both items with the same
    // per-test identifier as the defaults suite. Relaunches within a test still share them.
    private func makeLock(authenticator: BiometricAuthenticator) -> AppLockService {
        AppLockService(authenticator: authenticator, defaults: defaults,
                       baselineStore: KeychainDomainStateStore(service: suiteName),
                       enabledStore: KeychainAppLockEnabledStore(service: suiteName))
    }

    // MARK: - Isolated defaults

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "applock-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        KeychainDomainStateStore(service: suiteName).clear()
        KeychainDomainStateStore(service: suiteName, account: "enabled").clear()
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Default state

    func testDisabledByDefaultAndNotLocked() {
        let service = makeLock(authenticator: FakeAuthenticator())
        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(service.isLocked)
    }

    func testLockIsNoOpWhenDisabled() {
        let service = makeLock(authenticator: FakeAuthenticator())
        service.lock()
        XCTAssertFalse(service.isLocked, "a disabled lock never engages")
    }

    // MARK: - Enabling

    func testEnableSucceedsWhenBiometricsAvailable() {
        let service = makeLock(authenticator: FakeAuthenticator(available: true))
        XCTAssertTrue(service.enable())
        XCTAssertTrue(service.isEnabled)
    }

    func testEnableRefusedWhenNoBiometricsConfigured() {
        let service = makeLock(authenticator: FakeAuthenticator(available: false))
        XCTAssertFalse(service.enable(), "must not enable when it would lock the user out")
        XCTAssertFalse(service.isEnabled)
    }

    // MARK: - Persistence

    func testEnabledPreferencePersistsAcrossInstances() {
        makeLock(authenticator: FakeAuthenticator()).enable()

        // A fresh instance (cold launch) reading the same defaults sees it enabled — and starts locked.
        let relaunched = makeLock(authenticator: FakeAuthenticator())
        XCTAssertTrue(relaunched.isEnabled)
        XCTAssertTrue(relaunched.isLocked, "a cold launch with the lock enabled starts locked")
    }

    // S1 — the launch-lock fix: an enabled lock whose biometrics can no longer be evaluated (Face ID /
    // passcode turned off after enabling) must NOT cold-launch locked, or the user is permanently stranded.
    func testEnabledButCannotEvaluateStartsUnlocked() {
        defaults.set(true, forKey: AppLockService.enabledDefaultsKey)
        let service = makeLock(authenticator: FakeAuthenticator(available: false))
        XCTAssertTrue(service.isEnabled)
        XCTAssertFalse(service.isLocked, "can't-evaluate must fall open at launch, not strand the user")
    }

    func testEnabledAndCanEvaluateStillStartsLocked() {
        defaults.set(true, forKey: AppLockService.enabledDefaultsKey)
        let service = makeLock(authenticator: FakeAuthenticator(available: true))
        XCTAssertTrue(service.isLocked, "enabled + evaluable still cold-launches locked")
    }

    // MARK: - Lock / unlock cycle

    func testBackgroundingReArmsTheLockWhenEnabled() async {
        let service = makeLock(authenticator: FakeAuthenticator(result: true))
        service.enable()
        _ = await service.unlock()                      // reach the unlocked foreground state
        XCTAssertFalse(service.isLocked)

        service.lock()                                  // leaving the foreground re-arms the lock
        XCTAssertTrue(service.isLocked)
    }

    func testUnlockClearsLockOnSuccess() async {
        let auth = FakeAuthenticator(result: true)
        let service = makeLock(authenticator: auth)
        service.enable()
        XCTAssertTrue(service.isLocked)

        let unlocked = await service.unlock()
        XCTAssertTrue(unlocked)
        XCTAssertFalse(service.isLocked)
        XCTAssertEqual(auth.evaluations, 1, "a prompt was shown")
    }

    func testUnlockStaysLockedOnFailure() async {
        let auth = FakeAuthenticator(result: false)
        let service = makeLock(authenticator: auth)
        service.enable()

        let unlocked = await service.unlock()
        XCTAssertFalse(unlocked)
        XCTAssertTrue(service.isLocked, "a failed/cancelled prompt leaves the app locked")
    }

    func testUnlockWhenDisabledDoesNotPrompt() async {
        let auth = FakeAuthenticator(result: true)
        let service = makeLock(authenticator: auth)
        _ = await service.unlock()
        XCTAssertEqual(auth.evaluations, 0, "no prompt when the feature is off")
        XCTAssertFalse(service.isLocked)
    }

    // MARK: - Disabling

    func testDisableClearsActiveLock() {
        let service = makeLock(authenticator: FakeAuthenticator())
        service.enable()
        XCTAssertTrue(service.isLocked)

        service.disable()
        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(service.isLocked, "disabling never strands the user behind the lock")
    }

    // MARK: - E-10: three-way enabled-flag read (locked-device safe default)

    /// Simulates a `WhenUnlockedThisDeviceOnly` Keychain item that exists but can't be read yet (device
    /// locked since boot, before first unlock) — `errSecInteractionNotAllowed`.
    private final class FakeInaccessibleEnabledStore: AppLockEnabledStore, @unchecked Sendable {
        func load() -> Bool? { nil }   // never consulted once `loadDetailed()` is overridden
        func save(_ enabled: Bool) { XCTFail("must never persist a guessed value while inaccessible") }
        func loadDetailed() -> AppLockEnabledLoadResult { .inaccessible }
    }

    /// Simulates a never-persisted item (`errSecItemNotFound`) that records whatever gets `save`d.
    private final class FakeNotFoundEnabledStore: AppLockEnabledStore, @unchecked Sendable {
        private(set) var saved: Bool?
        func load() -> Bool? { nil }
        func save(_ enabled: Bool) { saved = enabled }
        func loadDetailed() -> AppLockEnabledLoadResult { .notFound }
    }

    func testInaccessibleEnabledFlagDefaultsToSafeLockedState() {
        let service = AppLockService(
            authenticator: FakeAuthenticator(available: true), defaults: defaults,
            enabledStore: FakeInaccessibleEnabledStore()
        )
        XCTAssertTrue(service.isEnabled,
                      "an unreadable Keychain item must default to the SAFE state, not fall through to a possibly-stale UserDefaults mirror")
        XCTAssertTrue(service.isLocked)
    }

    func testNotFoundEnabledFlagMigratesLegacyDefaultAndPersists() {
        defaults.set(true, forKey: AppLockService.enabledDefaultsKey)
        let store = FakeNotFoundEnabledStore()
        let service = AppLockService(
            authenticator: FakeAuthenticator(available: true), defaults: defaults, enabledStore: store
        )
        XCTAssertTrue(service.isEnabled)
        XCTAssertEqual(store.saved, true, "a never-persisted item migrates the legacy default and saves it")
    }
}

extension AppLockServiceTests {
    func testVerifiedRealPINUpdatesLockAndRearms() {
        let service = makeLock(authenticator: FakeAuthenticator(available: true))
        XCTAssertTrue(service.enable())
        XCTAssertTrue(service.isLocked)
        service.didVerifyRealPIN()
        XCTAssertFalse(service.isLocked)
        service.lock()
        XCTAssertTrue(service.isLocked)
    }
}
