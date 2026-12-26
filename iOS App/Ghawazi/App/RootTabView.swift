// Root tab-based navigation shell wiring the real section screens: Home, Transactions, Reports,
// Accounts, Settings. The secondary screens (Review queue, What I Owe, Upcoming, …) are reached from
// Settings → Tools; UI-O additionally shortcuts "What I Owe" and "Upcoming" as Home tiles — a shortcut,
// not a relocation, so the Tools rows stay put too.
// The app-lock gate (v0.10.1) wraps the whole shell so the lock is independent of the selected tab.
import Foundation   // qualify Foundation.NotificationCenter (shadowed by the app's own protocol)
import SwiftUI
import UIKit   // SH-018: protectedDataWillBecomeUnavailable observer

struct RootTabView: View {
    @EnvironmentObject private var env: AppEnvironment
    /// Apply the saved tab order immediately.
    @EnvironmentObject private var layoutStore: DashboardLayoutStore
    @EnvironmentObject private var entitlement: EntitlementCoordinator
    /// Category 12 — the user's accent, so the whole TabView re-tints reactively.
    @EnvironmentObject private var appearance: AppearanceSettings
    /// Category 9 — onboarding state authority for the first-run flow.
    @EnvironmentObject private var onboarding: OnboardingState
    /// Feature B (notification tap routing) — the delegate GhawaziApp registered with
    /// `UNUserNotificationCenter`. Consumed only via `routeToPendingNotificationDestination()`, which is
    /// itself gated on `!env.appLock.isLocked` so a tap can never navigate ahead of the lock screen.
    @EnvironmentObject private var notificationRouting: NotificationRoutingCenter
    @Environment(\.scenePhase) private var scenePhase
    /// JI-02 — the app-lock state machine now reads `env.appLock`, the SINGLE instance `AppEnvironment`
    /// owns (was a separate `@StateObject private var appLock = AppLockService()` here — a dead second
    /// instance nothing else ever observed, so the documented "duress/demo coordination" through
    /// `env.appLock` did nothing). The actual reactive subscription lives in `AppLockGate` below, which
    /// takes the instance as an `@ObservedObject` parameter — passing `env.appLock` there is what makes the
    /// lock screen re-render on its changes, regardless of where the reference came from.

    /// Accounts are loaded once for the screens that need them to resolve account names (Transactions,
    /// Reports, Review). On a fresh/empty install this is `[]`. `categories` is the app-provided
    /// category tree (definitions, not user data).
    @State private var accounts: [Account] = []
    @State private var accountReadRevision = 0
    @State private var accountReadFailed = false
    @State private var notificationTransaction: UUID?
    /// H2 — the selected root tab, so Home can route to another tab (e.g. balance → Accounts).
    @State private var selectedTab: NavDestination = .home
    /// H3 — the filter the Transactions tab opens with, set when Home's "Spent today" card is tapped.
    /// `txFilterToken` bumps so the tab's `.id` changes and the list rebuilds with the new initial filter.
    @State private var pendingTxFilter = TransactionListFilter()
    @State private var txFilterToken = 0
    /// Feature B — bumped to tell Home to open its review-queue sheet (see `HomeView.openReviewQueueSignal`),
    /// mirroring `txFilterToken`'s "monotonic counter, not a Bool" pattern.
    @State private var openReviewQueueSignal = 0
    private let categories = SampleData.categories

    /// First-run setup tour (v0.7.9): auto-presents once, then re-runnable from Settings. B7 — presentation
    /// is now driven reactively by `onboarding.hasCompletedOnboarding` (see the `.fullScreenCover` below)
    /// instead of a separate local flag, so a Settings "Show setup tour" replay (which just flips that
    /// flag back to `false`) re-presents the flow over the running app with no extra plumbing.
    private var showSetupTour: Bool {
        !LocalAcceptancePolicy.isEnabled && !onboarding.hasCompletedOnboarding &&
            (env.isRestoring || (decoy == nil && !env.appLock.isLocked))
    }

    /// PE-081 — coalesces the foreground-refresh chores into one debounced task. `.active` can fire
    /// back-to-back at cold launch (see the entitlement double-fire note), so we collapse repeated
    /// foregrounds inside a short window into a single refresh instead of spawning four Tasks each time.
    @State private var lastForegroundRefresh: Date?
    private let foregroundRefreshDebounce: TimeInterval = 2

    /// SH-014 — the active decoy scope. `nil` for the genuine app; non-nil once the DURESS PIN is
    /// entered, at which point every data screen reads from this isolated, in-memory, `SampleData`-seeded
    /// scope instead of the live store (never the live SwiftData container, never sync). Cleared when the
    /// shell re-locks, so leaving the foreground always drops back to the lock screen (and the real data
    /// only ever returns behind a fresh real-PIN / Face ID unlock).
    @State private var decoy: DecoyScope?

    /// SEC-023 — bumped every time the app-lock engages. Folded into the data-screen `.id`s so a lock
    /// tears down any open transaction detail (and the revealed raw-message state inside it) and rebuilds
    /// each tab's NavigationStack at its root — so re-unlocking never resurfaces a mid-drill-down detail or
    /// a raw bank message that was on screen before the lock. Same mechanism the decoy scope swap uses.
    @State private var lockResetToken = 0

    @State private var persistenceWarning = false
    @AppStorage("ghawazi.localEdition.v2.acknowledged") private var noticeAcknowledged = false
    @State private var showRecoveryRestorePrompt = false
    @State private var showRecoveryChooser = false

    private func offerRecoveryIfNeeded() {
        guard !env.appLock.isLocked, decoy == nil, !env.isRestoring, !showSetupTour else { return }
        showRecoveryRestorePrompt = PersistenceController.needsRecoveryRestore()
    }

    @EnvironmentObject private var categoryStyles: CategoryAppearanceStore

    private var effectiveTabs: [NavDestination] {
        layoutStore.layout.tabsForSelection(selectedTab)
    }

    private var effectiveTiles: [HomeTile] {
        layoutStore.layout.enabledTiles
    }

