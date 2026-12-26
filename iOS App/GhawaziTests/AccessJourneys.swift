import Foundation
import SwiftData
import XCTest

@testable import Ghawazi

@MainActor
final class AccessJourneys: XCTestCase {
    private let retired = OwnedEntitlement(productID: "net.albayyan.ghawazi.lifetime", expirationDate: nil)
    private let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    private var expiry: Date { now.addingTimeInterval(3_600) }

    func testNewACCESS_OfflineLocalEntryAndSupportedAIWithoutCloud() async throws {
        let app = try install()
        XCTAssertEqual(app.auth.state, .localOnly)
        XCTAssertFalse(app.consent.isGranted(.ai))
        XCTAssertFalse(app.consent.isGranted(.cloudSync))
        XCTAssertEqual(app.localAI.availability, .available)
        let account = try await app.addAccount()
        let row = try await app.addRow(to: account)
        let reopened = try app.reopen()
        try await reopened.assertRows([row])
        XCTAssertTrue(reopened.auth.isLocalOnly)
        XCTAssertEqual(reopened.localAI.availability, .available)
        try await reopened.assertNoHosting(rights: reopened.denied, at: now)
    }

    func testReturningACCESS_PreferencesSurviveSignOutAndReauthentication() async throws {
        let app = try install()
        try await app.signIn()
        app.defaults.set(false, forKey: FeatureFlags.aiEnabledDefaultsKey)
        let editor = DashboardLayoutStore(defaults: app.defaults)
        editor.moveTabs(fromOffsets: IndexSet(integer: 2), toOffset: 1)
        editor.setTab(.accounts, enabled: false)
        let upgraded = try app.reopen()
        XCTAssertEqual(upgraded.auth.currentUserId, app.user.uuidString)
        XCTAssertEqual(upgraded.localAI.availability, .unavailable(.disabledByUser))
        XCTAssertEqual(upgraded.tabs, [.home, .reports, .transactions, .settings])
        await upgraded.auth.signOut()
        let signedOut = try app.reopen()
        XCTAssertTrue(signedOut.auth.isLocalOnly)
        try await signedOut.signIn()
        let returned = try signedOut.reopen()
        XCTAssertEqual(returned.auth.currentUserId, app.user.uuidString)
        XCTAssertEqual(returned.tabs, upgraded.tabs)
        XCTAssertEqual(returned.localAI.availability, .unavailable(.disabledByUser))
    }

    func testTrialACCESS_ExpiryWhileOpenKeepsTabsAndNeverAuthorizesHosting() async throws {
        let app = try install()
        try await app.signIn()
        app.grantBoth()
        DashboardLayoutStore(defaults: app.defaults).setTab(.reports, enabled: false)
        let trial = InMemoryTrialStore(start: now.addingTimeInterval(-86_400))
        let marker = try XCTUnwrap(trial.state(now: now))
        let coordinator = app.coordinator(trial: trial)
        for instant in [now, marker.end] {
            let trusted = ClockHighWaterStore(defaults: app.defaults).advance(now: instant)
            XCTAssertEqual(marker.isActive(now: now, highWater: trusted), instant == now)
            let tier = await coordinator.refresh()
            XCTAssertEqual(tier, .free)
            try await app.assertNoHosting(rights: app.denied, at: instant)
            XCTAssertEqual(app.tabs, [.home, .transactions, .accounts, .settings])
        }
        let reopened = try app.reopen()
        XCTAssertEqual(reopened.coordinator(trial: trial).tier, .free)
        XCTAssertEqual(reopened.tabs, [.home, .transactions, .accounts, .settings])
    }

    func testReferralACCESS_PromoProfileAndOldConsentDoNotGrantAccess() async throws {
        let app = try install()
        try await app.signIn()
        app.grantBoth()
        let profile = ProfileWire(
            user_id: app.user.uuidString, email: nil, subscription_status: "free",
            subscription_source: nil, subscription_expires_at: nil,
            promoPremiumUntil: SyncDate.string(expiry))
        let reopened = try app.reopen()
        XCTAssertTrue(reopened.consent.isGranted(.ai))
        XCTAssertTrue(reopened.consent.isGranted(.cloudSync))
        let tier = await reopened.coordinator(profile: Profile(row: profile)).refresh()
        XCTAssertEqual(tier, .free)
        XCTAssertEqual(try reopened.reopen().coordinator().tier, .free)
        try await reopened.assertNoHosting(rights: reopened.denied, at: now)
    }

