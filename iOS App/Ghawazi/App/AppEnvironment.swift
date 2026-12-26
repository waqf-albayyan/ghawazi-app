// Dependency container that injects repositories, feature flags, and services into the UI layer.
import Foundation
import Combine   // ObservableObject
import Security  // SEC-053: Keychain accessibility self-check (SecItemCopyMatching)
import os        // SEC-053: AppLog for counts-only drift logging
import UIKit

/// What one `AppEnvironment.syncNow()` call did. Distinguishing these is the point: "nothing happened
/// because you aren't premium" and "the server permanently refused 12 of your rows" are not the same
/// event, and the UI must not render them with the same warning triangle.
enum SyncNowResult: Equatable {
    /// No backend is configured (local-only build/install). Sync was never possible.
    case notConfigured
    /// Signed in, but the verified tier does not include `.cloudSync` (free, lapsed, or on trial).
    /// Not an error — the correct response is an upgrade explanation, not a failure indicator.
    case notEntitled
    /// A pass completed. Inspect `outcome` — a completed pass can still carry rejected/deferred rows.
    case succeeded(SyncOutcome)
    /// The pass threw (offline, 4xx, server error). Carries a human-readable description.
    case failed(String)

    /// True when the pass ran AND every row landed. `succeeded` alone is not enough to claim "you're in
    /// sync": the server can accept the request and still refuse individual rows (S-05), and the pull
    /// cursor can be held back by a row this build can't decode (S-07).
    var isFullyInSync: Bool {
        guard case .succeeded(let outcome) = self else { return false }
        return outcome.isComplete && !outcome.downloadOnly
    }
}

/// Owns all concrete dependencies. Inject at the app root via `.environmentObject(env)`.
///
/// Child views reach the repository via `env.repository`; they reach feature flags either through
/// `env.featureFlags` or a separate `.environmentObject(env.featureFlags)` injection so
/// `@EnvironmentObject var flags: FeatureFlags` can be used directly in leaf views.
@MainActor
final class AppEnvironment: ObservableObject {
    let repository: any TransactionRepository
    let accountRepository: any AccountRepository
    let featureFlags: FeatureFlags
    /// Local sessions start disconnected, including after an upgrade.
    let authService: AuthService
    private var authObservation: AnyCancellable?
    private(set) var rightsGeneration = 0
    @Published private(set) var serviceRights: LegacyServiceRights? {
        didSet {
            if let rights = serviceRights {
                CloudAIComposition.setVerifiedAccess(
                    userID: rights.userId.uuidString, lifetime: rights.lifetime,
                    premiumExpiresAt: rights.premiumExpiresAt.flatMap(SyncDate.date), cloudAI: rights.cloudAI)
            } else {
                CloudAIComposition.clearVerifiedAccess()
            }
        }
    }
    @Published private(set) var rightsUnavailable = false
    private var rightsRequest = 0

    func refreshServiceRights(claim: Bool = false) async throws {
        rightsRequest &+= 1
        let attempt = rightsRequest
        guard authService.currentUserId != nil else {
            serviceRights = nil
            rightsUnavailable = false
            return
        }
        do {
            let verified = try await fetchServiceRights(claimPurchases: claim)
            guard attempt == rightsRequest else { throw LegacyServiceError.identityChanged }
            serviceRights = verified
            rightsUnavailable = false
        } catch {
            if attempt == rightsRequest {
                serviceRights = nil
                rightsUnavailable = true
            }
            throw error
        }
    }
    /// Privacy-respecting metrics (v0.11.2). Opt-in and counts-only; shares its UserDefaults store with
    /// the background ingestion path so both contribute to one tally.
    let telemetry: Telemetry
    /// Local features are available independently of historical purchase state.
    let entitlement: EntitlementCoordinator

    /// Item 7 — opt-in proactive-alert preferences (large-tx, unusual-spend, digest, salary,
    /// planned-payment, review-queue, duplicate). All default OFF; mirrors FeatureFlags' @AppStorage.
    let notificationPreferences: NotificationPreferences
    /// Item 7 — the UNUserNotificationCenter bridge that localizes + schedules the pure engine's
    /// decisions. Permission is requested lazily (only when the user enables an alert), so holding it
    /// here is inert until opt-in.
    let notificationService: NotificationService

    /// The saved Home tiles and tab order apply to everyone.
    let dashboardLayoutStore: DashboardLayoutStore

    /// SH-019 — the Face-ID/passcode re-entry lock state machine, hoisted from `RootTabView`'s
    /// `@StateObject` into the single env graph so the duress-PIN path (SH-013/SH-014) and the demo-mode
    /// swap (SH-023) all read one coordination point. Off by default; previews/tests are never locked.
    /// (RootTabView must observe THIS instance — `@ObservedObject var lock = env.appLock` — for the lock
    /// screen to reflect duress/demo transitions; see hubNeeds.)
    let appLock: AppLockService

    /// SH-023 — runtime "hand-the-phone" demo mode. The arbiter holds whether demo is currently active
    /// and (mutually exclusive with stealth, per spec) clears stealth on enter. When active, the UI reads
    /// from `demoScope` — an isolated, in-memory `SampleData`-backed environment that NEVER touches the
    /// live SwiftData store or sync — and back again on exit. This object only owns the toggle + the
    /// isolated scope factory; the Settings toggle and the RootTabView swap live in other files (hubNeeds).
    let demoMode: DemoModeController

    /// Category 1 (Islamic & regional finance) on-device store: metal holdings & prices, sadaqah log,
    /// seasonal envelopes, gold goals, and the hawl clock. Free feature; nothing here leaves the device.
    ///
    /// PE-075 — lazily instantiated: its `init` runs FIVE synchronous JSON decodes, and the Islamic
    /// screen is rarely the first frame, so building it eagerly on the launch main actor wasted cold-start
    /// time. Same public accessor + type as before (callers still `env.islamicFinanceStore`); only the
    /// construction is deferred to first use. A test-injected override is honored up front (see init).

    /// PE-080 — App readiness signal.
    @Published var firstLoadSettled: Bool = false

    var islamicFinanceStore: IslamicFinanceStore {
        if let s = _islamicFinanceStore { return s }
        let s = _islamicFinanceStoreOverride ?? IslamicFinanceStore()
        _islamicFinanceStore = s
        return s
    }
    private var _islamicFinanceStore: IslamicFinanceStore?
    private let _islamicFinanceStoreOverride: IslamicFinanceStore?

    /// S12 — editable niṣāb weights store. Lazily built (screen-specific, like islamicFinanceStore).
    var nisabSettingsStore: NisabSettingsStore {
        if let s = _nisabSettingsStore { return s }
        let s = NisabSettingsStore()
        _nisabSettingsStore = s
        return s
    }
    private var _nisabSettingsStore: NisabSettingsStore?