    var body: some View {
        // Hosting an inset outside the system tab controller can cover Home's
        // first row. Reserve space in the layout for the active notice instead.
        VStack(spacing: 0) {
            if !env.appLock.isLocked && decoy == nil {
                if let notice = env.paymentNotice {
                    MuscatNotice(
                        message: notice == .recovered ? String(localized: "liability.payment.recovered")
                                                      : String(localized: "liability.recovery.required"),
                        symbol: notice == .recovered ? "checkmark" : "exclamationmark.triangle",
                        tone: notice == .recovered ? .mint : .honey, button: "OK"
                    ) { env.paymentNotice = nil }
                } else if persistenceWarning {
                    MuscatNotice(message: String(localized: "storage.review.required"),
                                 symbol: "externaldrive.badge.exclamationmark", tone: .honey, button: "OK") {
                        persistenceWarning = false
                    }
                } else if accountReadFailed {
                    MuscatNotice(message: String(localized: "accounts.reload.failed"),
                                 symbol: "wallet.bifold", tone: .sky, button: "Try again") {
                        Task { await refreshForeground(force: true) }
                    }
                }
            }
            TabView(selection: $selectedTab) {
                // Stable per-destination identity (id: \.self) so reordering animates without losing each
                // tab's NavigationStack state. `.tag` lets Home route to another tab (H2).
                ForEach(effectiveTabs, id: \.self) { destination in
                    tabContent(for: destination)
                        .tag(destination)
                }
            }
            .id("tabs.\(env.rightsGeneration).\(lockResetToken).\(decoy == nil)")
            .environment(\.muscatCategories, decoy == nil ? categoryStyles.map : CategoryAppearanceMap())
            .tint(ThemeTokens.accent(for: appearance.accent))
        }
        .background(ThemeTokens.backgroundPrimary.ignoresSafeArea())
        .onReceive(Foundation.NotificationCenter.default.publisher(for: .defaultsPersistenceFailed)) { note in
            guard note.object is DefaultsJSON.Issue, decoy == nil else { return }
            persistenceWarning = true
        }
        .modifier(AppLockGate(lock: env.appLock, scenePhase: scenePhase, duressPIN: env.duressPIN,
                              onDuress: enterDecoy, onLockChange: lockChanged))
        // B7: presented reactively off `onboarding.hasCompletedOnboarding` (see `showSetupTour` above),
        // both for the genuine first-run showing and for a Settings "Show setup tour" replay. The binding's
        // setter is a no-op — `OnboardingFlowView.finish()` is what actually persists completion (via
        // `OnboardingState.finish()`), which is what `showSetupTour`'s getter reflects.
        .fullScreenCover(isPresented: Binding(get: { showSetupTour }, set: { _ in })) {
            OnboardingFlowView(includeRestoreStep: !onboarding.hasEverCompletedOnboarding)
                .onAppear {
                    if !onboarding.hasEverCompletedOnboarding { noticeAcknowledged = true }
                }
        }
        .sheet(isPresented: Binding(get: {
            !noticeAcknowledged && onboarding.hasEverCompletedOnboarding && !showSetupTour &&
            !env.appLock.isLocked && decoy == nil && !env.isRestoring && !showRecoveryChooser &&
            !PersistenceController.needsRecoveryRestore() && !LocalAcceptancePolicy.isEnabled
        }, set: { if !$0 && !env.appLock.isLocked { noticeAcknowledged = true } })) {
            NavigationStack {
                LocalEditionNotice()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { noticeAcknowledged = true }
                        }
                    }
            }
        }
        .environment(\.manualEntryAccounts, activeAccountRepository)
        .onReceive(Foundation.NotificationCenter.default.publisher(for: .manualEntryAccountsChanged)) { _ in
            guard !env.appLock.isLocked else { return }
            Task { _ = await loadAccounts() }
        }
        .task {
            #if DEBUG
            if LocalAcceptancePolicy.isEnabled,
               let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-ghawazi-acceptance-tab"),
               ProcessInfo.processInfo.arguments.indices.contains(index + 1),
               let tab = NavDestination(rawValue: ProcessInfo.processInfo.arguments[index + 1]) {
                selectedTab = tab
            }
            #endif
            // PE-072: cold launch fetches the account table ONCE here, then runs the receipt sweep and
            // widget refresh from that single pass instead of each re-fetching the full tables.
            await refreshForeground(force: true)
            offerRecoveryIfNeeded()
            // Feature B — a cold launch triggered by tapping a notification (lock disabled, or already
            // unlocked at launch) consumes its destination here; a locked launch leaves it pending for the
            // unlock `onChange` below to pick up.
            routeToPendingNotificationDestination()
        }
        // Feature B — a notification tapped while the app is already running (foreground or background)
        // republishes `pendingDestination`; consume it immediately if unlocked, or leave it for the
        // unlock transition below.
        .onChange(of: notificationRouting.pendingDestination) { _, _ in
            routeToPendingNotificationDestination()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // PE-072/PE-081: one debounced, coalesced foreground refresh instead of four bare Tasks.
                // SEC#24/#29: it still re-verifies entitlement so a refund/lapse/expiry or an off-device
                // purchase is reflected; a failed/offline check never downgrades (EntitlementCoordinator).
                Task { await refreshForeground() }
            } else if phase == .background {
                // SH-014: leaving the foreground drops the decoy so the genuine data only ever returns
                // behind a fresh unlock. Harmless when not in decoy mode (already nil).
                if decoy != nil {
                    accountReadRevision &+= 1
                    accounts = []
                    decoy = nil
                    return
                }
                // J5-03: also publish the widget snapshot on backgrounding (cheap — reuses the already-
                // loaded `accounts`), closing the staleness window between the last foreground refresh and
                // the next one (e.g. an edit made right before switching away). Guarded the same way as
                // `refreshForeground` (decoy/lock), so this never leaks real figures either.
                Task { await publishWidgetSnapshotOnBackground() }
                // D-01 — debounced (≤ once/day) auto-backup, fired on backgrounding rather than awaited
                // inline so it never blocks the scene-phase transition. `.utility` priority: best-effort,
                // never competes with anything interactive.
                Task(priority: .utility) { await env.performAutoBackupIfNeeded() }
            }
        }
        .onChange(of: showSetupTour) { _, active in
            if !active { offerRecoveryIfNeeded() }
        }
        .alert("recovery.restore.prompt.title", isPresented: $showRecoveryRestorePrompt) {
            Button("recovery.restore.prompt.restore") { showRecoveryChooser = true }
            Button("recovery.restore.prompt.notNow", role: .cancel) {}
        } message: { Text("recovery.restore.prompt") }
        .sheet(isPresented: $showRecoveryChooser) {
            if !env.appLock.isLocked && decoy == nil {
                RestoreChooserView(service: env.makeRestoreService()) { _, _ in
                    PersistenceController.clearNeedsRecoveryRestore()
                    showRecoveryChooser = false
                }
            }
        }
        .onChange(of: env.rightsGeneration) { _, _ in
            if !env.isRestoring { showRecoveryChooser = false }
        }
    }

    private func lockChanged(_ locked: Bool) {
        if locked {
            // SEC-250: mirror enterDecoy()'s widget mask for a PLAIN lock. A locked app must not leave
            // real balances in the App-Group snapshot the Home-Screen widget reads; publish the masked
            // snapshot the moment the lock engages (background re-arm, inactivity timeout, or device
            // auto-lock).
            WidgetSnapshotWriter.publishDecoyMask()
            // SEC-023: reset any open transaction-detail navigation and any revealed raw-message state
            // so a re-unlock starts at the tab root instead of resurfacing the pre-lock drill-down.
            if !env.isRestoring { showRecoveryChooser = false }
            showRecoveryRestorePrompt = false
            notificationTransaction = nil
            accountReadRevision &+= 1
            lockResetToken += 1
        } else {
            offerRecoveryIfNeeded()
            // J5-01: the app just UNLOCKED. `refreshForeground` skips the real-figures work (widget
            // publish included) while `env.appLock.isLocked`, so republish now that the user has
            // actually authenticated — this is the "next foreground refresh" the SEC-250 comment above
            // used to promise but never delivered (refreshForeground had no lock guard at all before).
            Task { await refreshForeground(force: true) }
            // Feature B — the exact moment a tap-triggered pending destination is finally safe to
            // apply: the user just authenticated, so navigating now can never bypass the lock screen.
            routeToPendingNotificationDestination()
        }
    }

    /// J5-03 — lightweight widget publish on backgrounding. Mirrors `refreshForeground`'s decoy/lock
    /// guards (never in decoy mode; never while the app-lock is engaged, per J5-01) so the App-Group
    /// snapshot only ever receives real figures for a genuinely unlocked, genuine session.
    private func publishWidgetSnapshotOnBackground() async {
        guard !LocalAcceptancePolicy.isEnabled else { return }
        // Mask before any fallible ledger read. The writer checks stealth again after the await.
        if BackgroundWidgetRoute.resolve(isLocked: env.appLock.isLocked, isDecoy: decoy != nil,
                                         hidden: StealthGate.isHidden()) == .mask {
            WidgetSnapshotWriter.publishDecoyMask()
            return
        }
        let revision = accountReadRevision
        guard !accountReadFailed, let transactions = try? await env.repository.fetchAll(),
              !env.appLock.isLocked, decoy == nil, revision == accountReadRevision else { return }
        await env.refreshWidgetSnapshot(
            accounts: accounts, transactions: transactions, scope: .combinedAll, tier: entitlement.tier)
    }

    /// PE-072 + PE-081 — the single coalesced, debounced foreground-refresh entry point.
    ///
    /// Replaces the previous four bare `Task { }` (cold-launch's three + `.active`'s four), which each
    /// re-fetched the full tables at the most contended moment. Now:
    ///  • `loadAccounts()` materializes the account list ONCE here and stores it in `accounts`, the single
    ///    source the data screens read (PE-072).
    ///  • the receipt sweep + widget publish + entitlement reconcile run after, sequentially, in this one
    ///    task instead of three competing ones.
    ///  • `.active` foregrounds within `foregroundRefreshDebounce` collapse into a single refresh (PE-081),
    ///    killing the cold-launch back-to-back `.active` stampede.
    ///
    /// Note (PE-073 / PERF-249): the `AppEnvironment` signature change is now done — this pass threads its
    /// already-materialized `accounts` snapshot and the real resolved entitlement tier into
    /// `refreshWidgetSnapshot`, so the widget publish no longer re-fetches the account table at cold
    /// launch. `purgeExpiredReceipts` still re-fetches internally (it needs an authoritative id set even
    /// when this pass is skipped in decoy mode).
    ///
    /// PF-I: the shared fetch below reads the lightweight PERF-31 analytic-row projection
    /// (`fetchAnalyticRows`) instead of a full `fetchAll()` — neither the receipt-purge id set nor the
    /// widget's balance/today-spend arithmetic need `rawMessage`/`note` or the other heavy columns a full
    /// domain-model fetch decodes. `notifyForeground` no longer shares this fetch at all: its "pending
    /// review" count is a direct `count(query:)` (a SQL `COUNT(*)`, PERF-069/299), which was always
    /// cheaper than materializing rows just to filter and count them.
    ///
    /// `force` bypasses the debounce for the cold-launch `.task`.
    private func refreshForeground(force: Bool = false) async {
        let now = Date()
        // PE-081: the debounce decision is a pure rule (extracted below) so the coalescing window is
        // unit-testable without driving the view's scene phase.
        guard ForegroundRefreshPolicy.shouldRefresh(
            last: lastForegroundRefresh, now: now, debounce: foregroundRefreshDebounce, force: force
        ) else { return }
        lastForegroundRefresh = now

        // One account fetch shared by every data screen (PE-072). Skip in decoy mode — the decoy scope is
        // already loaded in memory and must never trigger a live-store fetch.
        let readSucceeded = await loadAccounts()
        let revision = accountReadRevision
        // JI-01: backstop splash-dismissal signal. `HomeView`'s own `.task` chain is the primary setter of
        // `firstLoadSettled`, but it can be cancelled by unrelated `.id` churn (lockResetToken, appearance
        // changes) before it reaches its tail, leaving the splash spinning forever. This coalesced pass
        // reaching here is itself a meaningful "first load settled" milestone, so mark it as a second path.
        env.markFirstLoadSettled()
        guard readSucceeded, decoy == nil else { return }
        // J5-01: never compute/publish REAL figures (widget snapshot, receipt sweep) while the app-lock is ENGAGED. The lock overlay covers the on-screen content, but
        // the widget/App-Group snapshot is a SEPARATE, externally-visible surface (the Home-Screen widget)
        // that must not receive real balances before the user has actually authenticated. The skipped work
        // republishes on the unlock transition instead (see the `env.appLock.isLocked` `onChange` above).
        guard !env.appLock.isLocked else { return }
        // Best-effort, sequential follow-ups in this single coalesced task (PE-081). The widget/receipt
        // work does not gate the first render.
        // PERF-003/PF-I: coalesce the receipt-purge sweep and the widget-snapshot refresh onto ONE fetch
        // instead of two — and make that one fetch the lightweight PERF-31 analytic-row projection rather
        // than a full-column `fetchAll()`, since neither consumer needs `rawMessage`/`note`/confidence.
        let sharedRows: [TransactionAnalyticRow]?
        if let analytic = env.repository as? any AnalyticProjectingTransactionRepository {
            sharedRows = try? await analytic.fetchAnalyticRows(query: TransactionQuery())
        } else {
            sharedRows = nil
        }
        guard revision == accountReadRevision, decoy == nil, !env.appLock.isLocked else { return }
        if let sharedRows {
            await env.purgeExpiredReceipts(ids: Set(sharedRows.map(\.id)))
            guard revision == accountReadRevision, decoy == nil, !env.appLock.isLocked else { return }
            await env.refreshWidgetSnapshot(accounts: accounts, rows: sharedRows,
                                            scope: .combinedAll, tier: entitlement.tier)
        }
        // Alerts — the review-queue nudge. `NotificationService`'s hooks were written to be called "from
        // ingestion / scene changes" and never were, so seven Settings toggles requested OS permission and
        // could never fire. This is the scene-change half.
        guard revision == accountReadRevision, decoy == nil, !env.appLock.isLocked else { return }
        await notifyForeground()
    }

    /// Foreground alert evaluation. Kept separate from `refreshForeground`'s data work so the alert
    /// policy is readable on its own, and so a failure here can never affect the refresh.
    ///
    /// Reached only past `refreshForeground`'s `decoy == nil` and `!appLock.isLocked` guards, which is
    /// what makes it safe: a notification is an EXTERNALLY VISIBLE surface, like the widget snapshot, so
    /// alerting from the decoy scope or behind an engaged lock would leak the existence of real data to
    /// whoever is holding the phone.
    private func notifyForeground() async {
        if let pending = try? await env.repository.count(query: TransactionQuery(maxConfidenceLevel: Confidence.reviewQueueLevel)),
           decoy == nil, !env.appLock.isLocked {
            await env.notificationService.notifyReviewQueue(pendingCount: pending + PendingParseStore.load().count)
        }
        guard decoy == nil, !env.appLock.isLocked else { return }

        // Planned-payment reminders. `NotificationDecisionEngine.PlannedPayment` had no producer anywhere
        // in the app — it existed only inside the notification files — so the "planned payment" toggle
        // could never fire. Active recurring items ARE the app's real upcoming outflows (name + amount +
        // nextDueDate), so they are the honest source. `scheduleReminders` cancels and recomputes, so a
        // rescheduled or paused item never double-fires.
        let payments = RecurringStore().activeItems
            .filter { $0.direction == .debit }   // a reminder to pay; incoming money needs no warning
            .map {
                NotificationDecisionEngine.PlannedPayment(
                    id: $0.id.uuidString, dueDate: $0.nextDueDate, amount: $0.amount, name: $0.name
                )
            }
        await env.notificationService.scheduleReminders(payments)
    }

    /// SH-014 — switch the shell into the isolated decoy scope. Called only from the lock screen's
    /// `.duress` evaluation. Builds a fresh `SampleData`-seeded in-memory scope (never the live store) and
    /// reloads the shared `accounts` from it so the list/reports screens show decoy account names too.
    private func enterDecoy() {
        // SEC-038: mask the widget/app-group snapshot ATOMICALLY with the scope swap, BEFORE any decoy UI
        // shows. The next foreground refresh is skipped while decoy is active (see refreshForeground), so
        // without this the app-group plist would keep the real balances until the following launch — a
        // window in which the Home-Screen widget still leaks real figures under coercion.
        WidgetSnapshotWriter.publishDecoyMask()
        accounts = []
        accountReadRevision &+= 1
        notificationTransaction = nil
        decoy = DecoyScope.make()
        Task { await loadAccounts() }   // re-resolve names from the decoy scope (reads activeAccountRepository)
    }

    /// SH-014 — the transaction/account repositories the data screens read from. In the genuine app these
    /// are the live `env` repositories; once the duress PIN is entered they transparently become the
    /// isolated, in-memory decoy repositories so no real data is ever rendered under coercion.
    private var activeTransactionRepository: any TransactionRepository { decoy?.transactionRepository ?? env.repository }
    private var activeAccountRepository: any AccountRepository { decoy?.accountRepository ?? env.accountRepository }

    /// A stable key that changes whenever any Personalization setting changes. Folded into the data-tab
    /// `.id()`s below so those tabs rebuild live when the user changes the accent color, colour-blind
    /// palette, larger-numbers / high-contrast toggles, or list density — the theme tokens are read from
    /// persisted preferences (static), so without a rebuild the change wouldn't take effect until relaunch.
    /// Referencing `appearance.*` here also makes RootTabView observe those properties. Deliberately NOT
    /// applied to the Settings tab, so changing a setting never bounces the user out of the settings screen.
    private var appearanceKey: String {
        "\(appearance.accent.rawValue)-\(appearance.semanticPalette.rawValue)-\(appearance.largeNumbers)-\(appearance.highContrast)-\(appearance.listDensity.rawValue)"
    }

    /// One tab's screen + tab item, by destination. Preserves the existing per-screen wiring
    /// (accounts/categories/.id rebuild). In decoy mode the data screens are rebuilt against the decoy
    /// repositories (the `.id` already keys on the loaded accounts, so the swap re-renders cleanly).
    @ViewBuilder
    private func tabContent(for destination: NavDestination) -> some View {
        switch destination {
        case .home:
            HomeView(
                transactionRepository: activeTransactionRepository,
                accountRepository: activeAccountRepository,
                categories: categories,
                tiles: effectiveTiles,
                onSwitchTab: { selectedTab = $0 },
                onShowToday: {
                    // H3: open Transactions filtered to today. Bump the token so the tab's `.id` changes
                    // and the list rebuilds seeded with this filter.
                    notificationTransaction = nil
                    pendingTxFilter = TransactionListFilter.today()
                    txFilterToken += 1
                    selectedTab = .transactions
                },
                // EASE-003 / SH-014: only the genuine (non-decoy) session gets the Tools-hub entry, since
                // the hub reads live stores with no decoy variants.
                showsToolsEntry: decoy == nil,
                // UI-O / SH-014: the promoted "What I owe" / "Upcoming" tiles read `env.liabilityStore` /
                // `env.recurringStore` directly (no decoy counterpart), so they're withheld the same way —
                // see `HomeView.showsLiveStoreTiles`.
                isDecoy: decoy != nil,
                // Feature B — see `routeToPendingNotificationDestination()`.
                openReviewQueueSignal: openReviewQueueSignal
            )
            .id("\(decoy == nil ? "home.real" : "home.decoy").lock\(lockResetToken).\(appearanceKey)")   // SH-014 + SEC-023 + live appearance
            .tabItem { Label("Home", systemImage: "house") }
        case .transactions:
            TransactionListView(
                repository: activeTransactionRepository,
                accounts: accounts,
                categories: categories,
                initialFilter: pendingTxFilter, initialTransactionID: $notificationTransaction
            )
            .id(TabIdentityKey.dataScope(
                accountIDs: accounts.map(\.id), txFilterToken: txFilterToken,
                lockResetToken: lockResetToken, appearanceKey: appearanceKey))   // PF-J + live appearance
            .tabItem { Label("Transactions", systemImage: "list.bullet") }
        case .reports:
            ReportsView(
                repository: activeTransactionRepository,
                entitlement: env.entitlement,
                accounts: accounts,
                categories: categories
            )
            .id(TabIdentityKey.dataScope(
                accountIDs: accounts.map(\.id),
                lockResetToken: lockResetToken, appearanceKey: appearanceKey))   // SEC-023 + PF-J + live appearance
            .tabItem { Label("Reports", systemImage: "chart.bar") }
        case .accounts:
            AccountListView(
                repository: activeAccountRepository,
                transactionRepository: activeTransactionRepository,
                // B4: withhold the real liability store during a decoy/duress session so the net-worth
                // trend neither reads the real history back onto screen nor writes a decoy-assets/
                // real-liabilities snapshot into it (see `NetWorthSeriesAccess`'s doc).
                liabilityStore: decoy == nil ? env.liabilityStore : nil,
                // FEAT-001: withhold real manual assets during a decoy/duress session (same rule as liabilities).
                manualAssetStore: decoy == nil ? env.manualAssetStore : nil,
                onAccountsChanged: { Task { await loadAccounts() } }
            )
                .id("\(decoy == nil ? "accounts.real" : "accounts.decoy").lock\(lockResetToken).\(appearanceKey)")   // SH-014 + SEC-023 + live appearance
                .tabItem { Label("Accounts", systemImage: "creditcard") }
        case .settings:
            // Stage 2 UI integration: the flat SettingsView is replaced by the 8-group Settings hub
            // (identical construction signature). Feature launchers moved to ToolsHubView (reachable from
            // Home's Tools toolbar button). SettingsView.swift is kept as dead code for now.
            SettingsHubView(appLock: env.appLock, accounts: accounts, categories: categories, isDecoy: decoy != nil)   // JI-02
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }

    @discardableResult
    private func loadAccounts() async -> Bool {
        accountReadRevision &+= 1
        let revision = accountReadRevision
        do {
            let value = try await activeAccountRepository.fetchAll()
            guard revision == accountReadRevision else { return false }
            accounts = value
            accountReadFailed = false
            return true
        } catch {
            if revision == accountReadRevision { accountReadFailed = true }
            return false
        }
    }

    /// Feature B (items 54–62) — consume `notificationRouting.pendingDestination`, but ONLY when the app
    /// is confirmed unlocked and not in the decoy scope. This is the single choke point every notification
    /// tap routes through (cold launch, warm foreground tap, and the post-unlock transition all call this),
    /// so the lock/decoy guard can never be bypassed by adding a new call site that forgets it.
    ///
    /// A locked app leaves `pendingDestination` untouched — it is applied the moment
    /// `env.appLock.isLocked` flips to `false` (see the `onChange` above) — so a tap NEVER navigates to
    /// (or reveals the existence of) a specific transaction/review item before the user actually
    /// authenticates. SH-014: withheld identically in the decoy scope, since a decoy session must never act
    /// on real notification content either.
    private func routeToPendingNotificationDestination() {
        guard let destination = notificationRouting.takePending(
            isLocked: env.appLock.isLocked, isDecoy: decoy != nil
        ) else { return }
        switch destination {
        case .home:
            break
        case .reviewQueue:
            openReviewQueueSignal += 1
        case .transactionDetail(let id):
            notificationTransaction = id
            pendingTxFilter = TransactionListFilter()
            txFilterToken += 1
        }
        selectedTab = destination.tab
    }
}