    func testPremiumACCESS_RestoreSignInConsentRetryAndExpiry() async throws {
        let app = try install()
        let owned = OwnedEntitlement(productID: ProductCatalog.premiumMonthly, expirationDate: expiry)
        let tier = await app.store([owned]).restore()
        XCTAssertEqual(tier, .premium)
        XCTAssertEqual(app.cache.load()?.expiresAt, expiry)
        XCTAssertTrue(app.auth.isLocalOnly)
        XCTAssertFalse(EntitlementService(tier: tier).isEntitled(to: .cloudSync))
        let account = try await app.addAccount()
        let row = try await app.addRow(to: account)
        try await app.signIn()
        let rights = try await app.claim(expiring: expiry)
        XCTAssertEqual(rights.userId, app.user)
        XCTAssertEqual(rights.premiumExpiresAt, SyncDate.string(expiry))
        XCTAssertThrowsError(try LegacyServiceRights.validated(JSONEncoder().encode(rights), for: UUID()))
        let cloud = app.cloud(rights, at: now)
        let beforeConsent = await cloud.normalizeMerchant("Example")
        XCTAssertNil(beforeConsent)
        XCTAssertTrue(app.egress.isEmpty)
        try await app.expectDenied(rights, error: .identityChanged)
        app.consent.grant(.cloudSync)
        XCTAssertFalse(cloud.availability.isAvailable)
        app.consent.grant(.ai)
        let normalized = await cloud.normalizeMerchant("Example")
        XCTAssertEqual(normalized, "Store")
        let consent = app.consent
        let limited = app.cloud(rights, at: now, onRetry: { consent.revoke(.ai) })
        let cancelled = await limited.normalizeMerchant("Example")
        XCTAssertNil(cancelled)
        XCTAssertFalse(consent.isGranted(.ai))
        XCTAssertFalse(cloud.availability.isAvailable)
        XCTAssertTrue(consent.isGranted(.cloudSync))

        let auth = app.auth
        await app.server.beforePull { await auth.signOut() }
        try await app.expectDenied(rights, error: .identityChanged)
        let uncommitted = try await app.mirror.load()
        XCTAssertNil(uncommitted.cursor)
        await app.server.assertCalls(pulls: 1, pushes: 0)
        let other = try app.reopen(user: UUID())
        try await other.signIn()
        other.consent.grant(.ai)
        let crossAccount = await cloud.normalizeMerchant("Example")
        XCTAssertNil(crossAccount)
        try await other.expectDenied(rights, error: .identityChanged)
        try await app.signIn()
        XCTAssertTrue(cloud.availability.isAvailable)

        await app.server.beforePull { throw SyncError.server(status: 503) }
        try await app.expectDenied(rights, error: .server(status: 503))
        try await app.assertRows([row])
        let retry = try app.reopen()
        let result = try await retry.sync(rights)
        XCTAssertTrue(result.isComplete)
        XCTAssertFalse(result.downloadOnly)
        XCTAssertEqual(result.push.transactionsPushed, 1)
        let repeatSync = try await retry.reopen().sync(rights)
        XCTAssertEqual(repeatSync.push.transactionsPushed, 0)
        retry.consent.grant(.ai)
        try await retry.assertExpiry(rights, at: expiry, account: account)
        let sent = await app.server.sentRows
        XCTAssertEqual(sent, [row.id.uuidString])
        await retry.auth.signOut()
        XCTAssertFalse(cloud.availability.isAvailable)
        try await retry.reopen().expectDenied(rights, error: .identityChanged)
    }

    func testLapsedACCESS_ReplayedDownloadPreservesLocalWritesAndOwner() async throws {
        let app = try install()
        try await app.signIn()
        app.grantBoth()
        let rights = app.download(expired: now.addingTimeInterval(-86_400))
        let local = try await app.addAccount()
        let draft = try await app.addRow(to: local)
        let remote = await app.server.seed()
        for pass in 1...2 {
            let device = try app.reopen()
            let result = try await device.sync(rights)
            XCTAssertTrue(result.isComplete && result.downloadOnly)
            XCTAssertEqual(result.pull.transactionsApplied, pass == 1 ? 1 : 0)
            try await device.assertRows([draft, remote])
            let ai = await device.cloud(rights, at: now).normalizeMerchant("Example")
            XCTAssertNil(ai)
            XCTAssertTrue(device.egress.isEmpty)
        }
        let another = UUID()
        let switched = try app.reopen(user: another)
        try await switched.signIn()
        try await switched.expectDenied(rights, error: .identityChanged)
        try await switched.expectDenied(switched.download(expired: now), error: .identityChanged)
        try await app.reopen().assertRows([draft, remote])
        await app.server.assertCalls(pulls: 2, pushes: 0)
    }

