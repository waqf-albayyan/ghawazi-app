// Unknown-message report (#130). One tap to capture a bank message Ghawazi couldn't read, reusing the
// existing `DriftCaptureStore` (the same store the background ingestion path feeds when a KNOWN bank's
// message drifts). The capture stays ON THIS DEVICE — encrypted, never uploaded — so the user can teach
// a template later (Settings ▸ Capture & Automation ▸ Test the parser). Honors the same consent gate as the background path:
// when raw-message retention is OFF, capture is a no-op and the UI says so.
import SwiftUI

struct UnknownMessageReportView: View {
    /// Shared with Settings (the background path reads the same store/consent). A live instance lets the
    /// captured-count update immediately.
    @StateObject private var store = DriftCaptureStore()

    @State private var draft = ""
    /// Detected sender hint the user can optionally provide so a captured message is attributed.
    @State private var senderHint = ""
    @State private var didCapture = false
    /// Honor Reduce Motion: the confirmation still appears, just without the animated reveal.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// SEC#24: the same opt-out toggle the background path honors. When off, we don't keep raw text.
    @AppStorage(DriftCaptureStore.retainRawMessagesKey) private var retainRawMessages = true

    private var canReport: Bool {
        retainRawMessages && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $draft)
                    .frame(minHeight: 120)
                    .accessibilityLabel(Text("Message text"))
                TextField("Sender (optional)", text: $senderHint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("The message Ghawazi couldn't read")
            } footer: {
                if retainRawMessages {
                    Text("Paste the bank message that wasn't read. It's kept on this device only — encrypted, never uploaded, and deleted automatically after 90 days — so you can teach Ghawazi to read it.")
                } else {
                    Text("parser.retention.off")
                }
            }

            Section {
                Button {
                    report()
                } label: {
                    Label("parser.retention.save", systemImage: "tray.and.arrow.down")
                }
                .disabled(!canReport)

                if didCapture {
                    Label("parser.retention.saved",
                          systemImage: "checkmark.circle")
                        .foregroundStyle(ThemeTokens.semanticCredit)
                        .font(ThemeTokens.fontFootnote)
                }
            }

            if !store.messages.isEmpty {
                Section {
                    ForEach(store.messages) { message in
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                            Text(message.displayName)
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(ThemeTokens.textSecondary)
                            Text(message.rawMessage)
                                .font(ThemeTokens.fontCaption)
                                .foregroundStyle(ThemeTokens.textTertiary)
                                .lineLimit(2)
                        }
                    }
                    .onDelete(perform: delete)
                } header: {
                    Text("parser.retention.history")
                } footer: {
                    Text("parser.retention.duration")
                }
            }
        }
        .navigationTitle("parser.retention.title")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.reload() }
    }

    /// Capture the message through the SAME consent-gated, file-protected store the background path uses.
    private func report() {
        let trimmedSender = senderHint.trimmingCharacters(in: .whitespacesAndNewlines)
        DriftCaptureStore.record(
            rawMessage: draft,
            senderId: trimmedSender.isEmpty ? nil : trimmedSender,
            bankId: nil
        )
        store.reload()
        draft = ""
        senderHint = ""
        withMotion(reduceMotion: reduceMotion, .default) { didCapture = true }
    }

    private func delete(at offsets: IndexSet) {
        // Snapshot the rendered array before touching the live store: the background ingestion path (and
        // `reload()`) can re-order/reload `store.messages` between render and delete, so resolving an
        // offset into the *current* array can hit a different (or out-of-bounds) row. Capture the stable
        // `id`s of the swiped rows, then delete by id.
        let snapshot = store.messages
        let idsToRemove = offsets.compactMap { snapshot.indices.contains($0) ? snapshot[$0].id : nil }
        for id in idsToRemove {
            if let message = store.messages.first(where: { $0.id == id }) { store.remove(message) }
        }
    }
}

#Preview {
    NavigationStack { UnknownMessageReportView() }
}
