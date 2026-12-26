// SwiftUI @main entry point: builds the app environment and shows the root tab navigation.
import SwiftUI
import UIKit
import UserNotifications

@main
struct GhawaziApp: App {
    @State private var session = UUID()

    var body: some Scene {
        WindowGroup {
            LedgerSession(startFresh: { session = UUID() })
                .id(session)
        }
    }
}

/// Recreate the environment and all preference-backed stores after confirmed
/// erasure. Reusing the previous session could republish the previous ledger.
private struct LedgerSession: View {
    let startFresh: () -> Void
    @StateObject private var env = AppEnvironment.live()
    @Environment(\.scenePhase) private var scenePhase
    /// Category 9 — onboarding/migration state read by the onboarding flow + setup checklist.
    @StateObject private var onboarding = OnboardingState()
    /// Feature B (notification tap routing) — the `UNUserNotificationCenterDelegate` that turns a tapped
    /// notification into a `NotificationDestination` (see `NotificationRouter`) and republishes it as
    /// observable state for `RootTabView` to consume. Registered as the OS delegate below; RootTabView
    /// only ever navigates off `pendingDestination` once the app-lock gate confirms the app is unlocked
    /// (see `RootTabView.routeToPendingNotificationDestination`) — a tap never bypasses the lock screen.
    @StateObject private var notificationRouting = NotificationRoutingCenter()
    /// Cold-launch splash, dismissed once the first load settles.
    @State private var showSplash = true
    /// E-12 — true when `PersistenceController` couldn't open ANY on-disk store this launch (e.g. disk
    /// full) and fell back to a throwaway in-memory container. Read once at launch: if this launch is
    /// blocked, nothing written this session would persist anyway, so the app shows an explanatory
    /// full-screen state instead of silently running on data that vanishes when the app is killed.
    @State private var recoveryReady = false
    @State private var recoveryFailed = false
    @State private var launchBlocked = PersistenceController.isLaunchBlocked()

