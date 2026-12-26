import SwiftUI

/// A1 — decimal/number pads have no return key, so without this the keyboard traps the user.
/// Adds a single trailing "Done" button to the keyboard accessory toolbar that resigns the
/// first responder. Apply ONCE per screen at the Form / NavigationStack container level: a
/// `.keyboard`-placement toolbar attaches to the whole keyboard, so one call covers every
/// numeric field on the screen and composes with existing .cancellationAction/.confirmationAction
/// toolbars. Uses sendAction(resignFirstResponder) so no @FocusState plumbing is required.
extension View {
    func keyboardDismissToolbar() -> some View {
        toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                .tint(ThemeTokens.brand)
            }
        }
    }
}
