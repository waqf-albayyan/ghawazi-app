// Phase 2 — entitlement authority with offline-grace (SEC#24/#29/#72).
//
// The contract these tests pin down (the money-critical part): a paying user is NEVER downgraded by a
// failed/offline check, a 200-with-no-row is "no verdict" (not a real free), a server downgrade applies
// only with a well-formed verdict AND is floored by StoreKit, expiry is honored, and a long-offline
// device eventually drops a revoked tier via the bounded-staleness ceiling.
import XCTest
@testable import Ghawazi

@MainActor
final class EntitlementGraceTests: XCTestCase {

    // A ProfileClient that either returns a row (or nil = no row) or throws (network/auth failure).
    private struct FakeProfileClient: ProfileClient {
        enum Outcome { case row(ProfileWire?), failure }
        let outcome: Outcome
        func fetchProfile() async throws -> ProfileWire? {
            switch outcome {
            case .row(let w): return w
            case .failure:    throw ProfileError.server(status: 500)
            }
        }
        func updateEmail(_ email: String) async throws {}
        func updateImproveOptIn(_ enabled: Bool) async throws {}
    }

    private func profile(_ status: String, expiresAt: Date?) -> ProfileWire {
        ProfileWire(
            user_id: "u1", email: nil, subscription_status: status,
            subscription_source: "appstore",
            subscription_expires_at: expiresAt.map { SyncDate.string($0) }
        )
    }

    private func coordinator(
        cache: CachedEntitlement?,
        profile outcome: FakeProfileClient.Outcome?,
        storeKit owned: Set<String>
    ) -> (EntitlementCoordinator, InMemoryEntitlementCacheStore) {
        let store = InMemoryEntitlementCacheStore(cache)
        let coord = EntitlementCoordinator(
            cache: store,
            profileClient: outcome.map { FakeProfileClient(outcome: $0) },
            storeKitOwnedProductIDs: { owned }
        )
        return (coord, store)
    }

    private var premiumOwned: Set<String> { [ProductCatalog.premiumMonthly] }
    private let retiredID = "net.albayyan.ghawazi.lifetime"

    // MARK: - Never downgrade on a failed/offline check