    func testRETIRED_HistoricalCacheAndProductLeaveLocalLedgerFree() async throws {
        let app = try install()
        try await app.signIn()
        app.grantBoth()
        let account = try await app.addAccount()
        let row = try await app.addRow(to: account)
        let old = Data(#"{"tier":"lifetime","lastVerifiedAt":0}"#.utf8)
        let decoded = try JSONDecoder().decode(CachedEntitlement.self, from: old)
        XCTAssertEqual(decoded.tier, .free)
        app.cache.save(decoded)
        app.defaults.set("lifetime", forKey: FeatureFlags.tierDefaultsKey)
        let store = app.store([retired])
        let offers = await store.availableProducts()
        let owned = await store.ownedProductIDs()
        let restored = await store.restore()
        XCTAssertTrue(offers.isEmpty)
        XCTAssertTrue(owned.isEmpty)
        XCTAssertEqual(restored, .free)
        let reopened = try app.reopen()
        XCTAssertEqual(FeatureFlags.persistedTier(defaults: reopened.defaults), .free)
        XCTAssertFalse(reopened.coordinator().tier.isPaid)
        for language in ["en", "ar"] {
            let locale = Locale(identifier: language)
            XCTAssertFalse(decoded.tier.tagline(locale: locale).localizedCaseInsensitiveContains("iCloud"))
        }
        try await reopened.assertRows([row])
        let rights = try reopened.oldRights(expiring: nil, download: false)
        XCTAssertFalse(rights.lifetime)
        try await reopened.assertNoHosting(rights: rights, at: now)
    }

    func testMIXED_RetiredReceiptCannotChangeEitherOrderingOrExtendService() async throws {
        let paid = OwnedEntitlement(productID: ProductCatalog.premiumYearly, expirationDate: expiry)
        for receipts in [[paid, retired], [retired, paid]] {
            let app = try install()
            let store = app.store(receipts)
            let restored = await store.restore()
            let owned = await store.ownedProductIDs()
            XCTAssertEqual(restored, .premium)
            XCTAssertEqual(owned, [paid.productID])
            XCTAssertEqual(app.cache.load()?.expiresAt, expiry)
            XCTAssertEqual(ProductCatalog.resolve(fromOwned: receipts, now: expiry).tier, .free)
            try await app.signIn()
            let device = try app.reopen()
            XCTAssertEqual(device.coordinator().tier, .premium)
            let rights = try device.oldRights(expiring: expiry, download: true)
            XCTAssertFalse(rights.lifetime)
            XCTAssertFalse(device.cloud(rights, at: now).availability.isAvailable)
            device.grantBoth()
            let normalized = await device.cloud(rights, at: now).normalizeMerchant("Example")
            XCTAssertEqual(normalized, "Store")
            let account = try await device.addAccount()
            let row = try await device.addRow(to: account)
            let result = try await device.sync(rights)
            XCTAssertTrue(result.isComplete && !result.downloadOnly)
            try await device.assertExpiry(rights, at: expiry, account: account)
            let sent = await device.server.sentRows
            XCTAssertEqual(sent, [row.id.uuidString])
        }
    }

    func testRESET_LatePageCannotRepopulateClearedDeviceOrDeletePeerRows() async throws {
        let app = try install()
        let peer = try install(user: app.user, server: app.server)
        let remote = await app.server.seed()
        let rights = try app.oldRights(expiring: expiry, download: true)
        for device in [app, peer] {
            try await device.signIn()
            device.consent.grant(.cloudSync)
            let first = try await device.sync(rights)
            XCTAssertTrue(first.isComplete)
            try await device.assertRows([remote])
        }
        let generation = try app.recovery.generation()
        let recovery = app.recovery
        let rows = app.rows
        await app.server.beforePull {
            try await recovery.withReset { try await rows.deleteAll() }
        }
        try await app.expectDenied(rights, error: .recoverySuspended)
        let reopened = try app.reopen()
        XCTAssertTrue(reopened.recovery.isSuspended)
        XCTAssertNotEqual(try reopened.recovery.generation(), generation)
        let mirror = try await reopened.mirror.load()
        XCTAssertNil(mirror.cursor)
        XCTAssertTrue(mirror.transactions.isEmpty)
        try await reopened.expectDenied(rights, error: .recoverySuspended)
        try await reopened.assertRows([])
        let peerPass = try await peer.reopen().sync(rights)
        XCTAssertTrue(peerPass.isComplete)
        try await peer.reopen().assertRows([remote])
        await app.server.assertCalls(pulls: 4, pushes: 3)
        let sends = await app.server.sentRows
        XCTAssertTrue(sends.isEmpty)
    }

    func testCUTOFF_RefreshedDownloadDenialPreservesExistingCopy() async throws {
        let app = try install()
        try await app.signIn()
        app.grantBoth()
        let remote = await app.server.seed()
        // Only the server knows the final term across all customers. Replay its two verdicts.
        let finalTerm = now.addingTimeInterval(-90 * 86_400)
        let individualTerm = finalTerm.addingTimeInterval(-86_400)
        let cutoff = finalTerm.addingTimeInterval(90 * 86_400)
        let before = try await app.refreshDownload(expired: individualTerm, at: cutoff.addingTimeInterval(-1), cutoff: cutoff)
        let first = try await app.sync(before)
        XCTAssertTrue(first.downloadOnly && first.isComplete)
        XCTAssertFalse(before.canUseAI(at: cutoff.addingTimeInterval(-1)))
        for instant in [cutoff, cutoff.addingTimeInterval(1)] {
            let reopened = try app.reopen()
            let after = try await reopened.refreshDownload(expired: individualTerm, at: instant, cutoff: cutoff)
            XCTAssertFalse(after.remoteDownload)
            XCTAssertFalse(after.canUpload(at: instant))
            try await reopened.expectDenied(after, error: .notEntitled)
            try await reopened.assertRows([remote])
        }
        await app.server.assertCalls(pulls: 1, pushes: 0)
    }

    func testDELETE_CancelFailureAndRetryUsingIsolatedDeletionComponents() async throws {
        let app = try install()
        try await app.signIn()
        app.grantBoth()
        let account = try await app.addAccount()
        let row = try await app.addRow(to: account)
        let paid = OwnedEntitlement(productID: ProductCatalog.premiumMonthly, expirationDate: expiry)
        let tier = await app.store([paid]).restore()
        XCTAssertEqual(tier, .premium)
        do {
            try await app.deletion("cancel").deleteAccount()
            XCTFail("Expected transport cancellation")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }
        do {
            try await app.deletion("offline").deleteAccount()
            XCTFail("Expected server refusal")
        } catch AccountDeletionError.server(status: 503) {}
        let retry = try app.reopen()
        try await retry.assertRows([row])
        XCTAssertTrue(retry.auth.isSignedIn)
        XCTAssertEqual(retry.coordinator().tier, .premium)

        // Component coverage only. AppEnvironment.deleteAccount unconditionally invokes
        // global wipers, even with an injected deletion client. Never call it in this host.
        try await retry.deletion("ok").deleteAccount()
        try await retry.rows.deleteAll()
        try await retry.accounts.deleteAll()
        retry.cache.clear()
        retry.defaults.removePersistentDomain(forName: retry.suite)
        await retry.auth.signOut()
        let reopened = try retry.reopen()
        try await reopened.assertRows([])
        let accounts = try await reopened.accounts.fetchAll(includeArchived: true)
        XCTAssertTrue(accounts.isEmpty)
        XCTAssertNil(reopened.cache.load())
        XCTAssertEqual(reopened.coordinator().tier, .free)
        XCTAssertTrue(reopened.auth.isLocalOnly)
        XCTAssertFalse(reopened.consent.isGranted(.cloudSync))
        XCTAssertFalse(reopened.consent.isGranted(.ai))
        do {
            try await reopened.deletion("ok").deleteAccount()
            XCTFail("An erased session cannot request another deletion")
        } catch ProfileError.notAuthenticated {}
    }
}

extension AccessJourneys {
    fileprivate func install(user: UUID = UUID(), server: Gateway = Gateway()) throws -> Device {
        let suite = "AccessJourneys." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Edge.self]
        let session = URLSession(configuration: config)
        addTeardownBlock {
            session.invalidateAndCancel()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: root)
        }
        return try Device(
            user: user, suite: suite, root: root, server: server, session: session,
            tokens: InMemoryTokenStore(), cache: InMemoryEntitlementCacheStore())
    }

    @MainActor
    fileprivate struct Device {
        let user: UUID
        let suite: String
        let root: URL
        let server: Gateway
        let session: URLSession
        let tokens: InMemoryTokenStore
        let cache: InMemoryEntitlementCacheStore
        let defaults: UserDefaults
        let auth: AuthService
        let consent: ConsentLedger
        let egress: DataEgressLedger
        let rows: Rows
        let accounts: AccountStore
        let mirror: FileSyncStateStore
        let recovery: SyncRecovery
        let service: SyncService

        init(
            user: UUID, suite: String, root: URL, server: Gateway, session: URLSession,
            tokens: InMemoryTokenStore, cache: InMemoryEntitlementCacheStore
        ) throws {
            self.user = user
            self.suite = suite
            self.root = root
            self.server = server
            self.session = session
            self.tokens = tokens
            self.cache = cache
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            auth = AuthService(backend: Login(user: user), tokenStore: tokens)
            consent = ConsentLedger(defaults: defaults)
            egress = DataEgressLedger(defaults: defaults)
            let schema = Schema([TransactionDTO.self, AccountDTO.self])
            let config = ModelConfiguration(url: root.appendingPathComponent("ledger.store"), cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: config)
            rows = Rows(container: container)
            accounts = AccountStore(modelContainer: container)
            mirror = FileSyncStateStore(url: root.appendingPathComponent(SyncFileLocations.syncStateFileName))
            recovery = SyncRecovery(url: root.appendingPathComponent(SyncFileLocations.recoveryFileName))
            service = SyncService(
                transactions: rows, accounts: accounts, client: server, store: mirror,
                deviceId: suite, egressLedger: nil, recovery: recovery, recoverableDeletions: nil)
        }

        func reopen(user: UUID? = nil) throws -> Device {
            try Device(
                user: user ?? self.user, suite: suite, root: root, server: server,
                session: session, tokens: tokens, cache: cache)
        }

        var tabs: [NavDestination] { DashboardLayoutStore(defaults: defaults).layout.enabledTabs }

        var localAI: AIClient {
            EntitlementService.makeAIClient(
                userEnabled: FeatureFlags.persistedAIEnabled(defaults: defaults),
                deviceCapable: .available, telemetry: AIRoutingTelemetry(defaults: defaults))
        }

        func signIn() async throws {
            try await auth.signInWithApple(idToken: "synthetic", rawNonce: UUID().uuidString)
            XCTAssertEqual(auth.currentUserId, user.uuidString)
        }

        func grantBoth() {
            consent.grant(.ai)
            consent.grant(.cloudSync)
        }

        func coordinator(profile: Profile? = nil, trial: InMemoryTrialStore? = nil) -> EntitlementCoordinator {
            EntitlementCoordinator(
                cache: cache, profileClient: profile, storeKitEntitlements: { [] },
                trial: trial, clock: ClockHighWaterStore(defaults: defaults))
        }

        func store(_ receipts: [OwnedEntitlement]) -> PurchaseService {
            PurchaseService(gateway: Receipts(items: receipts), entitlementCache: cache, onTierResolved: { _ in })
        }

        func addAccount() async throws -> Account {
            let account = Account(name: "Local", type: .debit, currency: .omr)
            try await accounts.insert(account)
            return account
        }

        func addRow(to account: Account) async throws -> Transaction {
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)
            let row = Transaction(
                accountId: account.id, amount: Money(amountMinor: 3_125, currency: .omr),
                direction: .debit, date: stamp, createdAt: stamp)
            try await rows.insert(row)
            return row
        }

        func assertRows(_ expected: [Transaction], file: StaticString = #filePath, line: UInt = #line) async throws {
            let found = try await rows.fetchAll()
            XCTAssertEqual(found.count, expected.count, file: file, line: line)
            for row in expected {
                let item = found.first { $0.id == row.id }
                XCTAssertEqual(item?.accountId, row.accountId, file: file, line: line)
                XCTAssertEqual(item?.amount, row.amount, file: file, line: line)
                XCTAssertEqual(item?.direction, row.direction, file: file, line: line)
            }
        }

        var denied: LegacyServiceRights {
            LegacyServiceRights(
                userId: user, premiumExpiresAt: nil, cloudAI: false,
                remoteDownload: false, remoteWrite: false)
        }

        func download(expired: Date) -> LegacyServiceRights {
            LegacyServiceRights(
                userId: user, premiumExpiresAt: SyncDate.string(expired), cloudAI: false,
                remoteDownload: true, remoteWrite: false)
        }

        func oldRights(expiring: Date?, download: Bool) throws -> LegacyServiceRights {
            var payload: [String: Any] = [
                "userId": user.uuidString, "lifetime": true, "cloudAI": true,
                "remoteWrite": true, "remoteDownload": download,
            ]
            payload["premiumExpiresAt"] = expiring.map(SyncDate.string)
            return try LegacyServiceRights.validated(JSONSerialization.data(withJSONObject: payload), for: user)
        }

        func sync(_ rights: LegacyServiceRights) async throws -> SyncOutcome {
            try await service.sync(rights: rights) { [auth, consent] in
                consent.isGranted(.cloudSync) && auth.currentUserId == rights.userId.uuidString
            }
        }

        func expectDenied(
            _ rights: LegacyServiceRights, error: SyncError,
            file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            do {
                _ = try await sync(rights)
                XCTFail("Sync unexpectedly succeeded", file: file, line: line)
            } catch let actual as SyncError {
                XCTAssertEqual(actual, error, file: file, line: line)
            }
        }

        func assertNoHosting(rights: LegacyServiceRights, at instant: Date) async throws {
            XCTAssertFalse(rights.canUseAI(at: instant))
            XCTAssertFalse(rights.canUpload(at: instant))
            let result = await cloud(rights, at: instant).normalizeMerchant("Example")
            XCTAssertNil(result)
            XCTAssertTrue(egress.isEmpty)
            try await expectDenied(rights, error: .notEntitled)
            await server.assertCalls(pulls: 0, pushes: 0)
        }

        func assertExpiry(_ rights: LegacyServiceRights, at end: Date, account: Account) async throws {
            XCTAssertTrue(rights.canUpload(at: end.addingTimeInterval(-1)))
            XCTAssertTrue(rights.canUseAI(at: end.addingTimeInterval(-1)))
            XCTAssertFalse(rights.canUpload(at: end))
            XCTAssertFalse(rights.canUseAI(at: end))
            let before = egress.events().count
            let denied = await cloud(rights, at: end).normalizeMerchant("Example")
            XCTAssertNil(denied)
            XCTAssertEqual(egress.events().count, before)
            ClockHighWaterStore(defaults: defaults).advance(now: end)
            let lapsed = try reopen()
            XCTAssertEqual(lapsed.coordinator().tier, .free)
            let original = try await lapsed.rows.fetchAll()
            XCTAssertEqual(original.count, 1)
            let pending = try await lapsed.addRow(to: account)
            let remote = await server.seed()
            let result = try await lapsed.sync(download(expired: end))
            XCTAssertTrue(result.downloadOnly && result.isComplete)
            XCTAssertEqual(result.push.chunks, 0)
            try await lapsed.reopen().assertRows(original + [pending, remote])
        }

        // All HTTP clients are bound to an ephemeral URLProtocol-only fixture and reserved .invalid hosts.
        func config(_ scenario: String) -> SupabaseConfig {
            SupabaseConfig(url: URL(string: "https://\(scenario).invalid")!, anonKey: "fixture")
        }

        func deletion(_ scenario: String) -> HTTPAccountDeletionClient {
            HTTPAccountDeletionClient(
                config: config(scenario), accessToken: { [tokens] in tokens.load()?.accessToken },
                session: session)
        }

        func claim(expiring: Date) async throws -> LegacyServiceRights {
            let client = LegacyServiceClient(config: config("paid.\(Int(expiring.timeIntervalSince1970))"), session: session)
            return try await client.request(for: user, token: XCTUnwrap(auth.accessToken), signedPurchase: "fixture")
        }

        func refreshDownload(expired: Date, at instant: Date, cutoff: Date) async throws -> LegacyServiceRights {
            // Fixture routing only. Exercise the client's actual GET and account validation at each instant.
            let scenario = instant < cutoff ? "recovery" : "closed"
            let client = LegacyServiceClient(
                config: config("\(scenario).\(Int(expired.timeIntervalSince1970))"), session: session)
            return try await client.request(for: user, token: XCTUnwrap(auth.accessToken))
        }

        // Inject a grant per client. CloudAIComposition.setVerifiedAccess changes global process state.
        func cloud(
            _ rights: LegacyServiceRights, at instant: Date,
            onRetry: (@Sendable () -> Void)? = nil
        ) -> CloudAIClient {
            let grant = VerifiedCloudAIGrant(
                userID: rights.userId,
                premiumExpiresAt: rights.premiumExpiresAt.flatMap(SyncDate.date),
                cloudAI: rights.cloudAI)
            return CloudAIClient(
                config: config(onRetry == nil ? "ok" : "limited"),
                accessToken: { [tokens, consent] in
                    guard let session = tokens.load(), session.expiresAt > instant,
                        grant.allows(
                            sessionUserID: UUID(uuidString: session.userId),
                            consent: consent.isGranted(.ai), now: instant)
                    else { return nil }
                    return session.accessToken
                }, session: session, cloudConsent: { [consent] in consent.isGranted(.ai) },
                egressLedger: egress, onRetryWait: onRetry)
        }
    }
}