    /// Category 2 — on-device goals/savings/envelopes store (UserDefaults+JSON, like CustomTemplateStore).
    /// PE-075 — lazily instantiated for the same reason: it decodes its lists at init and is screen-specific.
    var goalStore: GoalStore {
        if let s = _goalStore { return s }
        let s = _goalStoreOverride ?? GoalStore()
        _goalStore = s
        return s
    }
    private var _goalStore: GoalStore?
    private let _goalStoreOverride: GoalStore?
    /// Stage 15 — on-device planned/recurring payments store (UserDefaults+JSON, like GoalStore).
    /// Lazily instantiated; surfaced via Settings → More → "Upcoming & recurring".
    var recurringStore: RecurringStore {
        if let s = _recurringStore { return s }
        let s = RecurringStore()
        _recurringStore = s
        return s
    }
    private var _recurringStore: RecurringStore?
    /// F18 — on-device liabilities store (UserDefaults+JSON, like GoalStore). Surfaced via Settings →
    /// More → "What I owe", and feeds Payoff planner / Statements / Debt-to-income.
    var liabilityStore: LiabilityStore {
        if let s = _liabilityStore { return s }
        let s = LiabilityStore()
        _liabilityStore = s
        return s
    }
    private var _liabilityStore: LiabilityStore?
    /// EASE-027 — on-device sharing/household store (bill splits, who-owes-me, sub-accounts, joint goals,
    /// household ledger). Lazily instantiated like the other side-stores; surfaced via Settings → More →
    /// "Sharing & household". Local-only today (#116 server sync deferred).
    var sharingStore: SharingStore {
        if let s = _sharingStore { return s }
        let s = SharingStore()
        _sharingStore = s
        return s
    }
    private var _sharingStore: SharingStore?
    /// FEAT-002 (NF-054) — on-device recurring spending envelopes (the FREE budgeting-lite surface).
    /// Lazily instantiated; surfaced via Settings → More → "Spending envelopes". Distinct from the
    /// premium `budgetStore`.
    var recurringEnvelopeStore: RecurringEnvelopeStore {
        if let s = _recurringEnvelopeStore { return s }
        let s = RecurringEnvelopeStore()
        _recurringEnvelopeStore = s
        return s
    }
    private var _recurringEnvelopeStore: RecurringEnvelopeStore?
    /// FEAT-001 — on-device manual (non-cash) assets store. Lazily instantiated; surfaced via Accounts →
    /// "My assets". Feeds net-worth composition and the zakatable base.
    var manualAssetStore: ManualAssetStore {
        if let s = _manualAssetStore { return s }
        let s = ManualAssetStore()
        _manualAssetStore = s
        return s
    }
    private var _manualAssetStore: ManualAssetStore?
    /// F14 — on-device budgets store (UserDefaults+JSON, like GoalStore). Surfaced via Settings → More →
    /// "Budgets" (premium).
    var budgetStore: BudgetStore {
        if let s = _budgetStore { return s }
        let s = BudgetStore()
        _budgetStore = s
        return s
    }
    private var _budgetStore: BudgetStore?
    /// F17 — on-device salary/income profile (UserDefaults+JSON). Surfaced via Settings → More →
    /// "Income & salary"; also syncs the payday anchor used by pay-cycle reports/budgets.
    var salaryStore: SalaryStore {
        if let s = _salaryStore { return s }
        let s = SalaryStore()
        _salaryStore = s
        return s
    }
    private var _salaryStore: SalaryStore?
    /// Task 49 — user merchant-alias merges (on-device only). Shared with the merge UI and the ingestion
    /// path's canonicalization.
    let merchantAliasStore: MerchantAliasStore
    /// Task 46 — on-device merchant logo-pack cache (fetched once, served offline, monogram fallback).
    let merchantLogoCache: MerchantLogoCacheStore
    /// Category 12 — personalization (accent, hero metric, list density, semantic palette).
    let appearance: AppearanceSettings
    /// Category 12 — per-category icon/color overrides.
    let categoryAppearanceStore: CategoryAppearanceStore
    /// Category 13 (data, privacy & trust) on-device services.
    let egressLedger: DataEgressLedger
    /// SEC-281/282 — the auditable, individually-revocable consent ledger backing "Consent & privacy".
    /// Shared (rather than per-screen) so a toggle that lives in Settings and the dashboard that shows the
    /// audit trail write ONE trail; two instances would still agree on state (both read the canonical
    /// `UserDefaults` keys) but would split the history the user is shown.
    let consentLedger: ConsentLedger
    let hiddenAccounts: HiddenAccountStore
    let categoryLocks: CategoryPrivacyLockStore
    let parseFeedback: ParseFeedbackService
    let duressPIN: DuressPINService

    /// Right-to-erasure client (SEC#30/UX#76). nil until a backend `SupabaseConfig` is wired (INF#96);
    /// a local-only install needs no server delete, and a signed-in delete requires this to be present.
    let deletionClient: (any AccountDeletionClient)?

    // Explicit injection keeps legacy compatibility fixtures testable. The shipping
    // composition never supplies network clients, sessions, exports or referrals.
    let telemetryUploader: (any TelemetryUploading)?
    let pinnedEdgeSession: URLSession?
    let referralService: (any ReferralServing)?
    let serverExportRequestService: (any ServerExportRequesting)?
    let syncService: SyncService?

    init(
        repository: any TransactionRepository,
        accountRepository: any AccountRepository,
        featureFlags: FeatureFlags? = nil,
        authService: AuthService? = nil,
        telemetry: Telemetry = Telemetry(),
        entitlement: EntitlementCoordinator? = nil,
        appLock: AppLockService? = nil,
        demoMode: DemoModeController? = nil,
        dashboardLayoutStore: DashboardLayoutStore? = nil,
        islamicFinanceStore: IslamicFinanceStore? = nil,
        goalStore: GoalStore? = nil,
        merchantAliasStore: MerchantAliasStore? = nil,
        merchantLogoCache: MerchantLogoCacheStore? = nil,
        appearance: AppearanceSettings? = nil,
        categoryAppearanceStore: CategoryAppearanceStore? = nil,
        notificationPreferences: NotificationPreferences? = nil,
        notificationService: NotificationService? = nil,
        egressLedger: DataEgressLedger? = nil,
        consentLedger: ConsentLedger? = nil,
        hiddenAccounts: HiddenAccountStore? = nil,
        categoryLocks: CategoryPrivacyLockStore? = nil,
        parseFeedback: ParseFeedbackService? = nil,
        duressPIN: DuressPINService? = nil,
        deletionClient: (any AccountDeletionClient)? = nil,
        telemetryUploader: (any TelemetryUploading)? = nil,
        pinnedEdgeSession: URLSession? = nil,
        referralService: (any ReferralServing)? = nil,
        serverExportRequestService: (any ServerExportRequesting)? = nil,
        syncService: SyncService? = nil
    ) {
        self.repository = repository
        self.accountRepository = accountRepository
        self.dashboardLayoutStore = dashboardLayoutStore ?? DashboardLayoutStore()
        // PE-075 — keep any test-injected override but DON'T build the default eagerly; the lazy accessor
        // constructs it on first screen use so launch skips the JSON decodes.
        self._islamicFinanceStoreOverride = islamicFinanceStore
        self._islamicFinanceStore = islamicFinanceStore
        self._goalStoreOverride = goalStore
        self._goalStore = goalStore
        self.merchantAliasStore = merchantAliasStore ?? MerchantAliasStore()
        self.merchantLogoCache = merchantLogoCache ?? MerchantLogoCacheStore()
        self.appearance = appearance ?? AppearanceSettings()
        self.categoryAppearanceStore = categoryAppearanceStore ?? CategoryAppearanceStore()
        self.egressLedger = egressLedger ?? DataEgressLedger()
        self.consentLedger = consentLedger ?? ConsentLedger()
        self.hiddenAccounts = hiddenAccounts ?? HiddenAccountStore()
        self.categoryLocks = categoryLocks ?? CategoryPrivacyLockStore()
        self.duressPIN = duressPIN ?? DuressPINService()
        self.deletionClient = deletionClient
        self.telemetryUploader = telemetryUploader
        self.pinnedEdgeSession = pinnedEdgeSession
        self.referralService = referralService
        self.serverExportRequestService = serverExportRequestService
        self.syncService = syncService
        // Built inside this @MainActor init body rather than as default arguments: FeatureFlags and
        // AuthService have @MainActor-isolated initializers, and Swift evaluates default-argument
        // expressions in a nonisolated context, which would be a concurrency error.
        let flags = featureFlags ?? FeatureFlags()
        self.featureFlags = flags
        let notifPrefs = notificationPreferences ?? NotificationPreferences()
        self.notificationPreferences = notifPrefs
        self.notificationService = notificationService ?? NotificationService(preferences: notifPrefs)
        self.authService = authService ?? AuthService()
        self.telemetry = telemetry
        self.parseFeedback = parseFeedback ?? ParseFeedbackService(telemetry: telemetry)
        // SH-019 — own the lock state machine here (was a RootTabView @StateObject). @MainActor-isolated
        // init, so built in the body rather than as a default arg (same reason as FeatureFlags above).
        self.appLock = appLock ?? AppLockService()
        // SH-023 — the demo-mode arbiter. Built in the body too (@MainActor). Defaults to inactive.
        self.demoMode = demoMode ?? DemoModeController()
        self.entitlement = entitlement ?? EntitlementCoordinator(
            cache: InMemoryEntitlementCacheStore(),
            storeKitEntitlements: { [] },
            clock: nil
        )
        authObservation = self.authService.$state.removeDuplicates().dropFirst().sink { [weak self] state in
            guard let self else { return }
            self.entitlement.reset()
            rightsGeneration &+= 1
            rightsRequest &+= 1
            serviceRights = nil
            rightsUnavailable = false
            let revision = rightsGeneration
            Task { [weak self] in
                guard let self, revision == self.rightsGeneration else { return }
                await self.syncService?.cancelInFlightSync()
                guard state.isSignedIn, revision == self.rightsGeneration else { return }
                await self.refreshEntitlement()
            }
        }
    }

