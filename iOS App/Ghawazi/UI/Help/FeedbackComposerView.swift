// In-app feedback / contact composer (#129). The user picks a kind, types a message, and either opens
// Mail (mailto:) or shares the composed text — NO server is involved. The payload is built by the pure
// `FeedbackComposer`; this view only collects input and hands the result to Mail / a share sheet, so the
// user always sees exactly what is sent. Carries only the user's text + non-identifying diagnostics —
// never any financial data.
import SwiftUI

struct FeedbackComposerView: View {
    @Environment(\.openURL) private var openURL

    @State private var kind: FeedbackKind = .bug
    @State private var message = ""
    @State private var showNoMailAlert = false
    /// Whether the exact-contents preview is expanded, so the user can inspect the full support bundle
    /// (their message + diagnostics footer) before it leaves the device.
    @State private var showDiagnosticsPreview = false

    /// The live payload, rebuilt as the user types. Diagnostics are read once per render from the bundle.
    private var payload: FeedbackPayload {
        FeedbackComposer().makePayload(
            kind: kind,
            message: message,
            diagnostics: AppDiagnostics.current()
        )
    }

    private var canSend: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section {
                Picker("Topic", selection: $kind) {
                    ForEach(FeedbackKind.allCases) { k in
                        Text(k.label.resolved(Locale.current)).tag(k)
                    }
                }
            }

            Section {
                TextEditor(text: $message)
                    .frame(minHeight: 140)
                    .accessibilityLabel(Text("Your message"))
            } header: {
                Text("Your message")
            } footer: {
                Text("We include your app version and device model to help us reproduce issues. No transactions, amounts, or messages are included.")
            }

            // Full transparency: show the user the exact bytes of the support bundle — their message plus
            // the plain diagnostics footer — before anything is shared. Nothing else is ever attached.
            Section {
                DisclosureGroup(isExpanded: $showDiagnosticsPreview) {
                    Text(payload.body)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Preview what's sent", systemImage: "doc.text.magnifyingglass")
                }
            } footer: {
                Text("This is the complete support bundle. It contains only your message and non-identifying diagnostics — nothing else leaves your device.")
            }

            Section {
                if let mailtoURL = payload.mailtoURL {
                    Button {
                        sendByMail(mailtoURL)
                    } label: {
                        Label("Email us", systemImage: "envelope")
                    }
                    .disabled(!canSend)
                }

                // Share sheet fallback (Messages, Notes, copy) for users with no Mail account.
                ShareLink(item: payload.body, subject: Text(payload.subject)) {
                    Label("Share instead", systemImage: "square.and.arrow.up")
                }
                .disabled(!canSend)
            } footer: {
                Text("You'll be able to review the message before it's sent.")
            }
        }
        .navigationTitle("Send feedback")
        .navigationBarTitleDisplayMode(.inline)
        .alert("No email account", isPresented: $showNoMailAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("No email account is set up on this device. Use “Share instead” to send your feedback another way.")
        }
    }

    /// Open the composed `mailto:` URL. If the device can't open it (no Mail account), fall back to an
    /// alert pointing at the share option — nothing is lost.
    private func sendByMail(_ url: URL) {
        openURL(url) { accepted in
            if !accepted { showNoMailAlert = true }
        }
    }
}

#Preview {
    NavigationStack { FeedbackComposerView() }
}
