// PF-J — the Transactions/Reports tab `.id()` key-building rule.
//
// The SwiftUI `.id()` wiring in RootTabView can't be asserted headlessly, so (mirroring
// ForegroundRefreshPolicyTests) these pin the pure rule the tabs delegate to: `AccountStore.fetchAll` sorts
// accounts by name then id, so renaming an account can reorder `accounts.map(\.id)` even though no account
// was added or removed. `TabIdentityKey.dataScope` must key on the account SET, not the array order, so a
// rename never rebuilds the tab (losing scroll position / any pending navigation) while an actual add or
// delete — including a decoy-scope swap (SH-014), whose account ids are always disjoint from the real
// scope's — still does.
import XCTest
@testable import Ghawazi

final class TabIdentityKeyTests: XCTestCase {

    private let lockResetToken = 3
    private let appearanceKey = "brand-standard-false-false-comfortable"

    // MARK: - The core fix: order never matters, only membership

    func testReorderingTheSameAccountsProducesTheSameKey() {
        // Simulates exactly what a rename does to `AccountStore.fetchAll`'s name-sorted output: the same
        // three account ids, in a different order, with nothing added or removed.
        let a = UUID()
        let b = UUID()
        let c = UUID()

        let beforeRename = TabIdentityKey.dataScope(
            accountIDs: [a, b, c], lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        let afterRename = TabIdentityKey.dataScope(
            accountIDs: [c, a, b], lockResetToken: lockResetToken, appearanceKey: appearanceKey)

        XCTAssertEqual(beforeRename, afterRename,
                        "a rename that only reorders the fetched accounts must not change the tab's identity key")
    }

    func testArbitraryPermutationsAllProduceTheSameKey() {
        let ids = (0..<6).map { _ in UUID() }
        let baseline = TabIdentityKey.dataScope(
            accountIDs: ids, lockResetToken: lockResetToken, appearanceKey: appearanceKey)

        for permuted in [ids.reversed().map { $0 }, Array(ids.suffix(3) + ids.prefix(3)), ids.sorted { $0.uuidString < $1.uuidString }] {
            let key = TabIdentityKey.dataScope(
                accountIDs: permuted, lockResetToken: lockResetToken, appearanceKey: appearanceKey)
            XCTAssertEqual(key, baseline, "every permutation of the same id set must normalize to the same key")
        }
    }

    // MARK: - Membership still matters: add/delete must still rebuild

    func testAddingAnAccountChangesTheKey() {
        let a = UUID()
        let b = UUID()
        let before = TabIdentityKey.dataScope(
            accountIDs: [a], lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        let after = TabIdentityKey.dataScope(
            accountIDs: [a, b], lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        XCTAssertNotEqual(before, after, "adding an account must still change the key")
    }

    func testDeletingAnAccountChangesTheKey() {
        let a = UUID()
        let b = UUID()
        let before = TabIdentityKey.dataScope(
            accountIDs: [a, b], lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        let after = TabIdentityKey.dataScope(
            accountIDs: [a], lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        XCTAssertNotEqual(before, after, "deleting an account must still change the key")
    }

    // MARK: - SH-014: decoy/real switches still isolate, since the two scopes' ids are disjoint

    func testDecoyAndRealAccountSetsProduceDifferentKeys() {
        // The real and decoy scopes never share account ids (DecoyAccountRepository is a wholly separate,
        // SampleData-seeded set), so swapping between them must still change the key even though this fix
        // no longer cares about order.
        let realIDs = [UUID(), UUID()]
        let decoyIDs = [UUID(), UUID(), UUID()]
        let realKey = TabIdentityKey.dataScope(
            accountIDs: realIDs, lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        let decoyKey = TabIdentityKey.dataScope(
            accountIDs: decoyIDs, lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        XCTAssertNotEqual(realKey, decoyKey, "the decoy scope's disjoint account ids must still isolate the tab")
    }

    // MARK: - The other key components are untouched by this fix

    func testLockResetTokenStillChangesTheKey() {
        let ids = [UUID()]
        let locked1 = TabIdentityKey.dataScope(accountIDs: ids, lockResetToken: 1, appearanceKey: appearanceKey)
        let locked2 = TabIdentityKey.dataScope(accountIDs: ids, lockResetToken: 2, appearanceKey: appearanceKey)
        XCTAssertNotEqual(locked1, locked2, "SEC-023: a lock re-arm must still rebuild the tab")
    }

    func testAppearanceKeyStillChangesTheKey() {
        let ids = [UUID()]
        let before = TabIdentityKey.dataScope(accountIDs: ids, lockResetToken: lockResetToken, appearanceKey: "brand-standard-false-false-comfortable")
        let after = TabIdentityKey.dataScope(accountIDs: ids, lockResetToken: lockResetToken, appearanceKey: "coral-standard-false-false-comfortable")
        XCTAssertNotEqual(before, after, "a live Personalization change must still rebuild the tab")
    }

    func testTxFilterTokenIsFoldedInWhenProvided() {
        // H3 — Transactions' deep-link filter seeding. Two different tokens over the same accounts must
        // still produce different keys, since a new token means a new initial filter to seed.
        let ids = [UUID()]
        let filter1 = TabIdentityKey.dataScope(
            accountIDs: ids, txFilterToken: 1, lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        let filter2 = TabIdentityKey.dataScope(
            accountIDs: ids, txFilterToken: 2, lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        XCTAssertNotEqual(filter1, filter2, "H3: a bumped txFilterToken must still rebuild the Transactions tab")
    }

    func testOmittingTxFilterTokenIsDistinctFromAnyProvidedToken() {
        // Reports never passes a token at all (it has no deep-link filter). That call shape must not
        // collide with a Transactions call that happens to pass 0.
        let ids = [UUID()]
        let noToken = TabIdentityKey.dataScope(accountIDs: ids, lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        let zeroToken = TabIdentityKey.dataScope(
            accountIDs: ids, txFilterToken: 0, lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        XCTAssertNotEqual(noToken, zeroToken, "Reports' no-token key must not collide with Transactions' token-0 key")
    }

    // MARK: - Empty account list (fresh/empty install) is handled without crashing

    func testEmptyAccountListProducesAStableKey() {
        let key1 = TabIdentityKey.dataScope(accountIDs: [], lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        let key2 = TabIdentityKey.dataScope(accountIDs: [], lockResetToken: lockResetToken, appearanceKey: appearanceKey)
        XCTAssertEqual(key1, key2)
    }
}
