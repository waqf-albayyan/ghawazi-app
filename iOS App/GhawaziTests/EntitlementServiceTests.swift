import XCTest
@testable import Ghawazi

final class EntitlementServiceTests: XCTestCase {

    func testLocalCapabilitiesDoNotRequireSubscription() {
        for tier in Tier.allCases {
            let access = EntitlementService(tier: tier)
            XCTAssertNil(access.accountLimit)
            for count in [0, 2, 3, 50] {
                XCTAssertTrue(access.evaluateAddAccount(activeAccountCount: count).isAllowed)
            }
            for feature: PremiumFeature in [.advancedReports, .additionalAccounts, .dashboardCustomization] {
                XCTAssertTrue(access.evaluate(feature).isAllowed)
            }
        }
    }

    func testNoTierAloneAuthorizesHostedExecution() {
        for tier in Tier.allCases {
            let access = EntitlementService(tier: tier)
            XCTAssertFalse(access.isEntitled(to: .cloudAI))
            XCTAssertFalse(access.isEntitled(to: .cloudSync))
        }
    }

    func testOnDeviceDefaultsToEnabledRespectingStoredOptOut() throws {
        let suite = "local-ai." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(FeatureFlags.persistedAIEnabled(defaults: defaults))
        XCTAssertTrue(EntitlementService.makeAIClient(deviceCapable: .available).isAvailable)
        defaults.set(false, forKey: FeatureFlags.aiEnabledDefaultsKey)
        XCTAssertFalse(FeatureFlags.persistedAIEnabled(defaults: defaults))
        XCTAssertFalse(defaults.bool(forKey: ConsentKind.ai.defaultsKey))
    }

    func testCloudRequiresVerifiedTermAndCurrentConsentingAccount() throws {
        let suite = "cloud-ai." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tokenStore = InMemoryTokenStore()
        let userID = UUID().uuidString
        let now = Date()
        defer {
            defaults.removePersistentDomain(forName: suite)
            CloudAIComposition.clearVerifiedAccess()
        }
        func eligible() -> Bool {
            CloudAIComposition.authorizedSession(defaults: defaults, tokenStore: tokenStore, now: now) != nil
        }
        func signIn(_ user: String) {
            tokenStore.save(AuthSession(userId: user, accessToken: "fixture", refreshToken: "fixture",
                                        expiresAt: now.addingTimeInterval(60)))
        }
        func verify(lifetime: Bool = false, expiry: Date? = nil, right: Bool = true) {
            CloudAIComposition.setVerifiedAccess(userID: userID, lifetime: lifetime,
                                                 premiumExpiresAt: expiry, cloudAI: right)
        }
        CloudAIComposition.clearVerifiedAccess()
        signIn(userID)
        XCTAssertFalse(eligible())
        verify(expiry: now.addingTimeInterval(1))
        XCTAssertFalse(eligible())
        defaults.set(true, forKey: ConsentKind.ai.defaultsKey)
        XCTAssertTrue(eligible())
        ClockHighWaterStore(defaults: defaults).advance(now: now.addingTimeInterval(2))
        XCTAssertFalse(eligible(), "rolling back the device clock cannot revive the grant")
        defaults.removeObject(forKey: ClockHighWaterStore.storageKey)
        verify(expiry: now)
        XCTAssertFalse(eligible())
        verify()
        XCTAssertFalse(eligible())
        verify(lifetime: true, expiry: now.addingTimeInterval(-1))
        XCTAssertFalse(eligible())
        verify(lifetime: true)
        XCTAssertFalse(eligible())
        let expiry = now.addingTimeInterval(3600)
        verify(lifetime: true, expiry: expiry, right: false)
        XCTAssertFalse(eligible())
        verify(expiry: expiry)
        let client = try XCTUnwrap(CloudAIComposition.makeClient(
            userID: userID,
            config: SupabaseConfig(url: try XCTUnwrap(URL(string: "https://example.invalid")), anonKey: "fixture"),
            defaults: defaults, tokenStore: tokenStore
        ))
        XCTAssertTrue(client.isAvailable)
        let other = UUID().uuidString
        signIn(other)
        XCTAssertFalse(eligible())
        CloudAIComposition.setVerifiedAccess(userID: other, lifetime: false, premiumExpiresAt: expiry, cloudAI: true)
        XCTAssertTrue(eligible())
        XCTAssertFalse(client.isAvailable, "a cached client cannot borrow the new account’s grant")
        verify(expiry: expiry)
        tokenStore.clear()
        XCTAssertFalse(eligible())
        signIn(userID)
        defaults.set(false, forKey: ConsentKind.ai.defaultsKey)
        XCTAssertFalse(eligible())
        XCTAssertFalse(client.isAvailable)
        defaults.set(true, forKey: ConsentKind.ai.defaultsKey)
        CloudAIComposition.clearVerifiedAccess()
        XCTAssertFalse(eligible())
    }

    func testLocalAIRespectsDeviceAndUserToggle() {
        let noDevice = EntitlementService.makeAIClient(userEnabled: true, deviceCapable: .unsupported,
                                                        cloudFallback: UnavailableAIClient(reason: .requiresPremium))
        XCTAssertEqual(noDevice.availability.unavailableReason, .deviceUnsupported)

        // `userEnabled` is the on-device toggle only, so the cloud tier must be explicitly stubbed out
        // (as an unconsented `CloudAIClient` reports itself) for this to be an on-device-only assertion.
        let offByUser = EntitlementService.makeAIClient(userEnabled: false, deviceCapable: .available,
                                                        cloudFallback: UnavailableAIClient(reason: .disabledByUser))
        XCTAssertEqual(offByUser.availability.unavailableReason, .disabledByUser)
    }

    /// FIX-1 (audit): a model still downloading must surface `.modelNotReady`, distinct from
    /// `.deviceUnsupported`, all the way through the factory.
    func testLocalAIModelNotReadySurfacesDistinctReason() {
        let client = EntitlementService.makeAIClient(userEnabled: true, deviceCapable: .notReady,
                                                      cloudFallback: UnavailableAIClient(reason: .requiresPremium))
        XCTAssertEqual(client.availability.unavailableReason, .modelNotReady)
    }
}
