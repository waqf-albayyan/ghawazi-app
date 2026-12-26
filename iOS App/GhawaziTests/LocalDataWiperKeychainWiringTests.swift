// S-3 (audit 2026-08-05) — pins the WIRING between `LocalDataWiper.wipeAll` and the Keychain items it
// must erase, in the lane that actually runs.
//
// The gap this closes: the right-to-erasure contract (after "delete my account" a reinstall must not find
// a cached entitlement, a working decoy PIN, a surviving lockout counter, a key that decrypts an old
// backup, or a trial-used marker) had NO test that ran locally or in CI. `DecoyDataIsolationTests` covers
// it, but every one of those cases calls `skipUnlessKeychainPersists()` and skips on an unsigned simulator
// build — which is every local run and the whole CI lane. Worse, even on a signed build those tests
// exercise temp-service stores that MIRROR the five clears; none of them observes `wipeAll` making the
// calls. Deleting a clear from `wipeAll` was therefore invisible to the entire test suite.
//
// These tests need no Keychain persistence, so they run everywhere. They assert the two halves the
// skipped tests cannot: that the production erasure list is complete, and that `wipeAll` actually invokes
// every step it is given.
import XCTest
@testable import Ghawazi

final class LocalDataWiperKeychainWiringTests: XCTestCase {

    /// The five Keychain items account deletion must clear. Adding a Keychain-backed store to the app
    /// means adding it to `KeychainErasureStep.production` AND here — the duplication is the point: this
    /// list is the spec, and it is written down somewhere a reviewer reads.
    private static let expected = ["entitlementCache", "duressPINs", "pinAttempts", "backupKey", "trialMarker"]

    func testProductionErasureListIsCompleteAndOrdered() {
        XCTAssertEqual(
            KeychainErasureStep.production.map(\.name),
            Self.expected,
            """
            The Keychain erasure list changed. If you REMOVED a step, data now survives "delete my \
            account" — that is a right-to-erasure regression, not a test to update. If you ADDED a \
            Keychain-backed store, add it to `expected` here too.
            """
        )
    }

    /// The half that matters most and that no existing test covered: `wipeAll` must actually run every
    /// step. A refactor that stopped iterating (or dropped the loop entirely) would leave the production
    /// list above perfectly intact and still ship the regression.
    func testWipeAllInvokesEveryKeychainStep() {
        let recorder = InvocationRecorder()
        let spies = Self.expected.map { name in
            KeychainErasureStep(name: name) { recorder.record(name) }
        }

        // `bundleId: nil` so the test never wipes the *test host's* UserDefaults domain. The file/defaults
        // purges wipeAll also performs are exercised by LocalDataWiperSyncFilesTests; this test is scoped
        // to the Keychain wiring.
        LocalDataWiper.wipeAll(bundleId: nil, keychainSteps: spies)

        XCTAssertEqual(recorder.names, Self.expected,
                       "wipeAll must invoke every Keychain erasure step, once, in order")
    }

    /// Erasure is idempotent by contract (a user can delete twice; a retry after a partial failure must
    /// be safe). Each step is best-effort and non-throwing, so a second pass must simply run again.
    func testWipeAllKeychainStepsAreIdempotent() {
        let recorder = InvocationRecorder()
        let spies = Self.expected.map { name in
            KeychainErasureStep(name: name) { recorder.record(name) }
        }

        LocalDataWiper.wipeAll(bundleId: nil, keychainSteps: spies)
        LocalDataWiper.wipeAll(bundleId: nil, keychainSteps: spies)

        XCTAssertEqual(recorder.names, Self.expected + Self.expected)
    }

    /// The real production closures must be safe to invoke in any environment — including one with no
    /// usable Keychain, which is exactly this lane. Every underlying store is documented as best-effort
    /// and non-throwing precisely so a Keychain failure can never trap a user mid-deletion; this asserts
    /// that end of the contract holds for all five, rather than trusting the doc comments.
    func testProductionStepsDoNotTrapWithoutAUsableKeychain() {
        for step in KeychainErasureStep.production {
            step.clear()   // a trap here fails the test by crashing the run — which is the signal we want
        }
    }
}

/// Minimal thread-safe recorder. The steps are `@Sendable`, so the spies may in principle be invoked
/// from any context; a lock keeps the assertion deterministic rather than relying on wipeAll's current
/// (serial) implementation detail.
private final class InvocationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func record(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(name)
    }

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
