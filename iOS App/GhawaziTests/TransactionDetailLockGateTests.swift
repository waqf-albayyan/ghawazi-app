// SH-030 — the per-category privacy lock must actually gate the detail screen's reveal.
// The view's concealment decision is: conceal up-front when the transaction's category is locked AND
// the device can evaluate biometrics/passcode (otherwise reveal, so a passcode-less device is never
// locked out of its own data — mirrors RawMessageView / AppLockService.enable()).
//
// `TransactionDetailView` derives that from `CategoryPrivacyLockStore.persistedLockedIds(...)` plus
// `BiometricAuthenticator.canEvaluate()`. Both are pure/injectable, so this exercises the same decision
// the SwiftUI `init` makes, without rendering. Uses an isolated UserDefaults suite so it never touches
// the device's real lock set.
import XCTest
@testable import Ghawazi

final class TransactionDetailLockGateTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ghawazi.test.lockgate.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    /// A test double for the biometric capability check, so we don't depend on simulator enrollment.
    private struct StubAuthenticator: BiometricAuthenticator {
        let evaluable: Bool
        func canEvaluate() -> Bool { evaluable }
        func authenticate(reason: String) async -> Bool { evaluable }
    }

    /// Mirrors the exact concealment expression in `TransactionDetailView.init`.
    private func shouldConceal(categoryId: UUID?, evaluable: Bool) -> Bool {
        let locked = categoryId.map { CategoryPrivacyLockStore.persistedLockedIds(defaults: defaults).contains($0) } ?? false
        let canEvaluate = StubAuthenticator(evaluable: evaluable).canEvaluate()
        return locked && canEvaluate
    }

    func testLockedCategoryWithBiometricsConceals() {
        let locked = UUID()
        CategoryPrivacyLockStore(defaults: defaults).setLocked(true, categoryId: locked)

        XCTAssertTrue(shouldConceal(categoryId: locked, evaluable: true),
                      "A locked category on a biometrics-capable device must conceal up-front.")
    }

    func testLockedCategoryWithoutBiometricsRevealsToAvoidLockout() {
        let locked = UUID()
        CategoryPrivacyLockStore(defaults: defaults).setLocked(true, categoryId: locked)

        XCTAssertFalse(shouldConceal(categoryId: locked, evaluable: false),
                       "Without an evaluable gate the user must not be locked out of their own data.")
    }

    func testUnlockedCategoryNeverConceals() {
        let unlocked = UUID()
        XCTAssertFalse(shouldConceal(categoryId: unlocked, evaluable: true),
                       "A category the user hasn't locked must render normally.")
    }

    func testNoCategoryNeverConceals() {
        XCTAssertFalse(shouldConceal(categoryId: nil, evaluable: true),
                       "An uncategorized transaction has no privacy lock to honor.")
    }

    func testUnlockingRemovesConcealment() {
        let store = CategoryPrivacyLockStore(defaults: defaults)
        let id = UUID()
        store.setLocked(true, categoryId: id)
        store.setLocked(false, categoryId: id)

        XCTAssertFalse(shouldConceal(categoryId: id, evaluable: true),
                       "Clearing the lock must stop concealing rows in that category.")
    }
}
