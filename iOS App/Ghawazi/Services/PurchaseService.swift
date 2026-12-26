// StoreKit recovery for existing Premium subscriptions. The live gateway never initiates purchases.
import Foundation
import StoreKit

// MARK: - Product catalog (pure)

/// The App Store product identifiers and their tier mapping. Identifiers are contract with App Store
/// Connect — they are frozen once live.
public enum ProductCatalog {
    public static let premiumMonthly = "net.albayyan.ghawazi.premium.monthly"
    public static let premiumYearly  = "net.albayyan.ghawazi.premium.yearly"

    /// Only these subscription receipts may be restored or submitted to claim-purchase.
    public static let allProductIDs: [String] = [premiumMonthly, premiumYearly]

    public static func tier(for productID: String) -> Tier? {
        allProductIDs.contains(productID) ? .premium : nil
    }

    public static func resolveTier(fromOwned owned: Set<String>) -> Tier {
        owned.isDisjoint(with: allProductIDs) ? .free : .premium
    }

    /// Preserve the latest verified subscription expiry. ID-only gateways may omit dates,
    /// but an undated or unrelated receipt cannot remove a known expiry.
    public static func resolve(fromOwned owned: [OwnedEntitlement], now: Date = Date()) -> (tier: Tier, expiresAt: Date?) {
        let subscriptions = owned.filter { tier(for: $0.productID) == .premium }
        guard !subscriptions.isEmpty else { return (.free, nil) }
        let expiry = subscriptions.compactMap(\.expirationDate).max()
        if let expiry, expiry <= now { return (.free, nil) }
        return (.premium, expiry)
    }
}

// MARK: - Gateway seam (so logic is testable without StoreKit)

/// A purchasable product surfaced to the paywall — a StoreKit-free DTO so the UI/VM and tests don't
/// depend on `StoreKit.Product`.
public struct PurchasableProduct: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let displayPrice: String
    public let tier: Tier

    public init(id: String, displayName: String, displayPrice: String, tier: Tier) {
        self.id = id
        self.displayName = displayName
        self.displayPrice = displayPrice
        self.tier = tier
    }
}

/// The low-level result of asking the store to buy one product (before tier resolution).
public enum StorePurchaseOutcome: Equatable, Sendable {
    case success(productID: String)
    case userCancelled
    case pending
}

/// SEC-26: the subscription expiry is unknown for ID-only gateways.
public struct OwnedEntitlement: Equatable, Sendable {
    public let productID: String
    public let expirationDate: Date?
    public init(productID: String, expirationDate: Date?) {
        self.productID = productID
        self.expirationDate = expirationDate
    }
}

/// Abstracts the few StoreKit operations the purchase flow needs. The live adapter wraps StoreKit 2;
/// tests substitute an in-memory fake.
public protocol StoreKitGateway: Sendable {
    /// Fetch products for `ids` and map them to tier-tagged DTOs (unknown ids dropped).
    func loadProducts(ids: [String]) async throws -> [PurchasableProduct]
    /// Buy one product. The returned outcome is the store's verdict, not yet a tier.
    func purchase(productID: String) async throws -> StorePurchaseOutcome
    /// Product IDs for active subscriptions.
    func entitledProductIDs() async -> Set<String>
    /// Force a sync with the App Store (the "Restore Purchases" action), then re-read entitlements.
    func syncEntitlements() async throws -> Set<String>
    /// SEC-26: entitlements the user currently owns, each carrying its StoreKit `expirationDate`, so the
    /// resolved tier can be cached with a real staleness ceiling instead of `expiresAt: nil`.
    func entitledProducts() async -> [OwnedEntitlement]
    /// SEC-26: force an App Store sync (the "Restore Purchases" action), then re-read entitlements with
    /// their expiry.
    func syncEntitledProducts() async throws -> [OwnedEntitlement]
}

