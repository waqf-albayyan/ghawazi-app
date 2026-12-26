// S17 — task 99: central, preference-gated haptic feedback.
//
// Every in-app haptic routes through here so the single `AppearanceSettings.hapticsEnabled` toggle can
// silence them all. We never override the OS-level system-haptics setting — UIKit's generators already
// no-op when the user has disabled haptics device-wide, so this is purely an *additional* app-level
// opt-out. On non-haptic hardware (Simulator, iPad) the generators are simply inert.
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// A small vocabulary of semantic haptics, mapped onto UIKit's feedback generators. Callers express
/// intent (`.success`, `.selection`) rather than poking a generator directly, and the gate is applied
/// once, here.
public enum Haptic: Sendable {
    /// A confirming success notification (e.g. a transaction saved).
    case success
    /// A warning notification (e.g. a low-confidence parse needs review).
    case warning
    /// An error notification (e.g. a failed action).
    case error
    /// A light selection tick (e.g. changing a picker / scope).
    case selection
    /// A light impact (e.g. a button press, a tile toggle).
    case lightImpact
    /// A medium impact (e.g. a primary action).
    case mediumImpact
}

/// Plays semantic haptics, honoring the app-level `hapticsEnabled` preference. `@MainActor` because
/// UIKit feedback generators must run on the main thread.
@MainActor
public enum HapticFeedback {

    #if canImport(UIKit) && !os(watchOS)
    // Pooled generators reused across calls — allocating a fresh generator per `play` is wasteful, and
    // holding them warm also lets UIKit keep the Taptic Engine primed. All accessed on the main actor.
    private static let notificationGenerator = UINotificationFeedbackGenerator()
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let lightImpactGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumImpactGenerator = UIImpactFeedbackGenerator(style: .medium)
    #endif

    /// Play `haptic`, unless the user has turned in-app haptics off. Reads the preference via the
    /// `AppearanceSettings` persisted accessor so non-View call sites work without an injected instance.
    public static func play(_ haptic: Haptic, enabled: Bool = AppearanceSettings.persistedHapticsEnabled()) {
        guard enabled else { return }
        #if canImport(UIKit) && !os(watchOS)
        switch haptic {
        case .success:
            notificationGenerator.notificationOccurred(.success)
        case .warning:
            notificationGenerator.notificationOccurred(.warning)
        case .error:
            notificationGenerator.notificationOccurred(.error)
        case .selection:
            selectionGenerator.selectionChanged()
        case .lightImpact:
            lightImpactGenerator.impactOccurred()
        case .mediumImpact:
            mediumImpactGenerator.impactOccurred()
        }
        #endif
    }
}