extension NotificationRoutingCenter {
    /// Cold launch, tap and unlock may all observe one request. Only the first
    /// eligible consumer takes it, on the same actor as notification delivery.
    func takePending(isLocked: Bool, isDecoy: Bool) -> NotificationDestination? {
        guard !isLocked, !isDecoy, let destination = pendingDestination else { return nil }
        pendingDestination = nil
        return destination
    }
}

enum BackgroundWidgetRoute: Equatable {
    case mask, refresh

    static func resolve(isLocked: Bool, isDecoy: Bool, hidden: Bool) -> Self {
        isLocked || isDecoy || hidden ? .mask : .refresh
    }
}

// MARK: - Tab identity key (PF-J)

/// PF-J — pure, headless-testable key-building for the Transactions/Reports tab `.id()`s (mirrors
/// `ForegroundRefreshPolicy`'s extraction so the rule is unit-testable without driving `RootTabView` itself).
///
/// The account component used to be the raw `accounts.map(\.id)` ARRAY interpolated straight into the key.
/// `AccountStore.fetchAll` sorts by name then id, so renaming an account can reorder that array even though no
/// account was added or removed — which made a rename indistinguishable from an add/delete and rebuilt the
/// tab (losing scroll position, any pending navigation) for no data reason. Normalizing to
/// `Set(accountIDs).sorted()` keys the churn on SET MEMBERSHIP instead of array order: a rename no longer
/// changes the key, while an actual add or delete still does.
///
/// Deliberately NOT narrowed to a bare real/decoy discriminator: SH-014 requires the Transactions/Reports tabs
/// to isolate decoy-mode data, and the account id set already does that for free — the genuine and decoy
/// scopes have disjoint account ids, so entering/leaving decoy still changes `accountIDs` and still rebuilds.
/// Dropping the account set entirely (keeping only lock/appearance) would have broken that isolation.
enum TabIdentityKey {
    /// `txFilterToken` (H3 — deep-link filter seeding) is folded in only when the caller passes one; only the
    /// Transactions tab has it. `lockResetToken` (SEC-023) and `appearanceKey` (live Personalization changes)
    /// are unchanged from the existing per-tab `.id()`s.
    static func dataScope(
        accountIDs: [UUID],
        txFilterToken: Int? = nil,
        lockResetToken: Int,
        appearanceKey: String
    ) -> String {
        let normalizedAccounts = Set(accountIDs).sorted()
        let filterSegment = txFilterToken.map { "-\($0)" } ?? ""
        return "\(normalizedAccounts)\(filterSegment)-lock\(lockResetToken).\(appearanceKey)"
    }
}

