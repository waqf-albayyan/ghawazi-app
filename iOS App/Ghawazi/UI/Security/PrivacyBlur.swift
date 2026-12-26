// Blurs the app snapshot in the app switcher to protect sensitive screens.
//
// v0.10.0-alpha. iOS captures a snapshot of the app the moment it leaves the foreground; that image
// is what the app switcher shows and the system caches it on disk. A finance screen (balances,
// transactions) would leak there. We cover the UI with a frosted, branded panel whenever the scene
// is not `.active` — covering on `.inactive` (not just `.background`) is what actually protects the
// snapshot, because the system takes it during the inactive transition.
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The pure, testable rule for when sensitive content must be hidden behind the privacy cover.
enum PrivacyBlur {
    /// Cover whenever the scene is not active. Kept separate from the view so it can be unit-tested
    /// headlessly (no rendering): `.active` → visible, `.inactive`/`.background` → covered.
    static func shouldObscure(for phase: ScenePhase) -> Bool {
        phase != .active
    }

    /// SEC-178 — combined cover rule. Hide sensitive content when the scene is not active **or** the
    /// screen is being actively captured (screen recording, AirPlay, or a wired/QuickTime mirror). The
    /// second condition protects a live mirror to a TV, projector, or video call from showing balances
    /// and transactions. Pure so it can be unit-tested headlessly.
    static func shouldObscure(for phase: ScenePhase, isCaptured: Bool) -> Bool {
        shouldObscure(for: phase) || isCaptured
    }
}

/// The cover shown over sensitive content in the app-switcher snapshot. A frosted material gives the
/// expected blur, layered over an **opaque** branded background so nothing underneath can leak into the
/// cached snapshot (a translucent blur alone can still hint at shapes).
struct PrivacyBlurView: View {
    @ScaledMetric(relativeTo: .largeTitle) private var lockIconSize: CGFloat = 40
    var body: some View {
        ZStack {
            ThemeTokens.backgroundPrimary            // opaque floor: guarantees no content shows through
            Rectangle().fill(.ultraThinMaterial)     // frosted blur over that floor
            VStack(spacing: ThemeTokens.spaceSM) {
                Image(systemName: "lock.fill")
                    .font(.system(size: lockIconSize, weight: .semibold))
                    .foregroundStyle(ThemeTokens.semanticDebit)
                Text("Ghawazi")
                    .font(ThemeTokens.fontTitle3)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            .accessibilityHidden(true)
        }
        .ignoresSafeArea()
    }
}

#if canImport(UIKit)
/// SEC-185 — window-level privacy cover. The SwiftUI `.overlay` on the app root only covers the main
/// view tree; surfaces presented in their **own** window (a share sheet / `UIActivityViewController`
/// host, or any sheet on a separate `UIWindow`) sit *above* that overlay and would leak into the
/// app-switcher snapshot uncovered. This manages a dedicated, top-most `UIWindow` that draws the same
/// `PrivacyBlurView` above everything — including those out-of-tree surfaces — using the exact same
/// `PrivacyBlur.shouldObscure` rule (SEC-178) as the single source of truth for *when* to cover.
@MainActor
final class PrivacyCoverWindow {
    static let shared = PrivacyCoverWindow()
    private var window: UIWindow?
    private init() {}

    /// Show or hide the top-most cover window. Lazily attaches the window to the current foreground
    /// window scene the first time it is needed; hides (never destroys) it otherwise so the same
    /// instance is reused across background/foreground cycles.
    func setCovered(_ covered: Bool) {
        guard covered else {
            window?.isHidden = true
            return
        }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        guard let scene else { return }

        let cover: UIWindow
        if let existing = window, existing.windowScene === scene {
            cover = existing
        } else {
            cover = UIWindow(windowScene: scene)
            let host = UIHostingController(rootView: PrivacyBlurView())
            host.view.backgroundColor = .clear
            cover.rootViewController = host
            // Above the status bar / alert layer so it also covers a presented share sheet.
            cover.windowLevel = .alert + 1
            window = cover
        }
        cover.isHidden = false
    }
}
#endif

private struct PrivacyBlurModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    /// S1: user-controlled gate for the app-switcher privacy cover. Default ON preserves the prior
    /// always-cover behavior; turning it off in Settings removes the cover entirely. Key is shared with
    /// the Settings toggle (`SettingsView`).
    @AppStorage("ghawazi.security.hideInAppSwitcher") private var hideInAppSwitcher = true

    /// SEC-178: live screen-capture state. Seeded from `UIScreen.main.isCaptured` and kept current by
    /// observing `capturedDidChangeNotification`, so an in-flight recording/mirror covers the UI even
    /// while the app stays foreground-active (a scene-phase-only cover would miss that case).
    @State private var isCaptured: Bool = PrivacyBlurModifier.currentCaptureState()

    private static func currentCaptureState() -> Bool {
        #if canImport(UIKit)
        return UIScreen.main.isCaptured
        #else
        return false
        #endif
    }

    /// Single source of truth for whether the cover should currently be shown, honouring the S1 gate
    /// and the SEC-178 rule. Reused by both the in-tree overlay and the SEC-185 window-level cover.
    private var isCovered: Bool {
        hideInAppSwitcher && PrivacyBlur.shouldObscure(for: scenePhase, isCaptured: isCaptured)
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if isCovered {
                    PrivacyBlurView()
                }
            }
            #if canImport(UIKit)
            .onReceive(
                // Foundation-qualified: the app declares its own `protocol NotificationCenter`
                // (NotificationService.swift) which otherwise shadows Foundation's class here.
                Foundation.NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)
            ) { _ in
                isCaptured = PrivacyBlurModifier.currentCaptureState()
            }
            .onChange(of: scenePhase) { _, _ in
                // Re-sync on return to foreground: capture can start/stop while backgrounded and the
                // notification may not fire, so recompute the state whenever the scene phase changes.
                isCaptured = PrivacyBlurModifier.currentCaptureState()
                // SEC-185: also drive the window-level cover so out-of-tree surfaces (share-sheet
                // host, sheets on their own window) are obscured with the same rule.
                PrivacyCoverWindow.shared.setCovered(isCovered)
            }
            .onChange(of: isCaptured) { _, _ in
                PrivacyCoverWindow.shared.setCovered(isCovered)
            }
            #endif
    }
}

extension View {
    /// Hide this view behind the privacy cover whenever the app is not active, so the app-switcher
    /// snapshot never shows sensitive content. Applied once at the app root (see `GhawaziApp`).
    func privacyBlur() -> some View {
        modifier(PrivacyBlurModifier())
    }
}

// MARK: - Previews

#Preview("Cover") {
    PrivacyBlurView()
}

#Preview("Over content") {
    ZStack {
        VStack { Text("OMR 1,234.500").font(.largeTitle) }   // pretend-sensitive content
        PrivacyBlurView()
    }
}
