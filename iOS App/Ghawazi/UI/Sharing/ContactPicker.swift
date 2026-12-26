// A thin SwiftUI wrapper over the system Contacts picker (#117). Picking from Contacts is an OPTIONAL
// enhancement — a typed name always splits — so this never blocks the flow. It uses
// `CNContactPickerViewController`, which presents the system picker WITHOUT requiring the app to hold
// Contacts authorization (the user picks inside Apple's UI and only the chosen contact is returned),
// so no Contacts permission prompt or `NSContactsUsageDescription` is needed for picking.
import SwiftUI
import ContactsUI

/// Presents the system contact picker and returns the chosen contact's display name + identifier.
struct ContactPicker: UIViewControllerRepresentable {
    /// Called with (displayName, contactIdentifier) when the user picks someone; not called on cancel.
    let onPick: (String, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> CNContactPickerViewController {
        let picker = CNContactPickerViewController()
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: CNContactPickerViewController, context: Context) {}

    final class Coordinator: NSObject, CNContactPickerDelegate {
        let onPick: (String, String) -> Void
        init(onPick: @escaping (String, String) -> Void) { self.onPick = onPick }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
            let name = CNContactFormatter.string(from: contact, style: .fullName)
                ?? [contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " ")
            let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
            onPick(display.isEmpty ? String(localized: "Contact") : display, contact.identifier)
        }
    }
}