    /// Production environment backed by the on-disk SwiftData store. Both stores share one
    /// `ModelContainer` so transactions and accounts live in the same persistent store.
    static func live() -> AppEnvironment {
        LocalAcceptancePolicy.enforceBeforeComposition()
        let container = PersistenceController.shared.container

        // Keep ledger and recovery storage intact. Old Keychain sessions, receipts and
        // cloud preferences cannot attach a service to the new device-only session.
        retireHostedPreferences()
        return AppEnvironment(
            repository: TransactionStore(modelContainer: container),
            accountRepository: AccountStore(modelContainer: container)
        )
    }

    static func retireHostedPreferences(defaults: UserDefaults = .standard) {
        let consent = ConsentLedger(defaults: defaults)
        for kind in [ConsentKind.ai, .cloudSync, .maps, .telemetry, .templateShare] where consent.isGranted(kind) {
            consent.setGranted(kind, false)
        }
        if FeatureFlags.persistedTier(defaults: defaults) != .free {
            defaults.set(Tier.free.rawValue, forKey: FeatureFlags.tierDefaultsKey)
        }
    }

    enum ErasurePhase { case idle, deleting, retryLocal, retrying, complete }
    @Published private(set) var erasure: ErasurePhase =
        FileManager.default.fileExists(atPath: AccountDeletionService.recoveryFile.path) ? .retryLocal : .idle
    enum PaymentNotice { case recovered, unresolved }
    @Published var paymentNotice: PaymentNotice?
    @Published private(set) var isRestoring = false
    @Published private(set) var recoveryBlocked = false
    @Published private(set) var restorationGeneration = 0
    private let restoreCoordinator: DurabilityRestoreCoordinator = {
        #if DEBUG
        if LocalAcceptancePolicy.isEnabled && ProcessInfo.processInfo.arguments.contains("-ghawazi-interrupt-restore") {
            return DurabilityRestoreCoordinator(directory: DurabilityRestoreCoordinator.defaultDirectory, onSectionApplied: { domain in
                guard domain == .accounts else { return }
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                try? Data("prepared".utf8).write(to: docs.appendingPathComponent("acceptance-interruption-ready.txt"), options: .atomic)
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            })
        }
        #endif
        return .shared
    }()

    /// Recover before rendering consumers. Fresh adapters verify saved side-store values rather than cached arrays.
    func prepareDurabilityBeforeUse() async throws {
        if try await restoreCoordinator.hasPendingRecovery() {
            let verify: @Sendable () async throws -> Void = { [self] in
                try await DurabilityWriteGate.withRestore { [self] in
                    try await self.verifyDurabilityWithFreshStores()
                }
            }
            if LocalAcceptancePolicy.isEnabled {
                try await verify()
            } else {
                try await SyncRecovery.shared.withReset { try await verify() }
            }
        }
        if liabilityStore.hasPendingPayment {
            do {
                if try await liabilityStore.recoverPendingPayment(using: repository) { paymentNotice = .recovered }
            } catch {
                paymentNotice = .unresolved
            }
        }
        LocalDataExportService.expireTemporaryExports()
        startLaunchWork()
    }

    private func verifyDurabilityWithFreshStores() async throws {
        for _ in 0..<3 {
            guard UserDefaults.standard.synchronize() else { throw DurabilityArchiveError.restoreVerificationFailed }
            let container = PersistenceController.shared.container
            let registry = try DurabilityDomainRegistry(
                transactions: TransactionStore(modelContainer: container), accounts: AccountStore(modelContainer: container),
                islamicFinance: IslamicFinanceStore(), nisabSettings: NisabSettingsStore(), goals: GoalStore(),
                recurringItems: RecurringStore(), liabilities: LiabilityStore(), sharing: SharingStore(),
                recurringEnvelopes: RecurringEnvelopeStore(), manualAssets: ManualAssetStore(), budgets: BudgetStore(),
                salary: SalaryStore(), restoreCoordinator: restoreCoordinator
            )
            let outcome = try await registry.recoverInterruptedRestore()
            if outcome != .requiresFreshVerification {
                _islamicFinanceStore = nil; _nisabSettingsStore = nil; _goalStore = nil
                _recurringStore = nil; _liabilityStore = nil; _sharingStore = nil
                _recurringEnvelopeStore = nil; _manualAssetStore = nil; _budgetStore = nil; _salaryStore = nil
                restorationGeneration += 1
                return
            }
        }
        throw DurabilityArchiveError.restoreVerificationFailed
    }