// MARK: - Foreground-refresh debounce (PE-081)

/// PE-081 — pure, headless-testable rule for coalescing back-to-back foreground refreshes. `.active` can
/// fire repeatedly in a short window at cold launch (the entitlement double-fire), and each fire used to
/// spawn four full-table/network Tasks. This rule collapses any foreground within `debounce` of the last
/// completed refresh into a no-op, while `force` (the cold-launch `.task`) always proceeds. Kept as a
/// constant-free static so it introduces no new FeatureFlag or string.
enum ForegroundRefreshPolicy {
    /// Refresh iff this is a forced (cold-launch) pass, the first refresh this session, or at least
    /// `debounce` has elapsed since the last one. A `force` always wins regardless of the window.
    static func shouldRefresh(last: Date?, now: Date, debounce: TimeInterval, force: Bool) -> Bool {
        if force { return true }
        guard let last else { return true }
        return now.timeIntervalSince(last) >= debounce
    }
}

// MARK: - App-lock gate (v0.10.1)

/// SH-016 — pure, headless-testable rule for the grace window: after the app is backgrounded, only
/// re-arm the lock if it stayed backgrounded longer than `grace`. A brief app-switch (glance at a
/// notification, quick Control-Center peek) under the window returns straight to content with no Face ID
/// prompt — the #1 reason users disable the lock — while a real walk-away (≥ grace) still re-locks.
/// The app-switcher snapshot is covered independently by `privacyBlur()` (on `.inactive`/`.background`),
/// so deferring the lock screen here never leaks the snapshot.
enum AppLockGracePolicy {
    /// Default grace window. Conservative: long enough to cover an accidental/brief switch, short enough
    /// that a deliberate hand-off re-locks. Kept as a constant (no new FeatureFlag/string introduced).
    static let defaultGrace: TimeInterval = 15