extension AccessJourneys {
    fileprivate struct Login: AuthBackend {
        let user: UUID
        func signInWithApple(idToken: String, rawNonce: String) async throws -> AuthSession {
            AuthSession(
                userId: user.uuidString, accessToken: user.uuidString,
                refreshToken: UUID().uuidString, expiresAt: Date().addingTimeInterval(86_400))
        }
        func requestOTP(_ identifier: OTPIdentifier) async throws { throw AuthError.backendNotConfigured }
        func verifyOTP(_ identifier: OTPIdentifier, token: String) async throws -> AuthSession {
            throw AuthError.backendNotConfigured
        }
        func signOut(accessToken: String) async throws {}
    }

    fileprivate struct Profile: ProfileClient {
        let row: ProfileWire
        func fetchProfile() async throws -> ProfileWire? { row }
        func updateEmail(_ email: String) async throws { XCTFail("Unexpected profile change") }
        func updateImproveOptIn(_ enabled: Bool) async throws { XCTFail("Unexpected profile change") }
    }

    fileprivate struct Receipts: StoreKitGateway {
        let items: [OwnedEntitlement]
        func loadProducts(ids: [String]) async throws -> [PurchasableProduct] {
            // An obsolete catalog can still return the retired item even if it was not requested.
            items.map { PurchasableProduct(id: $0.productID, displayName: "Old", displayPrice: "", tier: .premium) }
        }
        func purchase(productID: String) async throws -> StorePurchaseOutcome {
            XCTFail("Unexpected purchase")
            throw PurchaseError.productNotFound
        }
        func entitledProductIDs() async -> Set<String> { Set(items.map(\.productID)) }
        func syncEntitlements() async throws -> Set<String> { await entitledProductIDs() }
        func entitledProducts() async -> [OwnedEntitlement] { items }
        func syncEntitledProducts() async throws -> [OwnedEntitlement] { items }
    }