public extension StoreKitGateway {
    /// SEC-26 default: derive from `entitledProductIDs()` with unknown (`nil`) expiry, so a fake or
    /// adapter that only implements the ID-based methods keeps compiling. The live gateway overrides
    /// this to carry the real StoreKit `expirationDate`.
    func entitledProducts() async -> [OwnedEntitlement] {
        await entitledProductIDs().map { OwnedEntitlement(productID: $0, expirationDate: nil) }
    }
    /// SEC-26 default: perform the same `syncEntitlements()` restore (preserving the `AppStore.sync()`
    /// side effect) and map to `nil` expiry. The live gateway overrides to carry real expiry.
    func syncEntitledProducts() async throws -> [OwnedEntitlement] {
        try await syncEntitlements().map { OwnedEntitlement(productID: $0, expirationDate: nil) }
    }
}

// MARK: - Purchase service (orchestration)

/// The high-level outcome the paywall reacts to.
public enum PurchaseResult: Equatable, Sendable {
    /// Purchase verified; the user's resolved tier is attached (already applied via `onTierResolved`).
    case purchased(Tier)
    case userCancelled
    case pending
    case failed(String)
}

/// Drives buying and restoring. After any successful purchase or restore it resolves the *effective*
/// tier from current entitlements and hands it to `onTierResolved` (the app wires this to
/// `FeatureFlags.setTier`), so the tier is always derived from what the store says the user owns —
/// never trusted from a single purchase call in isolation.
@MainActor
public final class PurchaseService {

    private let gateway: StoreKitGateway
    private let onTierResolved: @MainActor (Tier) -> Void
    /// SEC-01: the **authoritative** at-rest cache for the resolved tier. Every tier this service
    /// resolves (from StoreKit, verified via `checkVerified`) is written here — the Keychain, not
    /// plaintext UserDefaults — so the app's premium gates read a value that StoreKit actually
    /// attested. `onTierResolved` still fires for the legacy UserDefaults mirror, but that mirror is
    /// no longer an authority.
    private let entitlementCache: any EntitlementCacheStore

    public init(
        gateway: StoreKitGateway = LiveStoreKitGateway(),
        entitlementCache: any EntitlementCacheStore = KeychainEntitlementCacheStore(),
        onTierResolved: @escaping @MainActor (Tier) -> Void
    ) {
        self.gateway = gateway
        self.entitlementCache = entitlementCache
        self.onTierResolved = onTierResolved
    }

    /// The live gateway returns no offers. Discard retired products even from an older catalog.
    public func availableProducts() async -> [PurchasableProduct] {
        let products = (try? await gateway.loadProducts(ids: ProductCatalog.allProductIDs)) ?? []
        return products.filter { ProductCatalog.tier(for: $0.id) == .premium }
    }

    /// Only currently supported subscription identifiers can appear in a restore result.
    public func ownedProductIDs() async -> Set<String> {
        await gateway.entitledProductIDs().intersection(ProductCatalog.allProductIDs)
    }

    /// Buy `product`. On success, re-resolves the tier from current entitlements and applies it.
    public func purchase(_ product: PurchasableProduct) async -> PurchaseResult {
        guard ProductCatalog.tier(for: product.id) == .premium else {
            return .failed(Self.localizedPurchaseFailureMessage(PurchaseError.productNotFound))
        }
        do {
            switch try await gateway.purchase(productID: product.id) {
            case .success:
                let tier = await resolveAndApplyTier()
                return .purchased(tier)
            case .userCancelled:
                return .userCancelled
            case .pending:
                return .pending
            }
        } catch {
            // J4-07: map common StoreKit failures to localized copy instead of surfacing the raw
            // `localizedDescription` (untranslated for Arabic users).
            return .failed(Self.localizedPurchaseFailureMessage(error))
        }
    }

    /// J4-07: user-facing, localized message for a thrown purchase error. Recognized StoreKit cases get
    /// specific copy; everything else falls back to a generic, still-localized message.
    static func localizedPurchaseFailureMessage(_ error: Error) -> String {
        let generic = String(localized: "paywall.error.generic",
                             defaultValue: "The purchase couldn’t be completed. Please try again.")
        if let purchaseError = error as? PurchaseError {
            return purchaseError.errorDescription ?? generic
        }
        if let storeKitError = error as? StoreKitError {
            switch storeKitError {
            case .networkError:
                return String(localized: "paywall.error.network",
                              defaultValue: "The App Store couldn’t be reached. Check your connection and try again.")
            case .notAvailableInStorefront:
                return String(localized: "paywall.error.unavailable",
                              defaultValue: "This product isn’t available in your region’s App Store.")
            default:
                return generic
            }
        }
        if let productError = error as? Product.PurchaseError {
            switch productError {
            case .purchaseNotAllowed:
                return String(localized: "paywall.error.notAllowed",
                              defaultValue: "Purchases aren’t allowed on this device. Check Screen Time or parental-control settings.")
            case .productUnavailable:
                return String(localized: "paywall.error.unavailable",
                              defaultValue: "This product isn’t available in your region’s App Store.")
            default:
                return generic
            }
        }
        return generic
    }

