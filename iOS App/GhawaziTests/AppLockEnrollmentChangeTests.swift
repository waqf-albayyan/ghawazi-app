// SEC-017/018/020 — biometric-enrollment change detection and availability distinction.
// The lock must (a) start locked on a transient auth error but fall open only when auth is genuinely
// unavailable, and (b) invalidate the grace-window "cached unlock" when the biometric set changes.
import XCTest
@testable import Ghawazi

@MainActor
final class AppLockEnrollmentChangeTests: XCTestCase {

    /// Fake with a settable availability and a mutable enrollment "domain state" blob.
    private final class EnrollFake: BiometricAuthenticator, @unchecked Sendable {
        var availabilityValue: BiometricAvailability
        var domainState: Data?
        var result: Bool
        init(availability: BiometricAvailability = .available, domainState: Data? = Data([1]), result: Bool = true) {
            self.availabilityValue = availability
            self.domainState = domainState
            self.result = result
        }
        func canEvaluate() -> Bool { availabilityValue == .available }
        func availability() -> BiometricAvailability { availabilityValue }
        func currentDomainState() -> Data? { domainState }
        func authenticate(reason: String) async -> Bool { result }
    }

    /// In-memory baseline store (no Keychain in tests).
    private final class MemBaseline: DomainStateBaselineStore, @unchecked Sendable {
        var value: Data?
        func load() -> Data? { value }
        func save(_ state: Data?) { value = state }
        func clear() { value = nil }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!
    override func setUp() { super.setUp(); suiteName = "applock-enroll-\(UUID().uuidString)"; defaults = UserDefaults(suiteName: suiteName) }
    override func tearDown() { defaults.removePersistentDomain(forName: suiteName); super.tearDown() }

    // SEC-020: a transient error must NOT fall open — the lock stays engaged on cold launch.
    func testTransientErrorStaysLocked() {
        defaults.set(true, forKey: AppLockService.enabledDefaultsKey)
        let service = AppLockService(authenticator: EnrollFake(availability: .error), defaults: defaults, baselineStore: MemBaseline())
        XCTAssertTrue(service.isLocked, "A transient auth error must keep the lock engaged, not fall open")
    }

    // SEC-020: genuinely unavailable (no passcode/biometry) falls open so the user isn't stranded.
    func testUnavailableFallsOpen() {
        defaults.set(true, forKey: AppLockService.enabledDefaultsKey)
        let service = AppLockService(authenticator: EnrollFake(availability: .unavailable), defaults: defaults, baselineStore: MemBaseline())
        XCTAssertFalse(service.isLocked)
    }

    // SEC-018: a successful unlock records the enrollment baseline.
    func testUnlockCapturesBaseline() async {
        defaults.set(true, forKey: AppLockService.enabledDefaultsKey)
        let baseline = MemBaseline()
        let fake = EnrollFake(domainState: Data([9, 9]))
        let service = AppLockService(authenticator: fake, defaults: defaults, baselineStore: baseline)
        _ = await service.unlock()
        XCTAssertEqual(baseline.value, Data([9, 9]))
    }

    // SEC-017: after unlock, changing the enrollment blob is detected.
    func testEnrollmentChangeDetected() async {
        defaults.set(true, forKey: AppLockService.enabledDefaultsKey)
        let baseline = MemBaseline()
        let fake = EnrollFake(domainState: Data([1]))
        let service = AppLockService(authenticator: fake, defaults: defaults, baselineStore: baseline)
        _ = await service.unlock()
        XCTAssertFalse(service.biometricEnrollmentChanged)
        fake.domainState = Data([2])   // a face/finger re-enrolled
        XCTAssertTrue(service.biometricEnrollmentChanged)
    }

    // SEC-017/018: the grace-window skip is denied when the enrollment changed.
    func testGracePolicyForcesRelockOnEnrollmentChange() {
        let now = Date()
        let brief = now.addingTimeInterval(-1)   // well under the 15s grace window
        XCTAssertFalse(AppLockGracePolicy.shouldRelock(backgroundedAt: brief, now: now))
        XCTAssertTrue(AppLockGracePolicy.shouldRelock(backgroundedAt: brief, now: now, biometricChanged: true))
    }
}