    private func startLaunchWork() {
        guard !LocalAcceptancePolicy.isEnabled else { return }
        // SEC-053: audit that every expected Keychain item still carries its intended accessibility class
        // and log drift (counts only). Read-only and best-effort — off the main actor so it never blocks
        // the first frame. Skipped under XCTest so it doesn't touch the real device Keychain during tests.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            Task(priority: .utility) { KeychainAccessibilityAudit.runAndLog() }
        }
        // PE-070: v0.13.6 — seed the self-feeding learning loop once, so a fresh install categorizes
        // common merchants on day one (deterministic, offline). Idempotent — a no-op after the first
        // launch and never resurrects a seed the user later deletes. Previously ran SYNCHRONOUSLY inside
        // `live()` (a UserDefaults decode + O(seeds×categories) folds + a JSON encode) before the first
        // frame; moved into a `.utility` task like the sibling chores so it no longer blocks cold-start TTI.
        Task(priority: .utility) { LearnedRuleStore.seedIfNeeded(categories: SampleData.categories) }
        // JI-09 — ensure the shared "Inbox" account (unmapped-sender auto-ingested transactions land here)
        // exists as a real, visible `Account` row from launch, not only lazily on first ingest. Idempotent
        // (no-op once the row exists) and best-effort — a failure here just means the ingest path's own
        // `ensureUnassignedAccountExists` call creates it on first use, as before.
        Task(priority: .utility) { await IngestionComposition.ensureUnassignedAccountExists(in: self.accountRepository) }
    }

    /// The on-device JSON baseline file `FileSyncStateStore` persists to (mirrors
    /// `FileBackupDestination.localFallback`'s Application-Support root, a separate file/purpose).
    static func syncStateFileURL() -> URL {
        SyncFileLocations.applicationSupportFile(SyncFileLocations.syncStateFileName)
    }

    /// SEC-100 — where `FileRecoverableDeletionStore` stages rows deleted at a sync choke point. A sibling
    /// of the sync baseline: same Application-Support root, separate file and purpose. The store strips
    /// `rawMessage` before staging, so this file never carries raw bank text.
    static func recoverableDeletionsFileURL() -> URL {
        SyncFileLocations.applicationSupportFile(SyncFileLocations.recoverableDeletionsFileName)
    }

    /// Refresh an explicitly supplied compatibility session.
    @discardableResult
    func refreshEntitlement() async -> Tier {
        guard !LocalAcceptancePolicy.isEnabled else { return entitlement.tier }
        let generation = rightsGeneration
        let tier = await entitlement.refresh()
        if generation == rightsGeneration, authService.currentUserId != nil {
            try? await refreshServiceRights()
        }
        return tier
    }

    /// JI-01 — backstop setter for `firstLoadSettled`. `HomeView`'s own `.task` chain is the primary path
    /// that flips this to dismiss the splash, but it can be cancelled by unrelated `.id` churn before
    /// reaching its tail. `RootTabView.refreshForeground` calls this once it reaches a meaningful
    /// first-load milestone of its own, as a second, independent path.
    func markFirstLoadSettled() { firstLoadSettled = true }

    /// S-02 — run a sync pass if, and only if, a `syncService` is wired AND the user is currently entitled
    /// to `.cloudSync` (the same authoritative Keychain-backed check `SyncService.sync()` enforces
    /// internally). Never throws and never blocks anything local: a failed sync is reported, not raised.
    ///
    /// S-05/S-07 — this returns the FULL result rather than a bare `Bool`. The old `Bool` collapsed three
    /// materially different things into "false": *you are not premium*, *the network failed*, and *the
    /// server permanently refused some of your rows*. That last one is the dangerous one — rejected rows
    /// stay dirty and re-push forever, so two devices can diverge silently while the UI shows a green
    /// check. Callers must be able to tell these apart; `SyncNowResult` is what lets them.
    @discardableResult
    func syncNow(allowDownloadOnly: Bool = false) async -> SyncNowResult {
        guard let syncService else { return .notConfigured }
        guard consentLedger.isGranted(.cloudSync),
              let identity = authService.currentUserId.flatMap(UUID.init(uuidString:)),
              !isRestoring, !recoveryBlocked, !PersistenceController.needsRecoveryRestore(),
              !SyncRecovery.shared.isSuspended else { return .notEntitled }
        let generation = rightsGeneration
        do {
            if allowDownloadOnly { try await refreshServiceRights() }
            guard let rights = serviceRights, rights.userId == identity, rights.remoteDownload,
                  rights.canUpload(at: Date()) || allowDownloadOnly else { return .notEntitled }
            let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self, self.consentLedger.isGranted(.cloudSync), !self.appLock.isLocked, !self.isRestoring, !self.recoveryBlocked,
                      self.rightsGeneration == generation, self.serviceRights == rights,
                      self.authService.currentUserId.flatMap(UUID.init(uuidString:)) == identity else { return false }
                return !SyncRecovery.shared.isSuspended && !PersistenceController.needsRecoveryRestore()
            }
            // Each pass has a page budget. Yield between passes and return a truthful
            // resumable outcome on heavy backlogs rather than spin indefinitely.
            var outcome = try await syncService.sync(rights: rights, isCurrent: isCurrent)
            for _ in 0..<2 where outcome.pull.moreWork && !outcome.pull.cursorHeld {
                try await Task.sleep(nanoseconds: 300_000_000)
                guard isCurrent() else { return .notEntitled }
                outcome = try await syncService.sync(rights: rights, isCurrent: isCurrent)
            }
            guard isCurrent() else { return .notEntitled }
            recordSyncOutcome(.succeeded(outcome))
            return .succeeded(outcome)
        } catch {
            guard generation == rightsGeneration, !SyncRecovery.shared.isSuspended,
                  authService.currentUserId.flatMap(UUID.init(uuidString:)) == identity else { return .notEntitled }
            let result = SyncNowResult.failed(String(localized: "settings.sync.failed"))
            recordSyncOutcome(result)
            return result
        }
    }

    func clearLocalHistory() async throws {
        guard !isRestoring, !recoveryBlocked, !appLock.isLocked,
              !PersistenceController.needsRecoveryRestore() else { throw SyncError.recoverySuspended }
        await syncService?.cancelInFlightSync()
        let repository = self.repository
        try await SyncRecovery.shared.withReset {
            try await repository.deleteAll()
        }
        for key in [SyncStatusKeys.lastAttemptAt, SyncStatusKeys.lastRejectedRows,
                    SyncStatusKeys.lastDeferredRows, SyncStatusKeys.lastCursorHeld,
                    SyncStatusKeys.lastErrorDescription] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        IngestionComposition.skippedDuplicates.clear()
        PendingParseStore().clear()
        restorationGeneration &+= 1
        await refreshWidgetSnapshot()
    }

    func reconnectSync() throws {
        guard !isRestoring, !recoveryBlocked, !appLock.isLocked, !PersistenceController.needsRecoveryRestore(),
              let rights = serviceRights, rights.remoteDownload,
              authService.currentUserId.flatMap(UUID.init(uuidString:)) == rights.userId else {
            throw SyncError.recoverySuspended
        }
        try SyncRecovery.shared.resume()
    }

    private func recordSyncOutcome(_ result: SyncNowResult, defaults: UserDefaults = .standard, now: Date = Date()) {
        defaults.set(now, forKey: SyncStatusKeys.lastAttemptAt)
        switch result {
        case .succeeded(let outcome):
            defaults.set(outcome.push.rejectedRows, forKey: SyncStatusKeys.lastRejectedRows)
            defaults.set(outcome.pull.deferredRows, forKey: SyncStatusKeys.lastDeferredRows)
            defaults.set(outcome.pull.cursorHeld || outcome.pull.moreWork, forKey: SyncStatusKeys.lastCursorHeld)
            defaults.removeObject(forKey: SyncStatusKeys.lastErrorDescription)
        case .failed(let message):
            defaults.set(message, forKey: SyncStatusKeys.lastErrorDescription)
        case .notConfigured, .notEntitled:
            break
        }
    }

    /// UserDefaults keys a Settings row reads to report the last sync result (S-05/S-07).
    enum SyncStatusKeys {
        static let lastAttemptAt = "ghawazi.sync.lastAttemptAt"
        static let lastRejectedRows = "ghawazi.sync.lastRejectedRows"
        static let lastDeferredRows = "ghawazi.sync.lastDeferredRows"
        static let lastCursorHeld = "ghawazi.sync.lastCursorHeld"
        static let lastErrorDescription = "ghawazi.sync.lastErrorDescription"
    }

    /// A6 — upload the counts-only telemetry snapshot if, and only if, the user has opted in
    /// ("Share anonymous diagnostics"), a backend uploader is wired, and we haven't uploaded recently.
    /// Throttled to at most once per `minInterval` (default 12h) via a persisted timestamp, so frequent
    /// relaunches don't spam the sink; the timestamp advances on a successful (2xx) upload OR a
    /// non-retryable (4xx) rejection (SYS-19), so a signed-in-but-unauthorized user backs off instead of
    /// re-POSTing every launch. An offline / not-signed-in / 5xx attempt is retryable and simply retries
    /// next launch. Counts only — never PII.
    func uploadTelemetryIfNeeded(now: Date = Date(), minInterval: TimeInterval = 12 * 3600,
                                 defaults: UserDefaults = .standard) async {
        guard !LocalAcceptancePolicy.isEnabled, telemetry.isEnabled, let uploader = telemetryUploader else { return }
        let key = "ghawazi.telemetry.lastUpload"
        if let last = defaults.object(forKey: key) as? Date, now.timeIntervalSince(last) < minInterval {
            return
        }
        // SYS-18: re-check consent at the last moment via `snapshotForUpload()`, which returns nil while
        // disabled. A withdrawal that lands after the `isEnabled` guard above (which also reset() the
        // counters) can't ship a stale/zeroed snapshot.
        guard let snap = telemetry.snapshotForUpload() else { return }
        // SYS-19: advance the throttle on success OR a non-retryable 4xx; only a retryable failure
        // (offline / no token / 5xx) leaves the timestamp so we try again next launch.
        switch await uploader.uploadResult(snap) {
        case .success, .nonRetryable:
            defaults.set(now, forKey: key)
        case .retryable:
            break
        }
    }

    /// SH-061 — record (counts-only, OPT-IN) whether TLS pinning is engaged this launch, so an accidental
    /// unpinned release is observable post-ship. We deliberately keep this OUT of the cross-file
    /// `Telemetry` type (which a parallel owner controls) and store it as a self-contained pair of
    /// counters in the SAME UserDefaults suite, gated on the SAME `telemetry.isEnabled` opt-in. It is a
    /// boolean state, so we keep just the latest value plus a "recorded at all" marker — never PII, never
    /// uploaded on its own (it rides along only if a future snapshot includes it). A no-op when the user
    /// has not opted into diagnostics. Returns the recorded value for tests.
    @discardableResult
    func recordPinningState(active: Bool, defaults: UserDefaults = .standard) -> Bool? {
        guard telemetry.isEnabled else { return nil }
        defaults.set(active, forKey: Self.pinningActiveDefaultsKey)
        defaults.set(true, forKey: Self.pinningStateRecordedDefaultsKey)
        return active
    }

    /// Latest recorded pinning-active flag (counts-only diagnostics), or `nil` if never recorded / opted
    /// out. Surfaced for a debug screen and tests; never auto-uploaded.
    func lastRecordedPinningActive(defaults: UserDefaults = .standard) -> Bool? {
        guard defaults.bool(forKey: Self.pinningStateRecordedDefaultsKey) else { return nil }
        return defaults.bool(forKey: Self.pinningActiveDefaultsKey)
    }

    nonisolated static let pinningActiveDefaultsKey = "ghawazi.telemetry.pinningActive"
    nonisolated static let pinningStateRecordedDefaultsKey = "ghawazi.telemetry.pinningStateRecorded"

    /// SH-023 — build the ISOLATED, in-memory demo environment the UI swaps onto in demo mode. Backed by
    /// an in-memory `PersistenceController` seeded from `SampleData` (deterministic, redacted, free — no
    /// AI), with stealth-incompatible privacy stores forced into a safe demo posture. It shares NOTHING
    /// with the live store and is never synced (it has no deletion/telemetry-upload clients wired), so
    /// handing the phone to someone reveals only synthetic data. Idempotent per call: each call builds a
    /// fresh in-memory scope. The caller (RootTabView, via `demoMode.isActive`) decides when to present
    /// it; this factory just constructs it. Returns `nil` if the in-memory seed fails (caller stays live).
    static func makeDemoEnvironment() async -> AppEnvironment? {
        let container = PersistenceController(inMemory: true).container
        let txStore = TransactionStore(modelContainer: container)
        let acctStore = AccountStore(modelContainer: container)
        // Seed the redacted sample cohort into the throwaway in-memory store only.
        do {
            try await SampleData.seedAccounts(into: acctStore)
            try await SampleData.seed(into: txStore)
        } catch {
            return nil   // never fall back to the LIVE store for demo; caller keeps showing real data
        }
        return AppEnvironment(repository: txStore, accountRepository: acctStore)
    }

    /// FB1-60 / PERF-249 — recompute the Home-Screen widget snapshot and reload the widget timelines.
    ///
    /// This primary overload takes ALREADY-MATERIALIZED rows plus the active `scope` and entitlement
    /// `tier`, so a caller that has just fetched the tables (RootTabView's PE-072 pass) does not pay for
    /// a second full-table read, and the widget honors the caller's real scope/tier instead of a
    /// hardcoded `.combinedAll` + a redundant Keychain tier read. Best-effort; reuses the same pure
    /// services as the dashboard so the widget never disagrees with the app.
    func refreshWidgetSnapshot(
        accounts: [Account],
        transactions: [Transaction],
        scope: BalanceScope,
        tier: Tier,
        now: Date = Date()
    ) async {
        guard !LocalAcceptancePolicy.isEnabled, !appLock.isLocked else { return }
        let snapshots = try? LedgerReadFiles.balanceSnapshots()
        let hidden = UserDefaults.standard.bool(forKey: HomeViewModel.balanceHiddenDefaultsKey)
        WidgetSnapshotWriter.write(
            scope: scope, scopeLabel: scope.displayLabel(accounts: accounts),
            accounts: accounts, transactions: transactions, snapshots: snapshots,
            isBalanceHidden: hidden, now: now, resolvedTier: tier)
    }

    /// PF-I — analytic-row overload for a caller (RootTabView's coalesced foreground pass) that already
    /// holds the lightweight PERF-31 projection instead of full domain models, so the widget publish never
    /// forces a second full-column fetch just to get a `[Transaction]`.
    func refreshWidgetSnapshot(
        accounts: [Account],
        rows: [TransactionAnalyticRow],
        scope: BalanceScope,
        tier: Tier,
        now: Date = Date()
    ) async {
        guard !LocalAcceptancePolicy.isEnabled, !appLock.isLocked else { return }
        let snapshots = try? LedgerReadFiles.balanceSnapshots()
        let hidden = UserDefaults.standard.bool(forKey: HomeViewModel.balanceHiddenDefaultsKey)
        WidgetSnapshotWriter.write(
            scope: scope, scopeLabel: scope.displayLabel(accounts: accounts),
            accounts: accounts, rows: rows, snapshots: snapshots,
            isBalanceHidden: hidden, now: now, resolvedTier: tier)
    }

    /// FB1-60 / PERF-249 — convenience overload for callers that lack a materialized snapshot
    /// (SettingsView, ImportFromOtherAppView). Self-fetches both tables and falls back to the default
    /// combined-all scope; the tier stays the verified Keychain authority (WidgetSnapshotWriter resolves
    /// it when `resolvedTier` is nil), so scope is NOT over-widened for these one-off refresh sites.
    func refreshWidgetSnapshot(now: Date = Date()) async {
        guard !LocalAcceptancePolicy.isEnabled, !appLock.isLocked else { return }
        guard let accounts = try? await accountRepository.fetchAll(),
              let transactions = try? await repository.fetchAll(), !appLock.isLocked else {
            if appLock.isLocked || UserDefaults.standard.bool(forKey: HomeViewModel.balanceHiddenDefaultsKey) {
                WidgetSnapshotWriter.publishDecoyMask()
            }
            return
        }
        let snapshots = try? LedgerReadFiles.balanceSnapshots()
        let scope = BalanceScope.combinedAll
        let hidden = UserDefaults.standard.bool(forKey: HomeViewModel.balanceHiddenDefaultsKey)
        WidgetSnapshotWriter.write(
            scope: scope, scopeLabel: scope.displayLabel(accounts: accounts),
            accounts: accounts, transactions: transactions, snapshots: snapshots,
            isBalanceHidden: hidden, now: now)
    }

    /// S14-6 — delete receipt images that are past the retention window or orphaned (no matching
    /// transaction). Fetches the live transaction ids so an orphan left by a deleted transaction is
    /// swept too. Best-effort and off the main actor; a failure never blocks launch/scene changes.
    ///
    /// PF-I: takes the id set directly (not `[Transaction]`) — this sweep only ever reads `.id`, so a
    /// caller that already has the lightweight PERF-31 analytic-row projection (RootTabView's coalesced
    /// foreground pass) can hand over just the ids instead of a full domain-model fetch.
    func purgeExpiredReceipts(now: Date = Date(), ids preloaded: Set<UUID>? = nil) async {
        guard !LocalAcceptancePolicy.isEnabled else { return }
        // Orphan deletion needs an AUTHORITATIVE id set. If the fetch fails (e.g. the SwiftData store is
        // still initializing/contended at cold launch), ABORT this sweep — treating a failed fetch as
        // "no valid ids" would mark every receipt an orphan and wipe valid, in-window images.
        // PERF-003: a caller that already has an authoritative fetch (RootTabView.refreshForeground)
        // passes the ids here so we don't run a SECOND full-table fetch. A `nil` preloaded value means "no
        // caller-supplied set" → fetch our own; the caller only passes a non-nil set on a *successful*
        // fetch, so the fail-safe abort still holds (on the caller's failure it calls us with no argument).
        let ids: Set<UUID>
        if let preloaded {
            ids = preloaded
        } else {
            guard let fetched = try? await repository.fetchAll() else { return }
            ids = Set(fetched.map(\.id))
        }
        let policy = ReceiptRetentionPolicy.current()
        _ = await Task.detached(priority: .utility) {
            ReceiptImageStore.purge(policy: policy, validIds: ids, now: now)
        }.value
    }

    /// Right-to-erasure (SEC#30 / BAC#71 / UX#76). For a SIGNED-IN account the server delete must
    /// succeed first — we never wipe the device while leaving server data orphaned — and it requires a
    /// wired deletion client (INF#96). Then wipe ALL local data (SwiftData store, every on-device
    /// UserDefaults store, the Keychain entitlement, auth tokens) and sign out, returning the app to a
    /// fresh local-only state. A local-only install (no account) just runs the local wipe.
    func deleteAccount() async throws {
        guard !isRestoring, erasure == .idle || erasure == .retryLocal else {
            throw AccountDeletionError.serverUnavailable
        }
        let retry = erasure == .retryLocal
        erasure = retry ? .retrying : .deleting
        let service = AccountDeletionService(
            authService: authService, deletionClient: deletionClient,
            cancelSync: { await self.syncService?.cancelInFlightSync() },
            deleteTransactions: { try await self.repository.deleteAll() },
            deleteAccounts: { try await self.accountRepository.deleteAll() },
            clearIngestion: {
                IngestionComposition.skippedDuplicates.clear()
                PendingParseStore().clear()
            },
            clearReceipts: { ReceiptImageStore.clear() },
            wipeDevice: { LocalDataWiper.wipeAll() },
            egressLedger: egressLedger,
            purgeAI: { AIResultCache.purgeAll() },
            hiddenAccounts: hiddenAccounts, categoryLocks: categoryLocks,
            parseFeedback: parseFeedback, duressPIN: duressPIN,
            clearNotifications: { self.notificationService.clearAll() },
            resetEntitlement: { self.entitlement.reset() },
            recoveryURL: AccountDeletionService.recoveryFile
        )
        do {
            try await service.deleteAccount()
            erasure = .complete
        } catch {
            erasure = retry || (error as? AccountDeletionError) == .partialLocalWipe ? .retryLocal : .idle
            throw error
        }
    }

    /// v0.11.1 — on a DEBUG/TestFlight build, seed the redacted demo cohort once (when the store is
    /// empty) so testers land on realistic, redacted data. No-op on App Store release builds and after
    /// the tester has any data of their own. Best-effort: a seeding failure never blocks launch.
    func seedDemoCohortIfNeeded() async {
        guard SampleData.isDemoCohortBuild else { return }
        _ = try? await SampleData.seedDemoCohort(
            accountRepository: accountRepository,
            transactionRepository: repository
        )
    }

    /// Category 13 — build the local (offline, password-encrypted) data export service wired to the live
    /// repositories + egress ledger.
    func makeLocalDataExportService() -> LocalDataExportService {
        let registry = makeDurabilityRegistry()
        return LocalDataExportService(
            transactionRepository: repository,
            accountRepository: accountRepository,
            egressLedger: egressLedger,
            durabilityRegistry: registry
        )
    }

    /// DATA-001 — the one production composition seam for all canonical user-authored finance stores.
    /// Construction cannot fail while this closed list contains exactly one adapter per enum case; a
    /// programmer changing one side without the other trips the registry invariant immediately.
    private func makeDurabilityRegistry() -> DurabilityDomainRegistry {
        do {
            return try DurabilityDomainRegistry(
                transactions: repository,
                accounts: accountRepository,
                islamicFinance: islamicFinanceStore,
                nisabSettings: nisabSettingsStore,
                goals: goalStore,
                recurringItems: recurringStore,
                liabilities: liabilityStore,
                sharing: sharingStore,
                recurringEnvelopes: recurringEnvelopeStore,
                manualAssets: manualAssetStore,
                budgets: budgetStore,
                salary: salaryStore, restoreCoordinator: restoreCoordinator
            )
        } catch {
            preconditionFailure("Invalid durability manifest: \(error)")
        }
    }

    func makeRestoreService() -> BackupService {
        // The shared chooser discovers backup destinations independently of its import service.
        makeBackupService(destination: FileBackupDestination(url: FileManager.default.temporaryDirectory.appendingPathComponent("unused")))
    }

    func makeBackupService(destination: any BackupDestination) -> BackupService {
        BackupService(
            transactions: repository,
            accounts: accountRepository,
            destination: destination,
            isEncryptionEnabled: true,
            keyProvider: KeychainBackupKeyStore(),
            durabilityRegistry: makeDurabilityRegistry(),
            afterDurabilityRestore: { [self] in
                do { try await self.verifyDurabilityWithFreshStores() }
                catch { await MainActor.run { self.recoveryBlocked = true }; throw error }
            },
            restoreActivity: { [self] active in await MainActor.run { self.isRestoring = active } },
            syncRecovery: LocalAcceptancePolicy.isEnabled ? nil : .shared
        )
    }

    // MARK: - D-01: auto-backup scheduling (debounced on background, ≤ once/day)

    /// UserDefaults keys a Settings row can read to show "last backed up" / a backup error (D-01).
    enum AutoBackupKeys {
        static let lastBackupAt = "ghawazi.backup.lastBackupAt"
        static let lastErrorDescription = "ghawazi.backup.lastErrorDescription"
    }

    private var backupInProgress = false

    func performAutoBackupIfNeeded(
        now: Date = Date(), minInterval: TimeInterval = 24 * 3600, defaults: UserDefaults = .standard
    ) async {
        guard !LocalAcceptancePolicy.isEnabled, !backupInProgress, !isRestoring, !recoveryBlocked,
              !PersistenceController.needsRecoveryRestore(), !demoMode.isActive else { return }
        backupInProgress = true
        defer { backupInProgress = false }
        do {
            try await BackupCopies.refresh(now: now, minInterval: minInterval, defaults: defaults) { destination in
                self.makeBackupService(destination: destination)
            }
            defaults.removeObject(forKey: AutoBackupKeys.lastErrorDescription)
        } catch {
            defaults.set(String(localized: "backup.verify.failed"), forKey: AutoBackupKeys.lastErrorDescription)
        }
    }

    static func preview() -> AppEnvironment {
        let container = PersistenceController.preview.container
        return AppEnvironment(
            repository: TransactionStore(modelContainer: container),
            accountRepository: AccountStore(modelContainer: container)
        )
    }
}

