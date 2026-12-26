// StoreKit purchase/restore flow (v0.9.4): the pure product→tier resolution and the service
// orchestration, exercised through an in-memory `FakeStoreKitGateway` (no StoreKit sandbox).
import XCTest
import StoreKit
@testable import Ghawazi

/// In-memory `StoreKitGateway` for tests and the paywall VM tests. A successful purchase adds the
/// product to `owned`, so a follow-up entitlement read reflects it — mirroring real StoreKit.
actor FakeStoreKitGateway: StoreKitGateway {
    enum Mode { case succeed, cancel, pending }

    private var owned: Set<String>
    private let mode: Mode
    private let catalog: [PurchasableProduct]
    /// J4-05: when true, the App Store sync (restore) fails — StoreKit gives NO affirmative verdict.
    private let syncThrows: Bool

    init(
        owned: Set<String> = [],
        mode: Mode = .succeed,
        catalog: [PurchasableProduct] = FakeStoreKitGateway.defaultCatalog,
        syncThrows: Bool = false
    ) {
        self.owned = owned
        self.mode = mode
        self.catalog = catalog
        self.syncThrows = syncThrows
    }

    static let defaultCatalog: [PurchasableProduct] = [
        PurchasableProduct(id: ProductCatalog.premiumMonthly, displayName: "Premium Monthly", displayPrice: "OMR 1.500",  tier: .premium),
        PurchasableProduct(id: ProductCatalog.premiumYearly,  displayName: "Premium Yearly",  displayPrice: "OMR 12.000", tier: .premium),
    ]

    func loadProducts(ids: [String]) async throws -> [PurchasableProduct] {
        catalog.filter { ids.contains($0.id) }
    }

    func purchase(productID: String) async throws -> StorePurchaseOutcome {
        switch mode {
        case .succeed: owned.insert(productID); return .success(productID: productID)
        case .cancel:  return .userCancelled
        case .pending: return .pending
        }
    }

    func entitledProductIDs() async -> Set<String> { owned }
    func syncEntitlements() async throws -> Set<String> {
        if syncThrows { throw URLError(.notConnectedToInternet) }
        return owned
    }
}

@MainActor
final class PurchaseServiceTests: XCTestCase {

    private let retiredID = "net.albayyan.ghawazi.lifetime"

    private func product(_ tier: Tier, id: String) -> PurchasableProduct {
        PurchasableProduct(id: id, displayName: "x", displayPrice: "y", tier: tier)
    }

    // MARK: - ProductCatalog (pure)

    func testTierForProduct() {
        XCTAssertEqual(ProductCatalog.tier(for: ProductCatalog.premiumMonthly), .premium)
        XCTAssertEqual(ProductCatalog.tier(for: ProductCatalog.premiumYearly),  .premium)
        XCTAssertNil(ProductCatalog.tier(for: retiredID))
        XCTAssertFalse(ProductCatalog.allProductIDs.contains(retiredID))
        XCTAssertNil(ProductCatalog.tier(for: "net.albayyan.ghawazi.unknown"))
    }

    func testResolveTierPrecedence() {
        XCTAssertEqual(ProductCatalog.resolveTier(fromOwned: []), .free)
        XCTAssertEqual(ProductCatalog.resolveTier(fromOwned: [ProductCatalog.premiumMonthly]), .premium)
        XCTAssertEqual(ProductCatalog.resolveTier(fromOwned: [ProductCatalog.premiumYearly]), .premium)
        XCTAssertEqual(ProductCatalog.resolveTier(fromOwned: [retiredID]), .free)
        XCTAssertEqual(ProductCatalog.resolveTier(fromOwned: [ProductCatalog.premiumMonthly, retiredID]), .premium)
    }

    func testRetiredReceiptCannotReplaceTheSubscriptionExpiry() {
        let now = Date()
        let expiry = now.addingTimeInterval(60)
        let owned = [OwnedEntitlement(productID: retiredID, expirationDate: nil),
                     OwnedEntitlement(productID: ProductCatalog.premiumYearly, expirationDate: expiry)]
        let active = ProductCatalog.resolve(fromOwned: owned, now: now)
        XCTAssertEqual(active.tier, .premium)
        XCTAssertEqual(active.expiresAt, expiry)
        XCTAssertEqual(ProductCatalog.resolve(fromOwned: owned, now: expiry).tier, .free)
    }