    // TransactionStore writes mutate a process-wide checkpoint even for a temporary container.
    // Use production reads and SwiftData DTOs without switching that global path under other tests.
    fileprivate actor Rows: TransactionRepository {
        let reader: TransactionStore
        init(container: ModelContainer) { reader = TransactionStore(modelContainer: container) }

        func fetch(id: UUID) async throws -> Transaction? { try await reader.fetch(id: id) }
        func fetch(query: TransactionQuery) async throws -> [Transaction] { try await reader.fetch(query: query) }
        func fetchAll() async throws -> [Transaction] { try await reader.fetchAll() }

        func insert(_ transaction: Transaction) async throws {
            let context = ModelContext(reader.modelContainer)
            context.insert(TransactionDTO(transaction: transaction))
            try context.save()
        }

        func deleteAll() async throws {
            let context = ModelContext(reader.modelContainer)
            try context.delete(model: TransactionDTO.self)
            try context.save()
        }

        func update(_ transaction: Transaction) async throws { throw SyncError.malformedResponse }
        func delete(id: UUID) async throws { throw SyncError.malformedResponse }
        func deleteRawMessage(id: UUID) async throws { throw SyncError.malformedResponse }
    }

    fileprivate actor Gateway: SyncClient {
        private var accounts: [String: AccountWire] = [:]
        private var rows: [String: TransactionWire] = [:]
        private var pulls = 0
        private var pushes = 0
        private(set) var sentRows: [String] = []
        private var hook: (@Sendable () async throws -> Void)?

        func seed() -> Transaction {
            let account = Account(name: "Remote", type: .debit, currency: .omr)
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)
            let row = Transaction(
                accountId: account.id, amount: Money(amountMinor: 8_000, currency: .omr),
                direction: .debit, date: stamp, createdAt: stamp)
            accounts[account.id.uuidString] = AccountWire(account)
            rows[row.id.uuidString] = TransactionWire(row)
            return row
        }