// MARK: - SH-023: runtime demo ("hand-the-phone") mode arbiter

/// Observable wrapper around the existing `PrivacyModeArbiter` (SH-024, in BalanceService.swift) so the
/// UI can bind to the runtime demo toggle. The arbiter already owns the demo/stealth **mutual-exclusion**
/// invariant and the canonical UserDefaults keys; this type adds the published `isActive` + the isolated
/// in-memory scope contract, and routes every mutation THROUGH the arbiter (so entering demo clears
/// stealth, exactly per spec) — it never invents its own keys.
///
/// Demo data is deterministic, redacted `SampleData` served from an ISOLATED in-memory scope (see
/// `AppEnvironment.makeDemoEnvironment()`): it never touches the live store or sync, and is fully offline
/// / AI-free (safe for the free tier). The isolated scope is built lazily by the host (RootTabView) when
/// `isActive` flips on; this object owns the flag + the stealth handshake, not the UI swap.
@MainActor
final class DemoModeController: ObservableObject {
    /// True while the UI should present the isolated demo scope instead of the live data. Mirrors the
    /// arbiter's persisted `demoKey`, so a relaunch in demo mode (the privacy flag is sticky) still reads
    /// as active until the user exits — the host is responsible for re-presenting the isolated scope.
    @Published private(set) var isActive: Bool

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isActive = PrivacyModeArbiter.isDemoOn(defaults: defaults)
    }

    /// Enter demo mode. Routes through the arbiter, which clears stealth (mutual exclusion). The host
    /// observes `isActive` and swaps onto the isolated scope.
    func enter() {
        PrivacyModeArbiter.setDemo(true, defaults: defaults)   // SH-023/SH-024: demo ⊥ stealth
        isActive = true
    }

    /// Exit demo mode, returning the UI to the live data.
    func exit() {
        PrivacyModeArbiter.setDemo(false, defaults: defaults)
        isActive = false
    }

    func setActive(_ active: Bool) { active ? enter() : exit() }
}

