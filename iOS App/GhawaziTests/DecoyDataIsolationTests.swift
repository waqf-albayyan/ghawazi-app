// SEC-242 / SEC-324 / SEC-056 — the isolation guarantees the duress/decoy + erasure paths depend on.
//
// These sit alongside DecoyScopeTests (SEC-047) and pin the pieces the shipped fixes already put in
// place (RootTabView.enterDecoy → WidgetSnapshotWriter.publishDecoyMask; LocalDataWiper.wipeAll;
// DecoyScope.make), but which had no headless coverage:
//  • SEC-324 (wipe): the clear-then-clear idempotency contract wipeAll() relies on — a re-run is a no-op.
//  • SEC-056 (mask isolation): entering decoy overwrites any real widget snapshot with a masked one, so
//    no real balance/spend can survive on the Home-Screen widget under coercion.
//  • SEC-242 (race): publishDecoyMask is synchronous — the masked snapshot is persisted BEFORE the decoy
//    repositories are built, so there is no window where the widget still shows real figures.
//
// ISOLATION (why this is a separate file): the deferred item was held back because a naive wipe/mask test
// would exercise the SHARED default Keychain services + the real App-Group suite and pollute the
// entitlement/trial suites. So every test here drives INJECTED stores only — UUID-suffixed Keychain
// service/account overrides and a dedicated `UserDefaults(suiteName:)` — and tears them down. The real
// default services (`net.albayyan.ghawazi.entitlement/.trial/.duresspin`, configured App Group)
// are never touched. The one real artifact we do read — the widget snapshot file — is backed up in
// setUp and restored in tearDown.
import XCTest
import Security
@testable import Ghawazi

final class DecoyDataIsolationTests: XCTestCase {

    /// Unique per test method so parallel/re-run Keychain items never collide, and so nothing leaks into
    /// the production service names the app (and the other suites) use.
    private var suffix = ""
    private var suiteName = ""
    private var suite: UserDefaults!

    /// Backup of the real widget snapshot file, so the SEC-056/242 tests can write to it and restore.
    private var snapshotBackup: Data?

    override func setUp() {
        super.setUp()
        suffix = UUID().uuidString
        suiteName = "test.decoy.\(suffix)"
        suite = UserDefaults(suiteName: suiteName)
        snapshotBackup = try? Data(contentsOf: WidgetSnapshotStore.fileURL)
    }