    // MARK: - Purchase

    func testPurchasePremiumUpgradesTier() async {
        var resolved: Tier = .free
        let service = PurchaseService(gateway: FakeStoreKitGateway(), onTierResolved: { resolved = $0 })
        let result = await service.purchase(product(.premium, id: ProductCatalog.premiumMonthly))
        XCTAssertEqual(result, .purchased(.premium))
        XCTAssertEqual(resolved, .premium)
    }

    func testRetiredProductDoesNotReachCheckout() async {
        let gateway = FakeStoreKitGateway()
        let service = PurchaseService(gateway: gateway, entitlementCache: InMemoryEntitlementCacheStore(),
                                      onTierResolved: { _ in XCTFail("Unexpected tier change") })
        let result = await service.purchase(product(.premium, id: retiredID))
        guard case .failed = result else { return XCTFail("Retired product accepted") }
        let owned = await gateway.entitledProductIDs()
        XCTAssertTrue(owned.isEmpty)
    }

    func testUserCancelledLeavesTierUnchanged() async {
        var resolved: Tier = .free
        let service = PurchaseService(gateway: FakeStoreKitGateway(mode: .cancel), onTierResolved: { resolved = $0 })
        let result = await service.purchase(product(.premium, id: ProductCatalog.premiumMonthly))
        XCTAssertEqual(result, .userCancelled)
        XCTAssertEqual(resolved, .free, "A cancelled purchase must not change the tier")
    }

    func testPendingPurchaseLeavesTierUnchanged() async {
        var resolved: Tier = .free
        let service = PurchaseService(gateway: FakeStoreKitGateway(mode: .pending), onTierResolved: { resolved = $0 })
        let result = await service.purchase(product(.premium, id: ProductCatalog.premiumYearly))
        XCTAssertEqual(result, .pending)
        XCTAssertEqual(resolved, .free)
    }

    // MARK: - Restore

    func testRestoreAppliesOwnedTier() async {
        var resolved: Tier = .free
        let service = PurchaseService(
            gateway: FakeStoreKitGateway(owned: [ProductCatalog.premiumMonthly, retiredID]),
            entitlementCache: InMemoryEntitlementCacheStore(),
            onTierResolved: { resolved = $0 }
        )
        let tier = await service.restore()
        XCTAssertEqual(tier, .premium)
        XCTAssertEqual(resolved, .premium)
        let owned = await service.ownedProductIDs()
        XCTAssertEqual(owned, [ProductCatalog.premiumMonthly])
    }

    func testRestoreWithNothingOwnedIsFree() async {
        var resolved: Tier = .premium  // start non-free to prove restore writes free back
        let service = PurchaseService(
            gateway: FakeStoreKitGateway(owned: []),
            entitlementCache: InMemoryEntitlementCacheStore(),   // empty cache — nothing to protect
            onTierResolved: { resolved = $0 }
        )
        let tier = await service.restore()
        XCTAssertEqual(tier, .free)
        XCTAssertEqual(resolved, .free)
    }

    // MARK: - J4-05: restore never clobbers a trusted cached premium with free

    func testRestoreKeepsUnexpiredServerSourcedPremium() async {
        // The cache holds a fresh, unexpired premium (e.g. a server/promo grant StoreKit knows nothing
        // about). StoreKit affirmatively resolves free — the cache must survive.
        let cache = InMemoryEntitlementCacheStore(
            CachedEntitlement(tier: .premium, lastVerifiedAt: Date(),
                              expiresAt: Date().addingTimeInterval(30 * 86_400)))
        var resolved: Tier = .free
        let service = PurchaseService(
            gateway: FakeStoreKitGateway(owned: []),
            entitlementCache: cache,
            onTierResolved: { resolved = $0 }
        )
        let tier = await service.restore()
        XCTAssertEqual(tier, .premium, "an unexpired server-sourced premium must survive a free restore")
        XCTAssertEqual(resolved, .premium)
        XCTAssertEqual(cache.load()?.tier, .premium, "the cache is left untouched")
    }