// MARK: - SH-053 / SH-061: rotatable TLS-pinning source

/// The set of SPKI pins for the Supabase host, read from a **rotatable** source (Info.plist) rather than
/// hardcoded in code. Hardcoding a single leaf pin is the footgun SH-053 calls out: rotating the cert
/// before the next release would brick every install. This type:
///
///  • reads a comma/space/newline-separated base64 SPKI list from `SupabasePinnedSPKIHashes`
///    (injected per build-config like `SupabaseHost`/`SupabaseAnonKey`),
///  • exposes `isPinningEnabled` (≥1 pin present) for the SH-061 counts-only diagnostics flag,
///  • asserts ≥2 pins in Release whenever ANY pin is present, so a release that pins can always be
///    rotated (current + backup) — a single pin can't be rotated safely.
///
/// ROTATION RUNBOOK (operator):
///   1. Generate the SPKI SHA-256 (base64) of the NEW leaf/intermediate key BEFORE the old cert expires.
///   2. Ship a release whose `SupabasePinnedSPKIHashes` contains BOTH the current and the new pin.
///   3. After that release is broadly adopted, rotate the server cert to the new key.
///   4. In a later release, drop the retired pin and add the next backup. Always keep ≥2 pins.
/// Prefer pinning the stable INTERMEDIATE/CA SPKI as the primary pin (SH-054) so a leaf reissue with a
/// new key doesn't invalidate the pin; keep a leaf pin only as an optional tightener.
struct PinningConfig {
    let pins: Set<String>

