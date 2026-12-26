import XCTest
@testable import Ghawazi

@MainActor
final class LocalEditionTests: XCTestCase {
    func testLiveAppHasNoHostedServicesOrPurchaseGate() async throws {
        let env = AppEnvironment.live()
        XCTAssertTrue(env.authService.isLocalOnly)
        XCTAssertFalse(env.authService.isBackendConfigured)
        XCTAssertNil(env.authService.currentUserId)
        XCTAssertNil(env.serviceRights)
        XCTAssertNil(env.syncService)
        XCTAssertNil(env.pinnedEdgeSession)
        XCTAssertNil(env.deletionClient)
        XCTAssertNil(env.telemetryUploader)
        XCTAssertNil(env.referralService)
        XCTAssertNil(env.serverExportRequestService)
        XCTAssertNil(SupabaseConfig.live())
        XCTAssertNil(TrainingShareService.production().config.endpoint)
        XCTAssertNil(CloudAIComposition.makeClient(userID: UUID().uuidString))
        for key in ["SupabaseHost", "SupabaseAnonKey", "SupabasePinnedSPKIHashes"] {
            XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: key), key)
        }
        let sync = await env.syncNow()
        XCTAssertEqual(sync, .notConfigured)
        let tier = await env.refreshEntitlement()
        XCTAssertEqual(tier, .free)
        let allowances = EntitlementService(tier: tier)
        XCTAssertTrue(allowances.evaluateAddAccount(activeAccountCount: 100).isAllowed)
        for feature in [PremiumFeature.autoInput, .advancedReports, .budgets, .dashboardCustomization] {
            XCTAssertTrue(allowances.isEntitled(to: feature))
        }
        XCTAssertFalse(allowances.isEntitled(to: .cloudAI))
        XCTAssertFalse(allowances.isEntitled(to: .cloudSync))
    }

    func testUpgradeDisconnectsOldConsentsAndPreservesLocalChoicesOnRelaunch() throws {
        let suite = "local-edition-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = ConsentLedger(defaults: defaults)
        let retired: [ConsentKind] = [.ai, .maps, .telemetry, .cloudSync, .templateShare]
        for kind in retired { ledger.grant(kind) }
        ledger.revoke(.trainingShare)
        defaults.set(false, forKey: FeatureFlags.aiEnabledDefaultsKey)
        defaults.set(Tier.premium.rawValue, forKey: FeatureFlags.tierDefaultsKey)
        defaults.set(true, forKey: "ghawazi.advancedMode")

        AppEnvironment.retireHostedPreferences(defaults: defaults)
        let firstPass = ledger.allEvents()
        AppEnvironment.retireHostedPreferences(defaults: defaults)

        XCTAssertEqual(firstPass, ledger.allEvents())
        for kind in retired {
            XCTAssertFalse(ledger.isGranted(kind))
            XCTAssertEqual(ledger.lastEvent(for: kind)?.granted, false)
        }
        XCTAssertFalse(ledger.isGranted(.trainingShare))
        XCTAssertFalse(FeatureFlags.persistedAIEnabled(defaults: defaults))
        XCTAssertTrue(defaults.bool(forKey: "ghawazi.advancedMode"))
        XCTAssertEqual(FeatureFlags.persistedTier(defaults: defaults), .free)
    }

    func testFreshInstallKeepsLocalAIAndMessageRetentionDefaults() throws {
        let suite = "local-edition-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AppEnvironment.retireHostedPreferences(defaults: defaults)
        let ledger = ConsentLedger(defaults: defaults)
        XCTAssertTrue(ledger.allEvents().isEmpty)
        XCTAssertTrue(ledger.isGranted(.trainingShare))
        XCTAssertTrue(FeatureFlags.persistedAIEnabled(defaults: defaults))
    }

    func testAutomaticBackupsStayLocalAndPriorCopiesRemainDiscoverable() throws {
        let suite = "local-backups-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(BackupCopies.automaticLocation, .local)
        XCTAssertEqual(BackupCopies.availableLocations(defaults: defaults), [.local])
        let previousDate = Date(timeIntervalSince1970: 1_700_000_000)
        defaults.set(previousDate, forKey: BackupCopies.cloudDateKey)
        AppEnvironment.retireHostedPreferences(defaults: defaults)
        XCTAssertEqual(BackupCopies.availableLocations(defaults: defaults), [.local, .cloud])
        XCTAssertEqual(defaults.object(forKey: BackupCopies.cloudDateKey) as? Date, previousDate)
        XCTAssertEqual(BackupCopies.automaticLocation, .local)
    }

    func testLiveGatewayCannotAccessPurchasesOrRestoreReceipts() async throws {
        let gateway = LiveStoreKitGateway()
        let offers = try await gateway.loadProducts(ids: ProductCatalog.allProductIDs)
        let entitlements = await gateway.entitledProducts()
        let restores = try await gateway.syncEntitledProducts()
        XCTAssertTrue(offers.isEmpty)
        XCTAssertTrue(entitlements.isEmpty)
        XCTAssertTrue(restores.isEmpty)
    }
}