    var body: some View {
        Group {
            ZStack {
                if env.erasure == .retryLocal {
                    if launchBlocked {
                        LaunchBlockedView()
                    } else {
                        MuscatStatusPage(symbol: "exclamationmark.triangle", tone: .honey,
                                         title: "erase.local.title", detail: Text("erase.local.detail")) {
                            Button("erase.local.retry", role: .destructive) {
                                Task {
                                    do { try await env.deleteAccount() }
                                    catch { AppLog.general.error("Local erasure remains pending") }
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                } else if env.erasure == .complete {
                    MuscatStatusPage(symbol: "checkmark", tone: .mint,
                                     title: "erase.complete", detail: Text("erase.complete.detail")) {
                        Button("erase.fresh", action: startFresh).buttonStyle(.borderedProminent)
                    }
                } else if env.erasure == .retrying {
                    ProgressView("erase.local.progress")
                } else if recoveryFailed || env.recoveryBlocked {
                    MuscatStatusPage(symbol: "externaldrive.badge.exclamationmark", tone: .honey,
                                     title: "restore.recovery.title", detail: Text("restore.recovery.blocked")) {
                        EmptyView()
                    }
                } else if !recoveryReady {
                    ProgressView()
                } else if launchBlocked {
                    LaunchBlockedView()
                } else {
                    Group {
                        #if DEBUG
                        if LocalAcceptancePolicy.isEnabled {
                            LocalAcceptanceView()
                        } else {
                            RootTabView()
                        }
                        #else
                        RootTabView()
                        #endif
                    }
                        .id(env.restorationGeneration)
                        .environmentObject(env)
                        .disabled(env.isRestoring || env.erasure == .deleting)
                        .environmentObject(env.featureFlags)
                        .environmentObject(env.dashboardLayoutStore)   // S16: observe live layout edits
                        .environmentObject(env.entitlement)            // FB1-75/S16: observe tier (trial + premium)
                        .environmentObject(onboarding)                 // Category 9: onboarding/migration state
                        .environmentObject(env.appearance)             // Category 12: personalization
                        .environmentObject(env.categoryAppearanceStore) // Category 12: per-category appearance
                        .environmentObject(notificationRouting)         // Feature B: notification tap routing
                        .privacyBlur()   // v0.10.0: cover the app-switcher snapshot when not active
                        // v0.11.3: demo-cohort auto-seed disabled — no sample transactions on any build
                        // (TestFlight/DEBUG included). SampleData.seedDemoCohort remains for tests; the
                        // decoy scope and demo mode still use SampleData independently.
                        .onChange(of: scenePhase) { _, phase in
                            // v0.11.2: mark a clean exit so an in-foreground crash is detected next launch.
                            if phase == .background { env.telemetry.endSessionCleanly() }
                        }
                        .onAppear {
                            // Feature B — register once; idempotent (re-assigning the same delegate on a
                            // later `onAppear`, e.g. after a view-identity churn, is harmless).
                            if !LocalAcceptancePolicy.isEnabled { UNUserNotificationCenter.current().delegate = notificationRouting }
                        }
                }

                if showSplash && env.erasure == .idle && !launchBlocked && recoveryReady && !recoveryFailed {
                    SplashView()
                        .transition(.opacity)
                        .zIndex(1)
                        .task {
                            // PE-080: Drive dismissal off a "first load settled" signal (1.2s as a floor).
                            // JI-01: hard timeout backstop — `HomeView`'s `.task` chain (whose tail sets
                            // `firstLoadSettled`) can be cancelled by unrelated `.id` churn (lockResetToken,
                            // appearance changes) before it ever reaches that tail, leaving the splash
                            // spinning forever. `RootTabView.refreshForeground` now ALSO sets the flag as a
                            // second path (see `AppEnvironment.markFirstLoadSettled`); this timeout is the
                            // last-resort backstop in case both paths are starved.
                            let start = Date()
                            let hardTimeout: TimeInterval = 5
                            while !env.firstLoadSettled && Date().timeIntervalSince(start) < hardTimeout {
                                try? await Task.sleep(nanoseconds: 50_000_000)
                            }
                            let elapsed = Date().timeIntervalSince(start)
                            if elapsed < 1.2 {
                                try? await Task.sleep(nanoseconds: UInt64((1.2 - elapsed) * 1_000_000_000))
                            }
                            // Honor Reduce Motion for the crossfade-out (no SwiftUI environment here).
                            withAnimation(Motion.resolve(.easeOut(duration: 0.45))) { showSplash = false }
                        }
                }
            }
            .fontDesign(.rounded)
            .formStyle(MuscatFormStyle())
            .tint(ThemeTokens.brand)
            .background(ThemeTokens.backgroundPrimary.ignoresSafeArea())
            .task {
                guard env.erasure == .idle && !recoveryReady && !recoveryFailed else { return }
                do { try await env.prepareDurabilityBeforeUse(); recoveryReady = true }
                catch { recoveryFailed = true }
            }
        }
    }
}

/// E-12 — full-screen state shown when `PersistenceController` could not open (or create) any on-disk
/// store this launch, so the app is running on a throwaway in-memory container that discards everything
/// the instant it's killed. Previously this condition was a `fatalError` crash-loop with no way out;
/// freeing up storage space and reopening the app is now a real recovery path (nothing on the user's
/// actual store was touched — the real data is intact and untouched on disk).
private struct LaunchBlockedView: View {
    /// GZ-DATA-LOSS — distinguish "this version couldn't open your (intact) data" from "your storage is
    /// full". Both block launch on a throwaway store, but the causes and the reassurance differ, and
    /// showing "storage full" for a migration issue would be both wrong and alarming.
    private let dataPreserved = PersistenceController.isStoreUnopenablePreserved()

    private var message: String {
        dataPreserved
            ? String(
                localized: "launch.dataUnopenable",
                defaultValue: "This version of Ghawazi couldn't open your saved data — but nothing was deleted. Your data is safe on this device. Please update to the latest version, or reinstall the app and restore from your backup."
              )
            : String(
                localized: "launch.storageFull",
                defaultValue: "Your iPhone's storage is full, so Ghawazi can't open your data safely. Free up some space and reopen the app — your data is intact."
              )
    }

    var body: some View {
        MuscatStatusPage(symbol: dataPreserved ? "lock.doc" : "externaldrive.fill.trianglebadge.exclamationmark",
                         tone: .honey, title: "launch.unavailable.title", detail: Text(message)) {
            EmptyView()
        }
    }
}

/// Startup splash: the user's **selected app icon**, centered at 3× its Home-Screen size (60pt → 180pt),
/// over the app background. The alternate icon can't be loaded by `UIImage(named:)`, so we resolve the
/// live selection to its bundled preview face. Crossfades to the app once loading settles.
private struct SplashView: View {
    /// 3× the 60pt Home-Screen icon.
    private let side: CGFloat = 180
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private var iconAsset: String {
        AppIconOption.resolve(alternateIconName: UIApplication.shared.alternateIconName).previewAssetName
    }

    var body: some View {
        ZStack {
            ThemeTokens.backgroundPrimary.ignoresSafeArea()
            Image(iconAsset)
                .resizable()
                .scaledToFill()
                .frame(width: side, height: side)
                // iOS Home-Screen squircle: radius ≈ 22.37% of the side, continuous curvature.
                .clipShape(RoundedRectangle(cornerRadius: side * 0.2237, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 24, y: 10)
                .scaleEffect(appeared ? 1 : 0.92)
                .opacity(appeared ? 1 : 0)
        }
        .onAppear {
            guard !reduceMotion else { appeared = true; return }
            withAnimation(.easeOut(duration: 0.5)) { appeared = true }
        }
    }
}

// MARK: - Feature B — notification tap routing (items 54–62)

/// Bridges a delivered/tapped notification to `NotificationRouter.destination(...)` and republishes the
/// result as observable `@Published` state, so `RootTabView` can navigate on the main-actor UI layer.
///
/// Deliberately does NO navigation itself: `UNUserNotificationCenterDelegate` callbacks can fire before
/// `RootTabView` exists (cold launch from a notification tap) or while the app-lock is engaged, and a tap
/// must land on the lock screen first and only navigate after a successful unlock (see
/// `RootTabView.routeToPendingNotificationDestination`, gated on `env.appLock.isLocked`). Setting
/// `pendingDestination` here is therefore safe regardless of lock state — the CONSUMER enforces the gate.
@MainActor
final class NotificationRoutingCenter: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    /// The most recently tapped notification's destination, awaiting consumption by `RootTabView`. `nil`
    /// once consumed (or when nothing is pending).
    @Published var pendingDestination: NotificationDestination?

    /// Foreground presentation: without a delegate, iOS never shows a banner while the app is in the
    /// foreground. `NotificationService` already gates every alert on the user's own opt-in preference
    /// before scheduling it, so showing it here (banner + sound + badge) matches the same alert the user
    /// would otherwise only see from the background/locked state — no new alert surface is introduced.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    /// The user tapped a delivered notification. Resolve its destination via the pure, already-unit-tested
    /// `NotificationRouter` and hand it to the main actor for `RootTabView` to consume once unlocked.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let content = response.notification.request.content
        let destination = NotificationRouter.destination(
            categoryIdentifier: content.categoryIdentifier,
            requestIdentifier: response.notification.request.identifier
        )
        Task { @MainActor in
            self.pendingDestination = destination
        }
        completionHandler()
    }
}