    /// SEC-032 — hard ceiling on the grace window. Even if a future caller (or a corrupted persisted value)
    /// passes a larger grace, it is clamped here so a long-backgrounded app can never defer its re-lock
    /// past this bound. A negative or over-large value can't silently disable the lock's re-arm.
    static let maxGrace: TimeInterval = 30

    /// Re-lock iff we have a known backgrounded moment and the gap since then is at least `grace`.
    /// A missing timestamp (never backgrounded this session) means "do not relock" — cold-launch locking
    /// is handled separately by `AppLockService.init` starting `isLocked == true`.
    static func shouldRelock(
        backgroundedAt: Date?,
        now: Date,
        grace: TimeInterval = defaultGrace,
        biometricChanged: Bool = false
    ) -> Bool {
        // SEC-017/018: a changed biometric enrollment invalidates the grace-window "cached unlock" — force
        // a re-arm regardless of how briefly we were away, so an attacker who enrolls their own face while
        // the app is briefly backgrounded still hits a full re-auth.
        if biometricChanged { return true }
        guard let backgroundedAt else { return false }
        // SEC-032: clamp to [0, maxGrace] so the re-lock threshold can't be configured arbitrarily high.
        let effectiveGrace = min(max(grace, 0), maxGrace)
        return now.timeIntervalSince(backgroundedAt) >= effectiveGrace
    }
}

