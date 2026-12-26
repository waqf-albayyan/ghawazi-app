// RTL fix for numeric text entry — a `.decimalPad`/`.numberPad` field renders BLANK while focused in
// the Arabic build unless its text is pinned to the physical left edge.
import SwiftUI

/// Text alignment for a numeric (`.decimalPad` / `.numberPad`) `TextField`.
///
/// **The bug this exists for.** In the Arabic (RTL) build, a numeric field whose text sits on the
/// physical RIGHT — which is what the default *natural* alignment and an explicit `.leading` both
/// resolve to under RTL — draws **nothing at all while it has focus**. The user taps the amount field,
/// types a perfectly valid figure (Save even enables, because the state behind it is correct), and the
/// row looks empty; the value only appears once the field resigns first responder. Reproduced on iOS 26
/// in the Arabic simulator build on every affected screen — New Transaction, Transaction detail, salary
/// setup, budget cap — and *not* reproduced on the plain-keyboard fields beside them (a merchant name
/// types and renders normally), so it is specific to the numeric keyboards' LTR digit run being laid out
/// in an RTL paragraph.
///
/// **The fix.** Pin the digits to the physical LEFT edge. Under RTL that is `.trailing`; under LTR it is
/// `.leading`, which is already the default — so **English rendering is unchanged** and only the Arabic
/// build moves. This is the same instinct `CurrencyAmount` applies to every read-only figure (UX#12: a
/// monetary amount reads left-to-right in Arabic too), expressed for an editable field.
///
/// **Where to apply it.** Every numeric `TextField` that does *not* already carry an explicit
/// `.multilineTextAlignment(.trailing)`. The fields that already do are unaffected by the bug — under RTL
/// `.trailing` is the physical left, which is exactly what this modifier produces — so they are left
/// alone rather than churned through here.
private struct NumericFieldAlignment: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.multilineTextAlignment(layoutDirection == .rightToLeft ? .trailing : .leading)
    }
}

extension View {
    /// Keeps a numeric `TextField`'s digits visible while it is focused in the Arabic build.
    /// See `NumericFieldAlignment` for the defect this works around; a no-op under LTR.
    func numericFieldAlignment() -> some View { modifier(NumericFieldAlignment()) }
}