    /// "Restore Purchases": sync with the App Store, then apply the resolved tier. Returns the tier
    /// (which may be `.free` if nothing is owned).
    ///
    /// J4-05: a restore cannot erase a trusted server subscription just because StoreKit
    /// returns no purchases. Always honor a known expiry, even if the sync failed.
    public func restore() async -> Tier {
        let owned: [OwnedEntitlement]
        var storeKitAffirmative = true
        if let synced = try? await gateway.syncEntitledProducts() {
            owned = synced
        } else {
            // The App Store sync failed (offline / sheet dismissed): the local read below may be empty
            // for reasons other than "owns nothing", so it is NOT an affirmative free verdict.
            storeKitAffirmative = false
            owned = await gateway.entitledProducts()
        }
        let resolved = ProductCatalog.resolve(fromOwned: owned)

        if resolved.tier == .free, let cached = entitlementCache.load(), cached.tier == .premium {
            let now = Date()
            let expired = cached.expiresAt.map { $0 <= now } ?? false
            let stale = now.timeIntervalSince(cached.lastVerifiedAt) > EntitlementCoordinator.maxEntitlementStaleness
            if !expired && (!storeKitAffirmative || !stale) {
                // J4-05: keep the cached entitlement untouched; the next online
                // EntitlementCoordinator.refresh() (server-authoritative) is the one place a genuine
                // lapse/refund downgrades it.
                onTierResolved(cached.tier)
                return cached.tier
            }
        }

        // SEC-01/SEC#72: persist the StoreKit-verified tier with a fresh verification timestamp. SEC-26:
        // carry the subscription's real `expirationDate` as the cache's `expiresAt` so premium has its own
        // offline staleness ceiling (it lapses at the true expiry, not only after the 30-day grace).
        entitlementCache.save(CachedEntitlement(tier: resolved.tier, lastVerifiedAt: Date(), expiresAt: resolved.expiresAt))
        onTierResolved(resolved.tier)
        return resolved.tier
    }

    /// Re-read current entitlements and apply the tier — call at launch so a tier bought on another
    /// device (or a lapsed subscription) is reflected without an explicit restore.
    @discardableResult
    public func refreshEntitlements() async -> Tier {
        await resolveAndApplyTier()
    }

    private func resolveAndApplyTier() async -> Tier {
        let owned = await gateway.entitledProducts()
        let resolved = ProductCatalog.resolve(fromOwned: owned)
        // SEC-01/SEC#72: persist the StoreKit-verified tier with a fresh verification timestamp. SEC-26:
        // carry the subscription's real `expirationDate` as the cache's `expiresAt` so premium has its own
        // offline staleness ceiling (it lapses at the true expiry, not only after the 30-day grace).
        entitlementCache.save(CachedEntitlement(tier: resolved.tier, lastVerifiedAt: Date(), expiresAt: resolved.expiresAt))
        onTierResolved(resolved.tier)
        return resolved.tier
    }
}

// Kept for callers of the historical gateway interface. The app no longer
// contacts StoreKit for product discovery, receipt refresh or checkout.
public struct LiveStoreKitGateway: StoreKitGateway {
    public init() {}

    public func loadProducts(ids: [String]) async throws -> [PurchasableProduct] { [] }
    public func purchase(productID: String) async throws -> StorePurchaseOutcome {
        throw PurchaseError.productNotFound
    }

    public func entitledProductIDs() async -> Set<String> { [] }
    public func syncEntitlements() async throws -> Set<String> { [] }
}

/// Errors surfaced by the live gateway.
public enum PurchaseError: LocalizedError {
    case productNotFound

    public var errorDescription: String? {
        switch self {
        case .productNotFound: return "This product isn’t available right now. Please try again later."
        }
    }
}