/// Overlays a lock screen while `lock.isLocked` and drives the lock from scene-phase changes:
/// re-arm (after the SH-016 grace window) on return to `.active`, prompt once on cold launch, and — via
/// SH-018 — re-lock immediately if the device auto-locks while we are foregrounded. Wrapping the whole
/// shell here keeps the lock independent of which tab content is shown.
private struct AppLockGate: ViewModifier {
    @ObservedObject var lock: AppLockService
    let scenePhase: ScenePhase
    /// SH-013 — the duress/decoy PIN service, so the lock screen's PIN pad can evaluate entries.
    let duressPIN: DuressPINService
    /// SH-014 — invoked when an entered PIN resolves to `.duress`, switching the shell into the decoy.
    let onDuress: () -> Void
    let onLockChange: (Bool) -> Void
    /// SH-016 — when the app last left the foreground this session. `nil` until the first background.
    /// Transient by design: a cold launch starts fresh and `AppLockService.init` already re-locks then.
    @State private var backgroundedAt: Date?
    /// SH-013 — set true when a successful PIN entry (real or duress) cleared the lock for this foreground
    /// session, since `AppLockService.isLocked` is `private(set)` and exposes no PIN-driven clear (see the
    /// hub need to add `AppLockService.markUnlocked()`). Reset whenever the lock re-arms on background, so
    /// the next foreground requires authentication again.
    @State private var pinCleared = false

    /// The lock overlay is shown while the service reports locked AND a PIN entry hasn't already cleared
    /// this session.
    private var showLock: Bool { lock.isLocked && !pinCleared }

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(showLock)
            .allowsHitTesting(!showLock)
            // Observe the lock itself. AppEnvironment owns it but does not forward its changes.
            .onChange(of: lock.isLocked) { _, locked in onLockChange(locked) }
            .overlay {
                if showLock {
                    LockScreenView(
                        duressPIN: duressPIN,
                        onUnlock: { await lock.unlock() },
                        onPINUnlock: { lock.didVerifyRealPIN() },
                        onDuress: {
                            // SH-014/SH-021: identical post-entry path to a real unlock — clear the lock
                            // overlay first (no tell), then switch the shell into the decoy scope.
                            pinCleared = true
                            onDuress()
                        }
                    )
                    .transition(.opacity)
                }
            }
            .task {
                // Cold launch: when enabled the service starts locked — prompt immediately. Skip the
                // biometric auto-prompt when a PIN is configured so the user can choose the PIN pad.
                // SEC-021: also skip the auto-prompt when biometrics can't evaluate right now (e.g. biometry
                // lockout maps to `.error`) — firing a doomed Face ID prompt is a dead-end. The user is left
                // on the PIN pad (if configured) or the manual Unlock button, which still reaches the device
                // passcode via `deviceOwnerAuthentication`.
                if lock.isLocked && !duressPIN.isPINSet && lock.biometricAvailability == .available {
                    await lock.unlock()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    // SH-016: record the moment instead of locking outright; the grace window is
                    // evaluated on return. The snapshot is already covered by `privacyBlur()`.
                    backgroundedAt = Date()
                    pinCleared = false
                    // SEC-173: if the app itself placed the raw message on the pasteboard, clear it now so
                    // it can't linger for another app to read after we leave the foreground. No-op if the
                    // user has since copied something else (change-count guard) or nothing was placed.
                    SensitivePasteboardTracker.clearIfAppPlaced()
                case .active:
                    // SH-016: re-arm only if we were away at least the grace window, then prompt.
                    if AppLockGracePolicy.shouldRelock(backgroundedAt: backgroundedAt, now: Date(), biometricChanged: lock.biometricEnrollmentChanged) {
                        lock.lock()
                        pinCleared = false   // a real re-arm forces re-authentication next foreground
                    }
                    backgroundedAt = nil
                    // Prompt biometrics on return / cold launch only when no PIN is configured; with a PIN
                    // the user drives the pad. `showLock` already reflects `pinCleared`.
                    // SEC-021: don't auto-prompt when biometrics can't evaluate now (`.error`, e.g. biometry
                    // lockout) — that would be a dead-end. Fall back to the manual Unlock button / passcode.
                    if lock.isLocked && !pinCleared && !duressPIN.isPINSet && lock.biometricAvailability == .available {
                        Task { await lock.unlock() }
                    }
                default:
                    break                                         // ignore `.inactive` (auth UI causes it)
                }
            }
            // SH-018: when the device auto-locks (passcode/Face ID lock) while Ghawazi is foreground,
            // re-arm the lock immediately so a quick re-show can never flash finances before re-auth.
            // No-op when the feature is disabled (`AppLockService.lock()` guards on `isEnabled`).
            // `NotificationCenter` is shadowed by the app's own protocol of that name, so qualify the
            // Foundation type explicitly.
            .onReceive(Foundation.NotificationCenter.default.publisher(
                for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                lock.lock()
            }
    }
}