        func beforePull(_ work: @escaping @Sendable () async throws -> Void) { hook = work }

        func pull(deviceId: String, since: String?) async throws -> SyncPullResponse {
            pulls += 1
            // Deliberately replay a complete snapshot under a fresh cursor, including on a second device.
            let page = SyncPullResponse(
                accounts: Array(accounts.values), transactions: Array(rows.values),
                cursor: "snapshot-\(pulls)", hasMore: false)
            let work = hook
            hook = nil
            try await work?()
            return page
        }

        func push(
            deviceId: String, accounts: [AccountWire], transactions: [TransactionWire],
            idempotencyKey: String
        ) async throws -> SyncPushResponse {
            pushes += 1
            XCTAssertNotNil(UUID(uuidString: idempotencyKey))
            XCTAssertTrue(accounts.allSatisfy { $0.deletedAt == nil })
            XCTAssertTrue(transactions.allSatisfy { $0.deletedAt == nil })
            for account in accounts { self.accounts[account.id] = account }
            for row in transactions {
                sentRows.append(row.id)
                rows[row.id] = row
            }
            return SyncPushResponse(
                accounts: .init(upserted: accounts.count),
                transactions: .init(upserted: transactions.count), serverTime: SyncDate.string(Date()))
        }

        func assertCalls(pulls: Int, pushes: Int, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(self.pulls, pulls, file: file, line: line)
            XCTAssertEqual(self.pushes, pushes, file: file, line: line)
        }
    }

    fileprivate final class Edge: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let host = url.host, host.hasSuffix(".invalid"),
                request.value(forHTTPHeaderField: "apikey") == "fixture",
                let bearer = request.value(forHTTPHeaderField: "Authorization"), bearer.hasPrefix("Bearer "),
                let owner = UUID(uuidString: String(bearer.dropFirst(7)))
            else {
                XCTFail("Missing synthetic authorization or unexpected request")
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let status: Int
            let body: String
            if url.path != "/functions/v1/claim-purchase" { XCTAssertEqual(request.httpMethod, "POST") }
            switch (url.path, host) {
            case ("/functions/v1/delete-account", "cancel.invalid"):
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                return
            case ("/functions/v1/delete-account", "offline.invalid"):
                status = 503
                body = "{}"
            case ("/functions/v1/delete-account", "ok.invalid"):
                status = 200
                body = "{}"
            case ("/functions/v1/ai-normalize-merchant", "limited.invalid"):
                status = 429
                body = #"{"retry_after":0}"#
            case ("/functions/v1/ai-normalize-merchant", "ok.invalid"):
                status = 200
                body = #"{"canonical":"Store","confidence":"high"}"#
            case ("/functions/v1/claim-purchase", _):
                let parts = host.split(separator: ".")
                guard parts.count == 3, let seconds = TimeInterval(String(parts[1])) else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                let paid = parts[0] == "paid"
                let download = paid || parts[0] == "recovery"
                XCTAssertEqual(request.httpMethod, paid ? "POST" : "GET")
                let term = SyncDate.string(Date(timeIntervalSince1970: seconds))
                status = 200
                body = """
                    {"userId":"\(owner.uuidString)","premiumExpiresAt":"\(term)",
                     "cloudAI":\(paid),"remoteDownload":\(download),"remoteWrite":\(paid)}
                    """
            default:
                XCTFail("Unexpected endpoint")
                client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
