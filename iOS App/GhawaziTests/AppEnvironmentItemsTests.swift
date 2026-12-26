import XCTest
@testable import Ghawazi

/// Covers the AppEnvironment-owned items from the 2026-06-22 review pass:
/// SH-019 (appLock hoist), SH-023 (runtime demo mode), SH-053 (rotatable pin source + assertion),
/// SH-061 (counts-only pinning-state telemetry), and PE-075 (lazy screen-specific stores).
@MainActor
final class AppEnvironmentItemsTests: XCTestCase {

    private func freshDefaults(_ name: String = #function) -> UserDefaults {
        let suite = "AppEnvironmentItemsTests.\(name).\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    // MARK: - SH-019: AppLockService is owned by the env graph

    func testEnvOwnsAppLockService() {
        let env = AppEnvironment.preview()
        // The lock exists on the env and starts unlocked (feature off by default → previews never lock).
        XCTAssertFalse(env.appLock.isLocked)
        XCTAssertFalse(env.appLock.isEnabled)
    }

    func testInjectedAppLockIsHonored() {
        let injected = AppLockService()
        let container = PersistenceController(inMemory: true).container
        let env = AppEnvironment(
            repository: TransactionStore(modelContainer: container),
            accountRepository: AccountStore(modelContainer: container),
            appLock: injected
        )
        XCTAssertTrue(env.appLock === injected)
    }

    // MARK: - SH-023: runtime demo mode + mutual exclusion with stealth

    func testDemoModeStartsInactiveByDefault() {
        let d = freshDefaults()
        let demo = DemoModeController(defaults: d)
        XCTAssertFalse(demo.isActive)
    }

    func testEnteringDemoClearsStealth() {
        let d = freshDefaults()
        PrivacyModeArbiter.enterStealth(defaults: d)
        XCTAssertTrue(PrivacyModeArbiter.isStealthOn(defaults: d))

        let demo = DemoModeController(defaults: d)
        demo.enter()

        XCTAssertTrue(demo.isActive)
        XCTAssertTrue(PrivacyModeArbiter.isDemoOn(defaults: d))
        XCTAssertFalse(PrivacyModeArbiter.isStealthOn(defaults: d), "demo must clear stealth (mutual exclusion)")
    }

    func testExitingDemoTurnsItOff() {
        let d = freshDefaults()
        let demo = DemoModeController(defaults: d)
        demo.enter()
        demo.exit()
        XCTAssertFalse(demo.isActive)
        XCTAssertFalse(PrivacyModeArbiter.isDemoOn(defaults: d))
    }

    func testDemoControllerRehydratesActiveFromArbiter() {
        let d = freshDefaults()
        PrivacyModeArbiter.enterDemo(defaults: d)
        let demo = DemoModeController(defaults: d)
        XCTAssertTrue(demo.isActive, "a relaunch with the sticky demo flag set reads as active")
    }

    func testMakeDemoEnvironmentIsIsolatedAndSeeded() async throws {
        let demoEnv = await AppEnvironment.makeDemoEnvironment()
        let env = try XCTUnwrap(demoEnv)
        let txs = try await env.repository.fetchAll()
        let accts = try await env.accountRepository.fetchAll()
        XCTAssertFalse(txs.isEmpty, "demo scope is seeded with redacted SampleData")
        XCTAssertFalse(accts.isEmpty)
        // Isolated: no server/deletion/telemetry-upload clients are wired into the demo scope.
        XCTAssertNil(env.deletionClient)
        XCTAssertNil(env.telemetryUploader)
    }

    // MARK: - SH-053: rotatable pin source + parsing

    func testPinningConfigEmptyWhenUnset() {
        XCTAssertTrue(PinningConfig.from(raw: nil).pins.isEmpty)
        XCTAssertTrue(PinningConfig.from(raw: "").pins.isEmpty)
        XCTAssertFalse(PinningConfig.from(raw: nil).isPinningEnabled)
    }

    func testPinningConfigIgnoresPlaceholder() {
        XCTAssertTrue(PinningConfig.from(raw: "PLACEHOLDER_PIN").pins.isEmpty)
    }

    /// S-1 (audit 2026-08-05). `SupabasePinnedSPKIHashes` is declared in project.yml as
    /// `$(SUPABASE_PINNED_SPKI_HASHES)` and expands to empty from Config/*.xcconfig. A build that does not
    /// apply those xcconfigs leaves the literal token in the plist — which is non-empty and contains no
    /// "PLACEHOLDER", so without an explicit guard it would parse as ONE valid-looking pin. That is the
    /// worst case: pinning engages, nothing can match, every request fails, and Release trips the
    /// `>= 2 pins` precondition at launch. An unexpanded token must read as "not configured".
    func testPinningConfigIgnoresUnexpandedBuildSetting() {
        let cfg = PinningConfig.from(raw: "$(SUPABASE_PINNED_SPKI_HASHES)")
        XCTAssertTrue(cfg.pins.isEmpty, "an unexpanded build setting must never become a pin")
        XCTAssertFalse(cfg.isPinningEnabled, "unexpanded must fall back to system trust, not engage pinning")
        // Mixed case: a real pin alongside an unexpanded token keeps only the real one.
        XCTAssertEqual(PinningConfig.from(raw: "realPinA, $(SOME_UNSET_VAR), realPinB").pins,
                       ["realPinA", "realPinB"])
    }

    /// The empty xcconfig value this repo ships must resolve to system-default trust — i.e. wiring the
    /// key up changed nothing about shipped behaviour. Pins are enabled by editing Production.xcconfig.
    func testShippedEmptyPinValueLeavesPinningDisabled() {
        XCTAssertFalse(PinningConfig.from(raw: "").isPinningEnabled)
        XCTAssertFalse(PinningConfig.from(raw: "   ").isPinningEnabled)
    }

    func testPinningConfigParsesMultipleSeparators() {
        let cfg = PinningConfig.from(raw: "aaa, bbb\nccc ddd")
        XCTAssertEqual(cfg.pins, ["aaa", "bbb", "ccc", "ddd"])
        XCTAssertTrue(cfg.isPinningEnabled)
    }

    func testPinningConfigMakesDelegate() {
        // Two pins satisfy the rotation invariant (SH-053); makeDelegate must not trap.
        let cfg = PinningConfig.from(raw: "pinA pinB")
        _ = cfg.makeDelegate()
        XCTAssertTrue(cfg.isPinningEnabled)
    }

    // MARK: - SH-061: counts-only, opt-in pinning-state telemetry

    func testPinningStateNotRecordedWhenTelemetryDisabled() {
        let d = freshDefaults()
        let env = makeEnv(defaults: d)
        env.telemetry.setEnabled(false)
        XCTAssertNil(env.recordPinningState(active: true, defaults: d))
        XCTAssertNil(env.lastRecordedPinningActive(defaults: d))
    }

    func testPinningStateRecordedWhenTelemetryEnabled() {
        let d = freshDefaults()
        let env = makeEnv(defaults: d)
        env.telemetry.setEnabled(true)
        XCTAssertEqual(env.recordPinningState(active: true, defaults: d), true)
        XCTAssertEqual(env.lastRecordedPinningActive(defaults: d), true)
        XCTAssertEqual(env.recordPinningState(active: false, defaults: d), false)
        XCTAssertEqual(env.lastRecordedPinningActive(defaults: d), false)
    }

    // MARK: - PE-075: lazy screen-specific stores

    func testInjectedLazyStoresAreHonored() {
        let islamic = IslamicFinanceStore()
        let goals = GoalStore()
        let container = PersistenceController(inMemory: true).container
        let env = AppEnvironment(
            repository: TransactionStore(modelContainer: container),
            accountRepository: AccountStore(modelContainer: container),
            islamicFinanceStore: islamic,
            goalStore: goals
        )
        XCTAssertTrue(env.islamicFinanceStore === islamic)
        XCTAssertTrue(env.goalStore === goals)
    }

    func testLazyStoresAreStableAcrossAccesses() {
        let env = AppEnvironment.preview()
        XCTAssertTrue(env.islamicFinanceStore === env.islamicFinanceStore, "same instance on repeat access")
        XCTAssertTrue(env.goalStore === env.goalStore)
    }

    // MARK: - Helper

    private func makeEnv(defaults: UserDefaults) -> AppEnvironment {
        let container = PersistenceController(inMemory: true).container
        return AppEnvironment(
            repository: TransactionStore(modelContainer: container),
            accountRepository: AccountStore(modelContainer: container),
            telemetry: Telemetry(defaults: defaults)
        )
    }
}