/// The full-screen lock cover. Opaque so no content shows behind it. Offers Face ID / passcode and, when
/// a PIN is configured (`DuressPINService.isPINSet`), a numeric PIN pad (SH-013) that drives the real /
/// duress / incorrect outcomes.
///
/// SH-021 (anti-tell): the `.real` and `.duress` outcomes MUST be indistinguishable to an observer. Both
/// take the SAME code path here — clear the entry, fire the unlock/decoy callback, no shake, no error
/// haptic, no extra delay. Only `.incorrect` shows any feedback. The crypto compare in
/// `DuressPINService.evaluate` is already constant-time; this view closes the remaining UI side channel.
private struct LockScreenView: View {
    let duressPIN: DuressPINService
    let onUnlock: () async -> Void
    /// Invoked when a REAL pin clears the lock (PIN-driven, no biometric prompt).
    let onPINUnlock: () -> Void
    /// Invoked when a DURESS pin is entered — identical UI path to a real unlock (SH-021).
    let onDuress: () -> Void

    /// The digits entered so far. Never shown in the clear — rendered as filled dots only.
    @State private var entry: String = ""
    /// SH-021: shown ONLY for `.incorrect`. A real/duress success never sets this, so there is no visual
    /// difference between the two valid PINs.
    @State private var showIncorrect = false
    /// A11 — PIN-pad digit size scales with Dynamic Type so the digits enlarge for low-vision users,
    /// while the 64×64 key frame keeps the layout stable (the glyph grows within the button).
    @ScaledMetric(relativeTo: .title) private var digitFontSize: CGFloat = 28
    /// SH-015/bug-26 — mirrors the *persisted* lockout state read from `DuressPINService` (Keychain-backed
    /// `PINAttemptStore`), refreshed after each attempt. Unlike the previous transient `@State` counter,
    /// this survives view rebuild, backgrounding, and relaunch, so the brute-force speed bump can't be
    /// reset by re-arming the lock or force-quitting. It never advances on `.real`/`.duress` (no duress
    /// tell, SH-021).
    @State private var lockedOut = false
    /// perf-6 — true while the (slow, 210k-round PBKDF2) compare runs off the main actor, so a second
    /// evaluation isn't stacked and typing never blocks on it.
    @State private var isEvaluating = false
    /// SEC-025 — monotonic timestamp of the last evaluation the pad admitted. Gate every evaluation behind
    /// `minEvaluationInterval` so a scripted keyboard (fast synthetic keypresses) can't rapid-fire compares.
    /// `isEvaluating` already blocks *concurrent* runs; this adds a min interval so back-to-back *serial*
    /// evaluations after a fast compare are also throttled. Uptime-based so it can't be gamed by clock skew.
    @State private var lastEvaluationUptime: TimeInterval = 0

    private var hasPIN: Bool { duressPIN.isPINSet }
    /// Cap entry length so the field can't grow unbounded; generous enough for long PINs.
    private let maxDigits = 12
    /// SEC-025 — minimum interval between admitted PIN-pad evaluations, enforced at the UI layer. Small
    /// enough to be invisible to a human typing, large enough to defeat a scripted rapid-fire loop.
    private let minEvaluationInterval: TimeInterval = 0.25

    var body: some View {
        ZStack {
            ThemeTokens.backgroundPrimary.ignoresSafeArea()
            VStack(spacing: ThemeTokens.spaceLG) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 48, weight: .semibold))
                    .foregroundStyle(ThemeTokens.brand)   // UIUX-003: brand green, not expense-red
                    .accessibilityHidden(true)
                Text(String(localized: "lock.title"))   // "Ghawazi is locked"
                    .font(ThemeTokens.fontTitle3)
                    .foregroundStyle(ThemeTokens.textPrimary)

