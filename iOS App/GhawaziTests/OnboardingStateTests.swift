// B7 — OnboardingState's single-flag onboarding-completion gate (`hasCompletedOnboarding`), the
// replay-vs-first-run marker (`hasEverCompletedOnboarding`), and the one-time migration off the retired
// `ghawazi.hasSeenSetupTour` flag `RootTabView` used to own separately (which is why "Replay setup" used
// to be silently inert — it flipped a flag nothing read).
import XCTest
@testable import Ghawazi

@MainActor
final class OnboardingStateTests: XCTestCase {

    // These @AppStorage properties always bind to `UserDefaults.standard` (no injectable store), so every
    // test resets the exact keys involved before and after, mirroring `TrialTests`/`EntitlementGraceTests`.
    private let keys = [
        OnboardingState.completedKey,
        OnboardingState.everCompletedKey,
        OnboardingState.legacyHasSeenTourKey,
        OnboardingState.automationWizardSeenKey,
        OnboardingState.wizardStageKey,
        OnboardingState.testKey,
        OnboardingState.captureKey
    ]

    override func setUp() {
        super.setUp()
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
    }

    override func tearDown() {
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        super.tearDown()
    }

    /// A fresh `OnboardingState`, isolated from the real device Keychain (the bank-id store is unrelated
    /// to what these tests exercise).
    private func makeState() -> OnboardingState {
        OnboardingState(bankStore: KeychainBankSelectionStore(service: "test.onboarding.\(UUID().uuidString)"))
    }

    // MARK: - Fresh install / finish / restart

    func testFreshInstallStartsIncomplete() {
        let state = makeState()
        XCTAssertFalse(state.hasCompletedOnboarding)
        XCTAssertFalse(state.hasEverCompletedOnboarding)
    }

    func testFinishSetsBothCompletionFlags() {
        let state = makeState()
        state.finish()
        XCTAssertTrue(state.hasCompletedOnboarding)
        XCTAssertTrue(state.hasEverCompletedOnboarding)
    }

    func testRestartClearsOnlyTheReplayableFlag() {
        let state = makeState()
        state.finish()
        state.restartOnboarding()
        XCTAssertFalse(state.hasCompletedOnboarding, "restarting must re-trigger RootTabView's gate")
        XCTAssertTrue(state.hasEverCompletedOnboarding,
                      "must still know this isn't a first run, so a replay can skip the restore step")
    }


    func testLegacySeenAndSkippingOrFinishingNeverProveReceipt() {
        UserDefaults.standard.set(true, forKey: OnboardingState.automationWizardSeenKey)
        let state = makeState()
        XCTAssertEqual(state.shortcut.stage, .offered)
        state.recordWizard(.skipped)
        XCTAssertEqual(makeState().shortcut.stage, .skipped)
        state.recordWizard(.instructionsCompleted)
        state.restartOnboarding()
        XCTAssertEqual(makeState().shortcut.stage, .instructionsCompleted)
        XCTAssertFalse(state.shortcut.hasReceipt)
    }

    func testPrivateTestDoesNotClaimRealCaptureAndPurgeRemovesEvidence() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        XCTAssertFalse(OnboardingState.receiveShortcutTest("GHAWAZI-TEST extra", at: now))
        XCTAssertFalse(makeState().shortcut.hasReceipt)
        XCTAssertTrue(OnboardingState.receiveShortcutTest("GHAWAZI-TEST", at: now))
        let state = makeState()
        XCTAssertTrue(state.shortcut.hasReceipt)
        XCTAssertEqual(state.shortcut.lastTest, now)
        XCTAssertNil(state.shortcut.lastCapture)
        OnboardingState.recordShortcutCapture(at: now.addingTimeInterval(1))
        state.recordWizard(.skipped)
        XCTAssertEqual(makeState().shortcut.lastCapture, now.addingTimeInterval(1))
        state.purgeAll()
        XCTAssertEqual(makeState().shortcut, ShortcutProgress())
    }

    // MARK: - B7 legacy-flag migration

    func testLegacyHasSeenTourTrueMigratesToCompletedAndScrubsLegacyKey() {
        UserDefaults.standard.set(true, forKey: OnboardingState.legacyHasSeenTourKey)
        _ = makeState()
        XCTAssertTrue(UserDefaults.standard.bool(forKey: OnboardingState.completedKey),
                     "an existing user who already saw the tour must never be re-shown it")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: OnboardingState.everCompletedKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: OnboardingState.legacyHasSeenTourKey),
                    "the retired key is scrubbed so this migration runs at most once")
    }

    func testLegacyHasSeenTourFalseIsScrubbedWithoutForcingCompletion() {
        UserDefaults.standard.set(false, forKey: OnboardingState.legacyHasSeenTourKey)
        let state = makeState()
        XCTAssertFalse(state.hasCompletedOnboarding,
                       "a user who never actually finished the old tour should still see onboarding")
        XCTAssertNil(UserDefaults.standard.object(forKey: OnboardingState.legacyHasSeenTourKey))
    }

    func testNoLegacyKeyLeavesCompletionUntouched() {
        let state = makeState()
        XCTAssertFalse(state.hasCompletedOnboarding)
        XCTAssertFalse(state.hasEverCompletedOnboarding)
    }

    func testMigrationDoesNotReapplyOnASubsequentLaunch() {
        UserDefaults.standard.set(true, forKey: OnboardingState.legacyHasSeenTourKey)
        _ = makeState()                 // migrates, scrubs the legacy key
        let replayed = makeState()
        replayed.restartOnboarding()    // a deliberate Settings replay
        // A later relaunch (e.g. mid-replay) must not re-force completion back to true, since the legacy
        // key is already gone — only the live `hasCompletedOnboarding` value should carry forward.
        let relaunched = makeState()
        XCTAssertFalse(relaunched.hasCompletedOnboarding)
        XCTAssertTrue(relaunched.hasEverCompletedOnboarding)
    }
}
