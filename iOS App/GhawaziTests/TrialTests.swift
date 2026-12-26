// FB1-75 — device-scoped 7-day premium trial. All tests use InMemoryTrialStore so they never touch the
// real Keychain (and so never pollute other entitlement tests).
import XCTest
@testable import Ghawazi

/// Render-path regression. Reading the verified tier must never query Keychain.
final class CountingEntitlementCacheStore: EntitlementCacheStore, @unchecked Sendable {
    private let inner = InMemoryEntitlementCacheStore()
    private(set) var loadCount = 0
    func load() -> CachedEntitlement? { loadCount += 1; return inner.load() }
    func save(_ entitlement: CachedEntitlement) { inner.save(entitlement) }
    func clear() { inner.clear() }
}

final class CountingTrialStore: TrialStore, @unchecked Sendable {
    private let inner: InMemoryTrialStore
    private(set) var stateCount = 0
    init(start: Date? = nil) { inner = InMemoryTrialStore(start: start) }
    func state(now: Date) -> TrialState? { stateCount += 1; return inner.state(now: now) }
    @discardableResult
    func startIfNeeded(now: Date) -> TrialState { inner.startIfNeeded(now: now) }
    func clear() { inner.clear() }
}

final class TrialTests: XCTestCase {

    // MARK: - TrialState