                if hasPIN {
                    pinPad
                } else {
                    biometricButton
                }
            }
            .padding(ThemeTokens.spaceLG)
        }
        // bug-26: reflect a persisted backoff window that may still be active from a previous session, so
        // the speed bump survives view rebuild/backgrounding/relaunch.
        .onAppear { lockedOut = duressPIN.isLockedOut() }
    }

    // MARK: Biometric-only fallback (no PIN configured)

    private var biometricButton: some View {
        VStack(spacing: ThemeTokens.spaceMD) {
            Image(systemName: "faceid")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(ThemeTokens.brand)   // UIUX-003
                .accessibilityHidden(true)
            Button {
                Task { await onUnlock() }
            } label: {
                Text(String(localized: "lock.unlock"))   // "Unlock"
                    .font(ThemeTokens.fontBodyMedium)
                    .padding(.horizontal, ThemeTokens.spaceLG)
                    .padding(.vertical, ThemeTokens.spaceSM)
            }
            .buttonStyle(.borderedProminent)
            .tint(ThemeTokens.brand)   // UIUX-003
            .accessibilityLabel(String(localized: "lock.unlock"))
        }
    }

    // MARK: PIN pad (SH-013)

    private var pinPad: some View {
        VStack(spacing: ThemeTokens.spaceLG) {
            // Entry dots — fixed minimum count so the field's width doesn't reveal PIN length as it fills.
            HStack(spacing: ThemeTokens.spaceSM) {
                ForEach(0..<max(DuressPINService.minLength, entry.count), id: \.self) { i in
                    Circle()
                        .fill(i < entry.count ? ThemeTokens.textPrimary : ThemeTokens.textSecondary.opacity(0.25))
                        .frame(width: 12, height: 12)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(String(localized: "lock.pin.entry"))
            .accessibilityValue("\(entry.count)")

            if showIncorrect {
                Text(String(localized: "lock.pin.incorrect"))   // "Incorrect PIN"
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.semanticDebit)
                    .transition(.opacity)
            }

            // 1-9, then biometric / 0 / delete.
            let rows: [[PadKey]] = [
                [.digit("1"), .digit("2"), .digit("3")],
                [.digit("4"), .digit("5"), .digit("6")],
                [.digit("7"), .digit("8"), .digit("9")],
                [.biometric, .digit("0"), .delete]
            ]
            VStack(spacing: ThemeTokens.spaceMD) {
                ForEach(0..<rows.count, id: \.self) { r in
                    HStack(spacing: ThemeTokens.spaceLG) {
                        ForEach(rows[r], id: \.self) { key in
                            padButton(key)
                        }
                    }
                }
            }
        }
    }

    private enum PadKey: Hashable {
        case digit(String)
        case biometric
        case delete
    }

    @ViewBuilder
    private func padButton(_ key: PadKey) -> some View {
        switch key {
        case .digit(let d):
            Button { append(d) } label: {
                Text(d)
                    .font(.system(size: digitFontSize, weight: .regular))
                    .minimumScaleFactor(0.6)   // shrink to fit the fixed key if Dynamic Type pushes it large
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .frame(width: 64, height: 64)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(d)
        case .biometric:
            Button { Task { await onUnlock() } } label: {
                Image(systemName: "faceid")
                    .font(.system(size: 26, weight: .regular))
                    .foregroundStyle(ThemeTokens.brand)   // UIUX-003
                    .frame(width: 64, height: 64)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "lock.useFaceID"))
        case .delete:
            Button { deleteLast() } label: {
                Image(systemName: "delete.left")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(entry.isEmpty ? ThemeTokens.textSecondary.opacity(0.4) : ThemeTokens.textPrimary)
                    .frame(width: 64, height: 64)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(entry.isEmpty)
            .accessibilityLabel(String(localized: "lock.delete"))
        }
    }

    // MARK: Entry handling

    private func append(_ digit: String) {
        // SH-015/bug-26: ignore input while temporarily locked out after too many wrong attempts. Consult
        // the persisted service so an *expired* cool-down unblocks without waiting for a re-render, and keep
        // the mirrored `@State` in sync. Also ignore while a compare is already running (perf-6 — don't
        // stack PBKDF2 passes).
        let stillLockedOut = duressPIN.isLockedOut()
        if lockedOut != stillLockedOut { lockedOut = stillLockedOut }
        guard !stillLockedOut, !isEvaluating else { return }
        // Any keypress clears a lingering "incorrect" so the next attempt starts clean.
        if showIncorrect { withAnimation(.easeOut(duration: 0.15)) { showIncorrect = false } }
        guard entry.count < maxDigits else { return }
        entry.append(digit)
        // Evaluate as soon as the entry could be a valid PIN. We DON'T auto-submit at an exact length
        // (PIN length is secret); instead the user has reached at least the minimum and each further
        // digit re-checks, which is also why we never reveal length via auto-submit. A wrong attempt is
        // only *counted* once the entry is full (a clear "give up" boundary), so typing a longer correct
        // PIN never inflates the failure counter (SH-015).
        if entry.count >= DuressPINService.minLength {
            Task { await evaluate(isComplete: entry.count >= maxDigits) }
        }
    }

    private func deleteLast() {
        if showIncorrect { withAnimation(.easeOut(duration: 0.15)) { showIncorrect = false } }
        if !entry.isEmpty { entry.removeLast() }
    }

    /// Evaluate the current entry exactly once. `isComplete` is true only when the entry has reached the
    /// max length, the one point at which an unmatched entry is counted as a failed attempt (SH-015).
    ///
    /// perf-6: the slow 210k-round PBKDF2 compare runs on a detached task, off the main actor, so typing a
    /// digit never blocks the pad on it. bug-26: the failure counter/backoff is the *persisted*,
    /// relaunch-surviving `DuressPINService.attemptUnlock` state (Keychain-backed), not transient `@State`.
    private func evaluate(isComplete: Bool) async {
        guard !isEvaluating else { return }
        // SEC-025: min-interval rate limit so a scripted keyboard can't rapid-fire evaluations. A completed
        // full-length entry (the counted give-up boundary) always proceeds so the persisted lockout still
        // records it; only the intermediate auto-unlock checks are throttled. Uptime is monotonic, so this
        // can't be bypassed by moving the wall clock.
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if !isComplete, nowUptime - lastEvaluationUptime < minEvaluationInterval { return }
        lastEvaluationUptime = nowUptime
        isEvaluating = true
        defer { isEvaluating = false }
        // Snapshot the entry the compare runs against; typing is blocked (`isEvaluating`/`isLockedOut`)
        // while this is in flight, so the snapshot and `entry` stay in sync.
        let candidate = entry
        let service = duressPIN

        // A backoff window may already be active (persisted — it survives relaunch, bug-26). Refuse
        // without spending a guess and withhold input.
        if service.isLockedOut() { lockedOut = true; entry = ""; return }

        // SH-015: intermediate auto-unlock checks (entry ≥ min but below the give-up boundary) use the
        // pure, NON-counting `evaluate`, so typing a longer correct PIN never inflates the failure counter.
        // Only at the give-up boundary do we spend a counted attempt via `attemptUnlock`, which drives the
        // persisted escalating lockout (bug-26). Either way the slow 210k-round PBKDF2 compare runs OFF the
        // main actor (perf-6) so a keystroke never blocks the pad.
        // SH-021: `.real` and `.duress` share an IDENTICAL UI path — clear the entry and invoke the matching
        // callback with no haptic/shake/delay difference, so an observer cannot tell them apart.
        if isComplete {
            // PERF-260: the PIN compare (210k-round PBKDF2) runs at `.utility` so it doesn't contend with
            // interactive UI work on the higher-priority queues while the user keeps typing. Biometrics
            // stay `.userInitiated` (they run on the biometric path, not here).
            let result = await Task.detached(priority: .utility) {
                service.attemptUnlock(candidate)
            }.value
            switch result {
            case .resolved(.real):
                entry = ""; onPINUnlock()
            case .resolved(.duress):
                entry = ""; onDuress()
            case .resolved(.incorrect):
                break   // unreachable: attemptUnlock reports a wrong PIN as `.incorrect(...)`.
            case .incorrect:
                withAnimation(.easeIn(duration: 0.15)) { showIncorrect = true }
                entry = ""
                lockedOut = service.isLockedOut()   // mirror any backoff just armed (persisted).
            case .lockedOut:
                entry = ""; lockedOut = true
            }
        } else {
            // PERF-260: same `.utility` QoS for the intermediate (non-counting) compare — off the
            // interactive queues so keystrokes stay responsive during the slow PBKDF2 pass.
            let result = await Task.detached(priority: .utility) {
                service.evaluate(candidate)
            }.value
            switch result {
            case .real:
                service.resetAttempts(); entry = ""; onPINUnlock()
            case .duress:
                service.resetAttempts(); entry = ""; onDuress()
            case .incorrect:
                break   // don't count/flag mid-typing; the user may still be entering a longer PIN.
            }
        }
    }
}

#Preview {
    let env = AppEnvironment.preview()
    RootTabView()
        .environmentObject(env)
        .environmentObject(env.featureFlags)
        .environmentObject(env.dashboardLayoutStore)
        .environmentObject(env.entitlement)
        .environmentObject(env.appearance)
        .environmentObject(OnboardingState())
        .environmentObject(NotificationRoutingCenter())
        .task { try? await SampleData.seed(into: env.repository) }
}