    /// True when at least one pin is configured (i.e. pinning will actually engage; an empty set is
    /// system-default trust). Used for the SH-061 counts-only "pinning active" diagnostics flag.
    var isPinningEnabled: Bool { !pins.isEmpty }

    /// Build the delegate, enforcing the rotation invariant in Release (SH-053 / SEC-113) via
    /// `precondition`. Debug/tests skip the check so a developer build with one (or zero) pin still runs.
    func makeDelegate() -> PinnedSessionDelegate {
        #if !DEBUG
        // SH-053 / SEC-113: a release that pins MUST carry a backup pin, or a routine cert rotation bricks
        // the app. Empty (no pinning) is allowed — that's the pre-publication / system-trust posture.
        // SEC-113: use `precondition`, NOT `assert` — `assert` is elided under the Release `-O`
        // optimization, so the ≥2-pin invariant would never actually be enforced in a shipped build. A
        // single configured pin is a launch-time misconfiguration that WOULD brick every install on the
        // next rotation; failing fast at startup is strictly safer than shipping an unrotatable pin.
        precondition(pins.isEmpty || pins.count >= 2,
                     "TLS pinning enabled with <2 pins: rotating the cert will lock out all users. Add a backup SPKI pin.")
        #endif
        return PinnedSessionDelegate(pinnedSPKIHashes: pins)
    }

    /// Read pins from Info.plist (`SupabasePinnedSPKIHashes`), tolerating comma / whitespace / newline
    /// separators. Returns an empty config (system-default trust) when unset — never bricks pre-publish.
    static func live(bundle: Bundle = .main) -> PinningConfig {
        let raw = bundle.object(forInfoDictionaryKey: "SupabasePinnedSPKIHashes") as? String
        return from(raw: raw)
    }