    func testActiveWindowAndBoundary() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let s = TrialState(start: start)
        XCTAssertTrue(s.isActive(now: start))
        XCTAssertTrue(s.isActive(now: start.addingTimeInterval(3 * 86_400)))
        XCTAssertFalse(s.isActive(now: start.addingTimeInterval(-1)))                    // before start
        XCTAssertFalse(s.isActive(now: start.addingTimeInterval(TrialState.trialLength))) // exactly at end ⇒ expired
    }

    func testDaysRemaining() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let s = TrialState(start: start)
        XCTAssertEqual(s.daysRemaining(now: start), 7)
        XCTAssertEqual(s.daysRemaining(now: start.addingTimeInterval(6.5 * 86_400)), 1)
        XCTAssertEqual(s.daysRemaining(now: start.addingTimeInterval(TrialState.trialLength)), 0)
    }

    // MARK: - Store immutability (anti-farm)

    func testStartIfNeededIsIdempotent() {
        let store = InMemoryTrialStore()
        let t0 = Date()
        let first = store.startIfNeeded(now: t0)
        let second = store.startIfNeeded(now: t0.addingTimeInterval(5_000))   // a later call
        XCTAssertEqual(first.start, second.start, "a second start must not move the window (anti-farm)")
    }

    @MainActor
    func testHistoricalActiveTrialNeverRaisesFree() async {
        let cache = InMemoryEntitlementCacheStore()                 // empty ⇒ real .free
        let coord = EntitlementCoordinator(
            cache: cache, profileClient: nil,
            storeKitOwnedProductIDs: { [] }, trial: InMemoryTrialStore(start: Date()))
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .free, "retired trial must not raise a free account")
        XCTAssertEqual(cache.load()?.tier, .free, "the cache must hold the REAL tier, never the trial")
    }

    @MainActor
    func testExpiredTrialNeverDowngradesRealPremium() async {
        let cache = InMemoryEntitlementCacheStore(tier: .premium, lastVerifiedAt: Date())
        let coord = EntitlementCoordinator(
            cache: cache, profileClient: nil,
            storeKitOwnedProductIDs: { [ProductCatalog.premiumMonthly] },
            trial: InMemoryTrialStore(start: Date().addingTimeInterval(-100 * 86_400)))   // expired
        let tier = await coord.refresh()
        XCTAssertEqual(tier, .premium, "a lapsed trial must not affect a real paid entitlement")
    }

    @MainActor
    func testTrialDoesNotChangeFirstFrame() {
        let free = EntitlementCoordinator(
            cache: InMemoryEntitlementCacheStore(), profileClient: nil,
            storeKitOwnedProductIDs: { [] }, trial: InMemoryTrialStore(start: Date()))
        XCTAssertEqual(free.verifiedTier, .free)

        let paid = EntitlementCoordinator(
            cache: InMemoryEntitlementCacheStore(tier: .premium), profileClient: nil,
            storeKitOwnedProductIDs: { [] }, trial: InMemoryTrialStore(start: Date()))
        XCTAssertEqual(paid.verifiedTier, .premium)
    }

    @MainActor
    func testTrialCannotReviveExpiredPremium() {
        let cache = InMemoryEntitlementCacheStore(
            tier: .premium, lastVerifiedAt: Date(), expiresAt: Date().addingTimeInterval(-86_400))
        let coord = EntitlementCoordinator(
            cache: cache, profileClient: nil,
            storeKitOwnedProductIDs: { [] }, trial: InMemoryTrialStore(start: Date()))
        XCTAssertEqual(coord.verifiedTier, .free)
    }

    @MainActor
    func testVerifiedTierDoesNotQueryStoresOnEachAccess() {
        let cache = CountingEntitlementCacheStore()
        let trial = CountingTrialStore(start: Date())
        let coord = EntitlementCoordinator(
            cache: cache, profileClient: nil,
            storeKitOwnedProductIDs: { [] }, trial: trial)

        let loadCountAfterInit = cache.loadCount
        let stateCountAfterInit = trial.stateCount
        XCTAssertGreaterThan(loadCountAfterInit, 0, "sanity: init should have loaded the cache once")
        XCTAssertEqual(stateCountAfterInit, 0, "the retired trial marker is never queried")

        // Simulate a hot SwiftUI render loop repeatedly reading the property, as `AccountPlanGroupView`'s
        // body does on every re-evaluation.
        for _ in 0..<50 {
            _ = coord.verifiedTier
        }
        XCTAssertEqual(cache.loadCount, loadCountAfterInit,
                       "verifiedTier must not re-query the entitlement cache store (HANG-1)")
        XCTAssertEqual(trial.stateCount, stateCountAfterInit,
                       "verifiedTier must not re-query the trial store (HANG-1)")
    }

    @MainActor
    func testVerifiedTierDoesNotAdvanceClockHighWaterMark() {
        let suite = UserDefaults(suiteName: "test.clock.\(UUID().uuidString)")!
        let clock = ClockHighWaterStore(defaults: suite)
        let coord = EntitlementCoordinator(
            cache: InMemoryEntitlementCacheStore(), profileClient: nil,
            storeKitOwnedProductIDs: { [] }, trial: InMemoryTrialStore(start: Date()), clock: clock)
        let markAfterInit = clock.highWaterMark

        for _ in 0..<20 {
            _ = coord.verifiedTier
        }

        XCTAssertEqual(clock.highWaterMark, markAfterInit,
                       "verifiedTier must not persist a new high-water mark on each render (HANG-1 part 2)")
    }

    // MARK: - Background path overlay

    func testCachedTierIgnoresTrial() {
        let now = Date()
        // Unique service ⇒ no cached entitlement ⇒ real .free; active trial ignored.
        let active = KeychainEntitlementCacheStore.cachedTier(
            service: "test.trial.\(UUID().uuidString)", account: "x", now: now,
            trial: InMemoryTrialStore(start: now), clock: nil)
        XCTAssertEqual(active, .free)

        let inactive = KeychainEntitlementCacheStore.cachedTier(
            service: "test.trial.\(UUID().uuidString)", account: "x", now: now,
            trial: InMemoryTrialStore(), clock: nil)
        XCTAssertEqual(inactive, .free)
    }

    // MARK: - S-12: the REAL tier never floors to the trial

    func testCachedRealTierExcludesTrialFloor() {
        let now = Date()
        let service = "test.trial.\(UUID().uuidString)"
        // Same device state: no cached entitlement, ACTIVE trial.
        let published = KeychainEntitlementCacheStore.cachedTier(
            service: service, account: "x", now: now,
            trial: InMemoryTrialStore(start: now), clock: nil)
        let real = KeychainEntitlementCacheStore.cachedRealTier(
            service: service, account: "x", now: now, clock: nil)
        XCTAssertEqual(published, .free, "background access ignores historical trials")
        XCTAssertEqual(real, .free,
                       "cachedRealTier must ignore historical trial state")
    }

    // MARK: - S-11: monotonic high-water clock defeats device-clock rollback

    /// A scoped clock store (fresh UserDefaults suite) pre-advanced to `mark`, so tests never touch
    /// the app's real standard-defaults high-water value.
    private func scopedClock(mark: Date) -> ClockHighWaterStore {
        let suite = UserDefaults(suiteName: "test.clock.\(UUID().uuidString)")!
        let clock = ClockHighWaterStore(defaults: suite)
        clock.advance(now: mark)
        return clock
    }

    func testIsActiveHighWaterPreventsTrialRevival() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let state = TrialState(start: start)
        let rolledBack = start.addingTimeInterval(1 * 86_400)          // "day 2" per the device clock
        let highWater = start.addingTimeInterval(10 * 86_400)          // but the app has SEEN day 10
        XCTAssertTrue(state.isActive(now: rolledBack),
                      "sanity: without the mark, the rolled-back clock would revive the trial")
        XCTAssertFalse(state.isActive(now: rolledBack, highWater: highWater),
                       "S-11: the high-water mark keeps an expired trial expired after a clock rollback")
    }

    func testCachedTierClockRollbackCannotReviveTrial() {
        let start = Date().addingTimeInterval(-10 * 86_400)            // trial genuinely expired
        let rolledBack = start.addingTimeInterval(1 * 86_400)          // device clock rolled into the window
        let trial = InMemoryTrialStore(start: start)
        let service = "test.trial.\(UUID().uuidString)"

        let unguarded = KeychainEntitlementCacheStore.cachedTier(
            service: service, account: "x", now: rolledBack, trial: trial, clock: nil)
        XCTAssertEqual(unguarded, .free, "even without a clock, old trials grant nothing")

        let guarded = KeychainEntitlementCacheStore.cachedTier(
            service: service, account: "x", now: rolledBack, trial: trial,
            clock: scopedClock(mark: Date()))                          // the app has seen real "now"
        XCTAssertEqual(guarded, .free, "S-11: the monotonic clock keeps the lapsed trial lapsed")
    }
}