    override func tearDown() {
        // Drop the temp UserDefaults suite entirely.
        suite?.removePersistentDomain(forName: suiteName)
        UserDefaults().removeSuite(named: suiteName)
        // Clear every temp Keychain item any test in this file might have created (idempotent).
        KeychainEntitlementCacheStore(service: entService, account: "tier").clear()
        KeychainPINStore(service: pinService, account: "pins").clear()
        KeychainPINAttemptStore(service: pinService, account: "attempts").clearAttempts()
        KeychainTrialStore(service: trialService, account: "start").clear()
        LocalDataWiper.clearBackupKey(service: backupService, account: "auto-backup-key")
        // Restore the real widget snapshot file to its pre-test state.
        let url = WidgetSnapshotStore.fileURL
        if let backup = snapshotBackup {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? backup.write(to: url)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        super.tearDown()
    }

    private var entService: String { "test.ent.\(suffix)" }
    private var pinService: String { "test.pin.\(suffix)" }
    private var trialService: String { "test.trial.\(suffix)" }
    private var backupService: String { "test.backup.\(suffix)" }

    /// Root-cause guard (not an S-11/clock issue, verified by tracing): `project.yml` intentionally sets
    /// `CODE_SIGNING_ALLOWED[sdk=iphonesimulator*] = NO` ("so local builds/tests stay green without a
    /// team" — see that file's comment) so this test target's simulator build runs completely unsigned
    /// (adhoc, no TeamIdentifier). An unsigned process has no application-identifier, so the Data
    /// Protection Keychain (`kSecUseDataProtectionKeychain`) that every `Keychain*Store` in this app uses
    /// can't establish an access group, and every real `SecItemAdd`/`SecItemCopyMatching` for a
    /// `WhenUnlocked*`/`AfterFirstUnlock*` item fails closed with `errSecMissingEntitlement` (-34018) —
    /// confirmed by tracing `KeychainEntitlementCacheStore.save()`/`macKey()` directly. Every OTHER
    /// suite in this repo sidesteps this by injecting in-memory fakes; this file is the only one that
    /// deliberately drives the REAL Keychain-backed stores (see the header above), so it is the only one
    /// that can observe the gap. Changing the signing setting is a build/infra change outside this fix's
    /// scope (and would need a real Developer Team wired in for CI), so instead: probe once per test
    /// process whether this environment can actually persist a Keychain item at all, and skip the
    /// affected round-trip assertions when it can't — they still run for real on a signed build (device,
    /// or CI with signing configured), where this probe passes and the full SEC-324 guarantee is proven.
    private static let keychainPersistenceIsAvailable: Bool = {
        let service = "test.keychain-probe.\(UUID().uuidString)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "probe",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: Data([1]),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else { return false }
        var deleteQuery = query
        deleteQuery.removeValue(forKey: kSecValueData as String)
        deleteQuery.removeValue(forKey: kSecAttrAccessible as String)
        SecItemDelete(deleteQuery as CFDictionary)
        return true
    }()

    /// Call at the top of a test that round-trips a REAL Keychain-backed store, so an unsigned local/CI
    /// build (see `keychainPersistenceIsAvailable`'s doc) skips gracefully instead of failing on an
    /// environment limitation unrelated to the code under test.
    private func skipUnlessKeychainPersists() throws {
        try XCTSkipUnless(
            Self.keychainPersistenceIsAvailable,
            "Real Keychain item persistence is unavailable in this build (unsigned simulator build — "
                + "see project.yml's CODE_SIGNING_ALLOWED[sdk=iphonesimulator*] comment). Requires a "
                + "signed build (device or properly-provisioned CI) to exercise this assertion for real."
        )
    }

    // MARK: - SEC-324: erasure clears each store and re-running is a no-op

    /// wipeAll() clears the entitlement cache, PIN + attempt counter, and trial marker via each store's
    /// `clear()`. Prove that contract — and its idempotency — against TEMP-service stores that mirror the
    /// exact items wipeAll() deletes, without touching the shared default services.
    func testEntitlementCacheClearIsIdempotent() throws {
        try skipUnlessKeychainPersists()
        let store = KeychainEntitlementCacheStore(service: entService, account: "tier")
        store.save(CachedEntitlement(tier: .premium, lastVerifiedAt: Date(), expiresAt: nil))
        XCTAssertNotNil(store.load(), "precondition: a cached entitlement exists to clear")
        store.clear()
        XCTAssertNil(store.load(), "erasure must drop the cached tier")
        store.clear()   // re-run
        XCTAssertNil(store.load(), "re-running the wipe is a safe no-op")
    }

    func testDuressPINAndAttemptCounterClearIsIdempotent() throws {
        try skipUnlessKeychainPersists()
        let svc = DuressPINService(
            store: KeychainPINStore(service: pinService, account: "pins"),
            hasher: SHA256PINHasher(),
            attempts: KeychainPINAttemptStore(service: pinService, account: "attempts"))
        try svc.setRealPIN("246810")
        try svc.setDuressPIN("135799")
        XCTAssertTrue(svc.isPINSet, "precondition: a PIN is configured")

        let attempts = KeychainPINAttemptStore(service: pinService, account: "attempts")
        attempts.saveAttempts(PINAttemptState(consecutiveFailures: 3, lockedUntil: nil))
        XCTAssertEqual(attempts.loadAttempts().consecutiveFailures, 3, "precondition: lockout state exists")

        // Mirror wipeAll's two Keychain clears (PIN hashes + attempt counter live under separate accounts).
        svc.clearAll()
        attempts.clearAttempts()
        XCTAssertFalse(svc.isPINSet, "erasure must drop the real+duress PIN")
        XCTAssertEqual(attempts.loadAttempts().consecutiveFailures, 0, "erasure must reset the lockout counter")

        svc.clearAll()             // re-run
        attempts.clearAttempts()   // re-run
        XCTAssertFalse(svc.isPINSet)
        XCTAssertEqual(attempts.loadAttempts().consecutiveFailures, 0, "re-running the wipe is a safe no-op")
    }

    func testTrialMarkerClearIsIdempotent() throws {
        try skipUnlessKeychainPersists()
        let store = KeychainTrialStore(service: trialService, account: "start")
        store.startIfNeeded(now: Date())
        XCTAssertNotNil(store.state(now: Date()), "precondition: a trial marker exists")
        store.clear()
        XCTAssertNil(store.state(now: Date()), "erasure must drop the trial marker")
        store.clear()   // re-run
        XCTAssertNil(store.state(now: Date()), "re-running the wipe is a safe no-op")
    }

    func testBackupKeyClearIsIdempotent() {
        // The auto-backup key clear is a direct LocalDataWiper API with injectable service/account.
        // Deleting an absent item must be a no-op success, and a second delete must not crash.
        LocalDataWiper.clearBackupKey(service: backupService, account: "auto-backup-key")
        LocalDataWiper.clearBackupKey(service: backupService, account: "auto-backup-key")
    }

    func testAppGroupSuiteClearIsIdempotent() {
        // wipeAll clears the App-Group widget-snapshot suite via `removePersistentDomain`. Exercise that
        // exact call against a temp suite (never the configured App Group).
        suite.set("11500", forKey: "ghawazi.widget.lastBalance")
        suite.set(true, forKey: "ghawazi.widget.hasPreset")
        XCTAssertNotNil(suite.string(forKey: "ghawazi.widget.lastBalance"), "precondition: suite has data")

        suite.removePersistentDomain(forName: suiteName)
        XCTAssertNil(suite.string(forKey: "ghawazi.widget.lastBalance"), "erasure must clear the suite")
        XCTAssertFalse(suite.bool(forKey: "ghawazi.widget.hasPreset"))

        suite.removePersistentDomain(forName: suiteName)   // re-run
        XCTAssertNil(suite.string(forKey: "ghawazi.widget.lastBalance"), "re-running the wipe is a safe no-op")
    }

    // MARK: - SEC-056: entering decoy masks the widget snapshot (no real figures survive)

    func testDecoyMaskOverwritesRealSnapshotWithNoAmounts() {
        // Seed the snapshot with REAL figures, as if the app had just published a live balance.
        let real = WidgetSnapshot(
            balance: [WidgetMoney(amountMinor: 11_500, currencyCode: "OMR", scale: 3)],
            todaySpend: [WidgetMoney(amountMinor: 2_300, currencyCode: "OMR", scale: 3)],
            todayCount: 4, scopeLabel: "All", isBalanceHidden: false,
            tierRaw: Tier.premium.rawValue, updatedAt: Date())
        WidgetSnapshotStore.write(real)
        XCTAssertFalse(WidgetSnapshotStore.read()?.balance.isEmpty ?? true,
                       "precondition: a real (non-empty) snapshot is present")

        // Entering decoy publishes the mask. resolvedTier is threaded so the tier read never hits the
        // shared Keychain authority.
        WidgetSnapshotWriter.publishDecoyMask(scopeLabel: "All", resolvedTier: .premium)

        let masked = WidgetSnapshotStore.read()
        XCTAssertNotNil(masked)
        XCTAssertTrue(masked!.balance.isEmpty, "decoy mask must carry no balance amount")
        XCTAssertTrue(masked!.todaySpend.isEmpty, "decoy mask must carry no spend amount")
        XCTAssertEqual(masked!.todayCount, 0)
        XCTAssertTrue(masked!.isBalanceHidden, "decoy mask forces the hidden flag on")
        // The premium tier is preserved so paid widget families still self-gate, but with no data.
        XCTAssertEqual(masked!.tierRaw, Tier.premium.rawValue)
    }

    func testWriteWithDecoyActiveShortCircuitsRealFigures() {
        // The `write(...)` publish path must, when decoyActive is true, emit the mask WITHOUT ever
        // computing real balance/spend from the accounts+transactions handed to it.
        WidgetSnapshotWriter.write(
            scope: .combinedAll,
            scopeLabel: "All",
            accounts: SampleData.accounts,
            transactions: SampleData.transactions,
            snapshots: [],
            isBalanceHidden: false,
            decoyActive: true,
            resolvedTier: .free)

        let snapshot = WidgetSnapshotStore.read()
        XCTAssertNotNil(snapshot)
        XCTAssertTrue(snapshot!.balance.isEmpty, "decoyActive must short-circuit before any real balance is written")
        XCTAssertTrue(snapshot!.todaySpend.isEmpty)
        XCTAssertEqual(snapshot!.todayCount, 0)
        XCTAssertTrue(snapshot!.isBalanceHidden)
    }

    /// PF-I — the new analytic-row `write` overload (RootTabView's coalesced foreground pass) must honor
    /// the SAME decoy short-circuit as the `transactions:` overload above: no real balance/spend computed
    /// or published while `decoyActive` is true.
    func testWriteWithRowsAndDecoyActiveShortCircuitsRealFigures() {
        let rows = SampleData.transactions.map { transaction in
            TransactionDTO(transaction: transaction).analyticRow
        }
        WidgetSnapshotWriter.write(
            scope: .combinedAll,
            scopeLabel: "All",
            accounts: SampleData.accounts,
            rows: rows,
            snapshots: [],
            isBalanceHidden: false,
            decoyActive: true,
            resolvedTier: .free)

        let snapshot = WidgetSnapshotStore.read()
        XCTAssertNotNil(snapshot)
        XCTAssertTrue(snapshot!.balance.isEmpty, "decoyActive must short-circuit before any real balance is written")
        XCTAssertTrue(snapshot!.todaySpend.isEmpty)
        XCTAssertEqual(snapshot!.todayCount, 0)
        XCTAssertTrue(snapshot!.isBalanceHidden)
    }

    // MARK: - SEC-242: the mask is persisted BEFORE the decoy scope surfaces data

    func testMaskIsWrittenBeforeDecoyScopeExposesData() async throws {
        // Reproduce enterDecoy's ordering: publishDecoyMask() first, THEN build the decoy scope. Because
        // publishDecoyMask is synchronous, by the time the decoy repositories exist the snapshot is
        // already masked — there is no interval where the decoy UI is live but the widget still shows real
        // figures.
        WidgetSnapshotWriter.publishDecoyMask(scopeLabel: "All", resolvedTier: .free)
        let maskedBeforeScope = WidgetSnapshotStore.read()
        XCTAssertTrue(maskedBeforeScope?.balance.isEmpty ?? false,
                      "the mask must already be persisted before the decoy scope is constructed")

        let scope = DecoyScope.make()
        let decoyTx = try await scope.transactionRepository.fetchAll()
        XCTAssertEqual(decoyTx.count, SampleData.transactions.count,
                       "the decoy surfaces sample data only after the mask is in place")
        // The snapshot the widget reads is still masked once the decoy is up.
        XCTAssertTrue(WidgetSnapshotStore.read()?.balance.isEmpty ?? false)
    }

    // MARK: - SEC-242/056: decoy repositories never mutate a live store

    func testDecoyWritesDoNotTouchTheLiveStore() async throws {
        // Stand up a "live" repository seeded with distinct data, snapshot its contents, then run
        // mutations through the decoy scope. The decoy has no bridge to the live repo, so the live data
        // must be byte-for-byte unchanged — a coding mistake that wired them together would fail here.
        let liveAccount = Account(name: "Live Salary", type: .debit, currency: .omr)
        let liveTx = Transaction(
            accountId: liveAccount.id,
            amount: Money(amountMinor: 99_000, currency: .omr),
            direction: .debit, date: Date())
        let liveRepo = DecoyTransactionRepository([liveTx])   // reuse the in-memory repo purely as a stand-in live store
        let liveBefore = try await liveRepo.fetchAll().map(\.id)

        let scope = DecoyScope.make()
        // Mutate the decoy every way it allows.
        try await scope.transactionRepository.delete(id: SampleData.transactions[0].id)
        try await scope.transactionRepository.insert(liveTx)
        try await scope.accountRepository.insert(liveAccount)

        let liveAfter = try await liveRepo.fetchAll().map(\.id)
        XCTAssertEqual(liveBefore, liveAfter, "decoy edits must never reach the live store")
        XCTAssertEqual(liveAfter, [liveTx.id], "the live store still holds exactly its own row")
    }

    // MARK: - SH-014: surfaces with no decoy counterpart are withheld under the decoy scope

    /// The Settings "More" hub launches screens that read LIVE env stores (LiabilityStore, GoalStore,
    /// BudgetStore, Zakat, salary) — none of which have decoy variants in `DecoyScope`. If the hub were
    /// reachable during a duress session it would show the user's real debts and goals, defeating the
    /// decoy's plausibility guarantee. This pins the gate; if you make the hub visible under decoy,
    /// you must first give every store it reads an isolated decoy counterpart.
    @MainActor
    func testMoreHubIsWithheldUnderDecoyScope() {
        XCTAssertFalse(SettingsHubView.showsMoreHub(isDecoy: true),
                       "the More/feature hub reads live stores and must be withheld under decoy")
        XCTAssertTrue(SettingsHubView.showsMoreHub(isDecoy: false),
                      "the genuine session keeps the hub")
    }

    /// UI-O — the promoted "What I owe" / "Upcoming" Home tiles read `LiabilityStore`/`RecurringStore`
    /// directly, exactly like the More/feature hub above, and neither store has a decoy counterpart in
    /// `DecoyScope`. Sibling assertion to `testMoreHubIsWithheldUnderDecoyScope`, pinning
    /// `HomeView.showsLiveStoreTiles` so a future change can't re-surface either tile's live data during
    /// a duress session.
    @MainActor
    func testOwedAndUpcomingHomeTilesAreWithheldUnderDecoyScope() {
        XCTAssertFalse(HomeView.showsLiveStoreTiles(isDecoy: true),
                       "the owed/upcoming Home tiles read live LiabilityStore/RecurringStore and must be withheld under decoy")
        XCTAssertTrue(HomeView.showsLiveStoreTiles(isDecoy: false),
                      "the genuine session keeps the tiles")
    }
}
