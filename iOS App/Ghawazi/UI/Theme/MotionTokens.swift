// Reduce-Motion-aware animation helpers, so user-facing motion honors the system
// "Reduce Motion" accessibility setting app-wide (the native equivalent of `prefers-reduced-motion`).
//
// The contract: state still changes (functional transitions are preserved), but the *motion* is
// dropped when Reduce Motion is on. Two entry points:
//
//  • `Motion.resolve(_:)` — a non-view, non-environment path (reads `UIAccessibility.isReduceMotionEnabled`)
//    for call sites that have no SwiftUI environment, e.g. inside an `ObservableObject` or a free function.
//  • `withMotion(reduceMotion:_:_:)` / `Animation.respectingReduceMotion(_:reduceMotion:)` — for views that
//    already read `@Environment(\.accessibilityReduceMotion)` (the preferred, reactive path).
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum Motion {
    /// Whether the system Reduce Motion setting is on, read without a SwiftUI environment. Prefer the
    /// `@Environment(\.accessibilityReduceMotion)` value inside views; this is for non-view call sites.
    static var isReduceMotionEnabled: Bool {
        #if canImport(UIKit)
        UIAccessibility.isReduceMotionEnabled
        #else
        false
        #endif
    }

    /// Returns the given animation, or `nil` (no animation) when Reduce Motion is on. Use the `nil` result
    /// with `withAnimation(_:)` so the state change still applies, just without motion.
    static func resolve(_ animation: Animation?) -> Animation? {
        isReduceMotionEnabled ? nil : animation
    }
}

extension Animation {
    /// This animation, or `nil` (instant) when the passed Reduce-Motion flag is on. Pass the view's
    /// `@Environment(\.accessibilityReduceMotion)` value so the result is reactive to the setting.
    static func respectingReduceMotion(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }
}

/// Run a state change with the given animation, dropping the motion when Reduce Motion is on. Keeps the
/// mutation (the `body` still runs) so the UI still updates — it just doesn't animate.
@MainActor
func withMotion<Result>(
    reduceMotion: Bool,
    _ animation: Animation,
    _ body: () throws -> Result
) rethrows -> Result {
    try withAnimation(reduceMotion ? nil : animation, body)
}