    func testRestoreDowngradesWhenCacheExpiredAndStoreKitAffirmative() async {
        // Expired cached premium + an affirmative StoreKit free: this is the legitimate downgrade.
        let cache = InMemoryEntitlementCacheStore(
            CachedEntitlement(tier: .premium, lastVerifiedAt: Date(),
                              expiresAt: Date().addingTimeInterval(-3_600)))
        let service = PurchaseService(
            gateway: FakeStoreKitGateway(owned: []),
            entitlementCache: cache,
            onTierResolved: { _ in }
        )
        let tier = await service.restore()
        XCTAssertEqual(tier, .free)
        XCTAssertEqual(cache.load()?.tier, .free, "an expired cache is legitimately overwritten")
    }

    func testRestoreOfflineNeverDowngradesCachedPremium() async {
        // The App Store sync fails (offline): even a stale cached premium must not be dropped — no
        // affirmative StoreKit verdict exists.
        let cache = InMemoryEntitlementCacheStore(
            CachedEntitlement(tier: .premium,
                              lastVerifiedAt: Date().addingTimeInterval(-40 * 86_400)))   // stale
        let service = PurchaseService(
            gateway: FakeStoreKitGateway(owned: [], syncThrows: true),
            entitlementCache: cache,
            onTierResolved: { _ in }
        )
        let tier = await service.restore()
        XCTAssertEqual(tier, .premium, "no affirmative StoreKit verdict ⇒ never downgrade on restore")
        XCTAssertEqual(cache.load()?.tier, .premium)
    }

    func testRetiredReceiptAndOldCacheStayFreeOnlineAndOffline() async throws {
        let data = Data(#"{"tier":"lifetime","lastVerifiedAt":0}"#.utf8)
        for offline in [false, true] {
            let cache = InMemoryEntitlementCacheStore(try JSONDecoder().decode(CachedEntitlement.self, from: data))
            let service = PurchaseService(
                gateway: FakeStoreKitGateway(owned: [retiredID], syncThrows: offline),
                entitlementCache: cache,
                onTierResolved: { XCTAssertEqual($0, .free) }
            )
            let tier = await service.restore()
            XCTAssertEqual(tier, .free)
            XCTAssertEqual(cache.load()?.tier, .free)
        }
    }

    func testRetiredReceiptCannotReviveExpiredPremiumDuringOfflineRestore() async {
        let cache = InMemoryEntitlementCacheStore(tier: .premium, expiresAt: .distantPast)
        let service = PurchaseService(
            gateway: FakeStoreKitGateway(owned: [retiredID], syncThrows: true),
            entitlementCache: cache,
            onTierResolved: { XCTAssertEqual($0, .free) }
        )
        let tier = await service.restore()
        XCTAssertEqual(tier, .free)
    }

    // MARK: - J4-07: purchase errors map to localized copy

    func testLocalizedPurchaseFailureMessages() {
        let network = PurchaseService.localizedPurchaseFailureMessage(
            StoreKitError.networkError(URLError(.timedOut)))
        let generic = PurchaseService.localizedPurchaseFailureMessage(
            NSError(domain: "test", code: -1))
        let notFound = PurchaseService.localizedPurchaseFailureMessage(PurchaseError.productNotFound)
        XCTAssertFalse(network.isEmpty)
        XCTAssertFalse(generic.isEmpty)
        XCTAssertNotEqual(network, generic, "a network failure gets its own, specific copy")
        XCTAssertEqual(notFound, PurchaseError.productNotFound.errorDescription)
        XCTAssertFalse(generic.contains("test error -1"),
                       "the raw localizedDescription must not leak to the user")
    }

    func testRefreshEntitlementsAppliesTier() async {
        var resolved: Tier = .free
        let service = PurchaseService(
            gateway: FakeStoreKitGateway(owned: [ProductCatalog.premiumYearly]),
            onTierResolved: { resolved = $0 }
        )
        let tier = await service.refreshEntitlements()
        XCTAssertEqual(tier, .premium)
        XCTAssertEqual(resolved, .premium)
    }

    func testAvailableProductsLoadsCatalog() async {
        let service = PurchaseService(gateway: FakeStoreKitGateway(), onTierResolved: { _ in })
        let products = await service.availableProducts()
        XCTAssertEqual(products.map(\.id), [ProductCatalog.premiumMonthly, ProductCatalog.premiumYearly])
    }
}