    func testOfflineNetworkFailureKeepsCachedPremium() async {
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date()),
            profile: .failure, storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium, "a failed server call must never downgrade a within-grace paid user")
    }

    func testNoVerdictRowKeepsCachedPremium() async {
        // 200 with no row (fetchProfile -> nil) is NO VERDICT, not a real free user.
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date()),
            profile: .row(nil), storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium, "an empty profile response must not be treated as a free downgrade")
    }

    // MARK: - The only legitimate downgrade: a well-formed server verdict

    func testOnlineWellFormedFreeDowngrades() async {
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date()),
            profile: .row(profile("free", expiresAt: nil)), storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free, "a well-formed free row with no StoreKit floor is the one real downgrade path")
    }

    func testOnlineDowngradeIsFlooredByStoreKit() async {
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date()),
            profile: .row(profile("free", expiresAt: nil)), storeKit: premiumOwned
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium, "a real StoreKit purchaser is never dropped by a server hiccup")
    }

    func testFreshPurchaseRaisesOverServerLag() async {
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .free, lastVerifiedAt: Date()),
            profile: .row(profile("free", expiresAt: nil)), storeKit: premiumOwned
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium, "StoreKit can raise above a server that hasn't recorded the purchase")
    }

    // MARK: - Expiry honored (SEC#24)

    func testOnlinePremiumPastExpiryIsFree() async {
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date()),
            profile: .row(profile("premium", expiresAt: Date().addingTimeInterval(-3600))), storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free, "an expired premium subscription resolves to free when the server confirms it")
    }

    func testOnlinePremiumFutureExpiryIsPremium() async {
        let (coord, _) = coordinator(
            cache: nil,
            profile: .row(profile("premium", expiresAt: Date().addingTimeInterval(86_400))), storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium)
    }

    func testRetiredProfileAndReceiptCannotGrantAccess() async {
        let (coord, _) = coordinator(
            cache: nil, profile: .row(profile("lifetime", expiresAt: nil)), storeKit: [retiredID]
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free)
    }

    func testRetiredReceiptCannotMaskOrExtendPremium() async {
        let expiry = Date().addingTimeInterval(3600)
        let receipts = [
            OwnedEntitlement(productID: retiredID, expirationDate: nil),
            OwnedEntitlement(productID: ProductCatalog.premiumMonthly, expirationDate: expiry)
        ]
        let cache = InMemoryEntitlementCacheStore()
        let coord = EntitlementCoordinator(cache: cache,
            profileClient: FakeProfileClient(outcome: .row(profile("lifetime", expiresAt: nil))),
            storeKitEntitlements: { receipts }, clock: nil)
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium)
        XCTAssertEqual(cache.load()?.expiresAt, expiry)
    }

    func testOfflineCachePastExpiryDropsToStoreKit() async {
        // Cache is within the 30-day staleness window but its OWN expiry has passed → drop to StoreKit.
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date(), expiresAt: Date().addingTimeInterval(-60)),
            profile: .failure, storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free, "a cached entitlement past its expiry is not trusted offline")
    }

    // MARK: - Bounded staleness ceiling (SEC#72)

    func testOfflineWithinStalenessKeepsPremium() async {
        let day = 24.0 * 3600
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date().addingTimeInterval(-29 * day)),
            profile: .failure, storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium, "within the 30-day grace window, offline premium keeps working")
    }

    func testOfflineBeyondStalenessDropsToStoreKit() async {
        let day = 24.0 * 3600
        let (coord, _) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: Date().addingTimeInterval(-31 * day)),
            profile: .failure, storeKit: []
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free, "past the 30-day ceiling with no server verdict, the cache no longer props up premium")
    }

    func testOfflineKeepAliveDoesNotBumpLastVerifiedAt() async {
        let tenDaysAgo = Date().addingTimeInterval(-10 * 24 * 3600)
        let (coord, store) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: tenDaysAgo),
            profile: .failure, storeKit: []
        )
        _ = await coord.refresh()
        // The keep-alive must carry the ORIGINAL timestamp forward, or the 30-day ceiling never triggers.
        let saved = store.load()
        XCTAssertEqual(saved?.tier, .premium)
        XCTAssertEqual(saved?.lastVerifiedAt.timeIntervalSince1970 ?? 0,
                       tenDaysAgo.timeIntervalSince1970, accuracy: 1.0)
    }

    func testOnlineVerificationRefreshesLastVerifiedAt() async {
        let old = Date().addingTimeInterval(-40 * 24 * 3600)
        let (coord, store) = coordinator(
            cache: CachedEntitlement(tier: .premium, lastVerifiedAt: old),
            profile: .row(profile("premium", expiresAt: nil)), storeKit: []
        )
        _ = await coord.refresh()
        let saved = store.load()
        XCTAssertEqual(saved?.tier, .premium)
        XCTAssertGreaterThan(saved?.lastVerifiedAt.timeIntervalSince1970 ?? 0,
                             old.timeIntervalSince1970, "a successful server verdict refreshes the staleness clock")
    }

    // MARK: - S-11: monotonic high-water clock defeats device-clock rollback

    func testClockRollbackCannotReviveExpiredCachedPremium() async {
        // The app has SEEN a time 10 days ahead of the device clock (i.e. the user rolled the clock
        // BACK 10 days). The cached premium expires 5 days from the raw device clock — genuinely
        // expired per the trusted (high-water) time.
        let suite = UserDefaults(suiteName: "test.clock.\(UUID().uuidString)")!
        let clock = ClockHighWaterStore(defaults: suite)
        clock.advance(now: Date().addingTimeInterval(10 * 24 * 3600))
        let cache = InMemoryEntitlementCacheStore(
            CachedEntitlement(tier: .premium, lastVerifiedAt: Date(),
                              expiresAt: Date().addingTimeInterval(5 * 24 * 3600)))
        let coord = EntitlementCoordinator(
            cache: cache,
            profileClient: FakeProfileClient(outcome: .failure),   // offline — cache rule governs
            storeKitOwnedProductIDs: { [] },
            trial: InMemoryTrialStore(),
            clock: clock
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free,
                       "S-11: the trusted (high-water) time is past expiry — the rollback must not revive premium")
    }

    func testWithoutRollbackHighWaterClockIsTransparent() async {
        // An honest clock (mark ≈ now): behavior identical to the unguarded path — within-grace
        // premium keeps working offline.
        let suite = UserDefaults(suiteName: "test.clock.\(UUID().uuidString)")!
        let coord = EntitlementCoordinator(
            cache: InMemoryEntitlementCacheStore(
                CachedEntitlement(tier: .premium, lastVerifiedAt: Date(),
                                  expiresAt: Date().addingTimeInterval(5 * 24 * 3600))),
            profileClient: FakeProfileClient(outcome: .failure),
            storeKitOwnedProductIDs: { [] },
            trial: InMemoryTrialStore(),
            clock: ClockHighWaterStore(defaults: suite)
        )
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium, "an honest clock changes nothing for a within-grace paid user")
    }

    func testStoreKitExpiryReplacesExpiredProfileAndSurvivesOfflineRestart() async {
        let expiry = Date().addingTimeInterval(3600)
        let cache = InMemoryEntitlementCacheStore()
        let coord = EntitlementCoordinator(cache: cache,
            profileClient: FakeProfileClient(outcome: .row(profile("premium", expiresAt: .distantPast))),
            storeKitEntitlements: {
                [OwnedEntitlement(productID: ProductCatalog.premiumMonthly, expirationDate: expiry)]
            }, clock: nil)
        let paid = await coord.refresh()
        XCTAssertEqual(paid, .premium)
        XCTAssertEqual(cache.load()?.expiresAt, expiry)
        let restart = EntitlementCoordinator(cache: cache, storeKitEntitlements: { [] }, clock: nil)
        let restored = await restart.refresh()
        XCTAssertEqual(restored, .premium)
        XCTAssertEqual(cache.load()?.expiresAt, expiry)
    }

    func testPromoRewardDoesNotRaiseVerifiedTier() async {
        let row = ProfileWire(user_id: "fixture", email: nil, subscription_status: "free",
                              subscription_source: nil, subscription_expires_at: nil,
                              promoPremiumUntil: SyncDate.string(Date().addingTimeInterval(3600)))
        let (coord, store) = coordinator(cache: nil, profile: .row(row), storeKit: [])
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free)
        XCTAssertEqual(coord.verifiedTier, .free)
        XCTAssertEqual(store.loadTier(), .free)
    }
}