    /// Pure parser (testable without a bundle). Splits on `,` and whitespace, drops empties,
    /// unconfigured placeholders, and UNEXPANDED build settings.
    ///
    /// S-1 (audit 2026-08-05): the `$(…)` rejection is load-bearing, not cosmetic. `SupabasePinnedSPKIHashes`
    /// is declared in `project.yml` as `$(SUPABASE_PINNED_SPKI_HASHES)` and normally expands to the empty
    /// string from `Config/*.xcconfig`. But a build that does not apply those xcconfigs (a stray target, a
    /// bare `xcodebuild` with an overridden config, a future extension that copies the plist) leaves the
    /// literal `$(SUPABASE_PINNED_SPKI_HASHES)` in place. Without this guard that token is non-empty and
    /// carries no "PLACEHOLDER", so it would parse as ONE syntactically-valid-looking pin — which is the
    /// worst possible outcome: pinning engages, no real certificate can ever match it, every network call
    /// fails, and in Release the `>= 2 pins` precondition hard-crashes the app at launch. Treat any
    /// unexpanded token as "not configured", which is the same safe state as absent.
    static func from(raw: String?) -> PinningConfig {
        guard let raw, !raw.isEmpty, !raw.contains("PLACEHOLDER") else { return PinningConfig(pins: []) }
        let parts = raw
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { String($0) }
            .filter { !$0.isEmpty && !$0.contains("PLACEHOLDER") && !$0.contains("$(") }
        return PinningConfig(pins: Set(parts))
    }
}

// MARK: - SEC-053: launch-time Keychain accessibility self-check (counts-only drift)

/// SEC-053 — a best-effort, READ-ONLY audit that verifies each expected Keychain item was stored under
/// its intended `kSecAttrAccessible` class, catching drift from a botched migration or a code edit that
/// downgraded an item's protection (e.g. a `…ThisDeviceOnly` item silently becoming backup-eligible).
///
/// It NEVER reads or logs any secret value — it requests attributes only (`kSecReturnAttributes`, no
/// `kSecReturnData`) and emits COUNTS ONLY (how many items were checked / present / drifted), so it leaks
/// nothing about the user. A MISSING item is not drift: many items only exist after the user opts into
/// the feature (auth session, duress PIN, app-lock). It fixes nothing and changes no item; it purely
/// surfaces a discrepancy for triage via the unified log.
enum KeychainAccessibilityAudit {
    /// One expected item: its generic-password identity plus the accessibility class it MUST carry.
    struct ExpectedItem {
        let service: String
        let account: String
        /// The `kSecAttrAccessible` value the item is supposed to have, as `String` (the CFString raw).
        let expectedAccessible: String
    }

    struct Result: Equatable {
        var checked = 0    // items in the manifest
        var present = 0    // items that actually exist in the Keychain right now
        var drifted = 0    // present items whose accessibility class != expected
    }

    /// The manifest of every Keychain item the app is expected to write, with its intended accessibility.
    /// Kept in lock-step with each service's `SecItemAdd` (see the cited files). Backup-excluded,
    /// device-only classes throughout — no item is meant to leave the device or ride an iCloud backup.
    static var expectedItems: [ExpectedItem] {
        let afterFirstUnlock = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        let whenUnlocked = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        return [
            // AuthService — background ingestion needs the session after first unlock.
            ExpectedItem(service: "net.albayyan.ghawazi.auth", account: "session", expectedAccessible: afterFirstUnlock),
            // EntitlementService — cached verified tier, read by background ingestion.
            ExpectedItem(service: "net.albayyan.ghawazi.entitlement", account: "tier", expectedAccessible: afterFirstUnlock),
            // TrialService — device-scoped trial marker.
            ExpectedItem(service: "net.albayyan.ghawazi.trial", account: "start", expectedAccessible: afterFirstUnlock),
            // OnboardingState — picked-banks selection.
            ExpectedItem(service: "net.albayyan.ghawazi.onboarding", account: "pickedBanks", expectedAccessible: afterFirstUnlock),
            // BackupService — auto-backup key; only needed while the device is unlocked.
            ExpectedItem(service: "net.albayyan.ghawazi.backup", account: "auto-backup-key", expectedAccessible: whenUnlocked),
            // AppLockService — cached biometric domain state.
            ExpectedItem(service: "net.albayyan.ghawazi.applock", account: "biometricDomainState", expectedAccessible: whenUnlocked),
            // DuressPINService — PIN hashes + attempt counter.
            ExpectedItem(service: "net.albayyan.ghawazi.duresspin", account: "pins", expectedAccessible: whenUnlocked),
            ExpectedItem(service: "net.albayyan.ghawazi.duresspin", account: "attempts", expectedAccessible: whenUnlocked),
        ]
    }

    /// Read the actual `kSecAttrAccessible` for one item, or `nil` if it does not exist (not drift).
    private static func accessibility(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,   // attributes only — never kSecReturnData
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let attrs = item as? [String: Any] else { return nil }
        return attrs[kSecAttrAccessible as String] as? String
    }

    /// Audit every expected item and return counts only. Pure w.r.t. the Keychain (no writes).
    static func audit(items: [ExpectedItem] = expectedItems) -> Result {
        var result = Result()
        result.checked = items.count
        for item in items {
            guard let actual = accessibility(service: item.service, account: item.account) else { continue }
            result.present += 1
            if actual != item.expectedAccessible { result.drifted += 1 }
        }
        return result
    }

    /// Run the audit and log COUNTS ONLY (never any secret / service identifier value). A no-op result is
    /// still logged at debug level so a green run is observable; drift is logged at fault level for triage.
    static func runAndLog(items: [ExpectedItem] = expectedItems) {
        let r = audit(items: items)
        if r.drifted > 0 {
            AppLog.general.fault(
                "SEC-053 Keychain accessibility drift: \(r.drifted, privacy: .public)/\(r.present, privacy: .public) present items use the wrong protection class")
        } else {
            AppLog.general.debug(
                "SEC-053 Keychain accessibility OK: \(r.present, privacy: .public)/\(r.checked, privacy: .public) items match")
        }
    }
}

enum ServerExportRequestHTTP {
    static func endpoint(_ config: SupabaseConfig, _ function: String) -> URL {
        var base = config.url.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/functions/v1/" + function) ?? config.url
    }

    /// JSON body for a scoped export request. `ExportRequestOptions` is not `Codable`, so the dictionary is
    /// built explicitly; dates use the canonical `SyncDate` ISO-8601 encoding so device + server agree.
    static func body(_ options: ExportRequestOptions) -> [String: Any] {
        var json: [String: Any] = [
            "includeExpenses": options.includeExpenses,
            "includeIncomes": options.includeIncomes,
            "includeSubscriptions": options.includeSubscriptions,
            "deliveryEmail": options.sanitizedEmail
        ]
        if let start = options.dateRange.start { json["start"] = SyncDate.string(start) }
        if let end = options.dateRange.end { json["end"] = SyncDate.string(end) }
        return json
    }

    /// Decode the `{ "id": "...", "submittedAt": "<iso8601>" }` acknowledgement into a receipt. A missing
    /// or unparseable `submittedAt` falls back to "now" so a well-formed id still yields a usable receipt.
    static func decodeReceipt(_ data: Data) throws -> ExportRequestReceipt {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = obj["id"] as? String else {
            throw ServerExportRequestError.malformedResponse
        }
        let submittedAt = (obj["submittedAt"] as? String).flatMap { SyncDate.date($0) } ?? Date()
        return ExportRequestReceipt(id: id, submittedAt: submittedAt)
    }
}
