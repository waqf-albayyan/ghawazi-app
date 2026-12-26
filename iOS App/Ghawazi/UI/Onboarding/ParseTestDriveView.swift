// The parse "test-drive": paste a message, see the per-field regex result, fix via AI, teach a template.
// Dry-run only — nothing here is ever written to the transaction store (v0.7.9, parts 2 & 3).
import SwiftUI

@MainActor
final class TestDriveViewModel: ObservableObject {

    @Published var input = ""
    @Published var sender = ""
    @Published var preview: ParsePreview?

    // AI deferral
    @Published var aiBusy = false
    @Published var aiNote: String?

    // Teach-a-template form (seeded from the current result / AI, then user-editable)
    @Published var showTeach = false
    @Published var correctAmount = ""
    @Published var correctBalance = ""
    @Published var correctDirection: TransactionDirection = .debit
    @Published var savedNote: String?

    /// Persisted on-device; shared (UserDefaults) with the background ingestion path.
    let store: CustomTemplateStore
    private let templates = IngestionComposition.launchTemplates

    /// Drift self-heal (v0.13.7): KNOWN banks' messages the parser couldn't read, captured by the
    /// background intake path, surfaced here so the user can teach a template for the drifted format.
    @Published var driftMessages: [DriftMessage] = []
    let driftStore: DriftCaptureStore

    init(store: CustomTemplateStore, driftStore: DriftCaptureStore? = nil) {
        self.store = store
        // Built in the @MainActor init body rather than as a default argument: DriftCaptureStore's
        // initializer is @MainActor-isolated, and Swift evaluates default-argument expressions in a
        // nonisolated context (a concurrency error). Mirrors AppEnvironment's FeatureFlags/AuthService.
        let resolvedDrift = driftStore ?? DriftCaptureStore()
        self.driftStore = resolvedDrift
        self.driftMessages = resolvedDrift.messages
    }

    /// Re-read captures from disk (the background path may have added some while this view was away).
    func reloadDrift() {
        driftStore.reload()
        driftMessages = driftStore.messages
    }

    /// Load a captured drift message into the editor and analyze it, so the user can fix it in one tap.
    func loadDrift(_ message: DriftMessage) {
        input = message.rawMessage
        sender = message.senderId ?? ""
        analyze()
    }

    func dismissDrift(_ message: DriftMessage) {
        driftStore.remove(message)
        driftMessages = driftStore.messages
    }

    private func removeDriftMatching(_ rawMessage: String) {
        guard let match = driftMessages.first(where: { $0.rawMessage == rawMessage }) else { return }
        driftStore.remove(match)
        driftMessages = driftStore.messages
    }

    func analyze() {
        savedNote = nil; aiNote = nil
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { preview = nil; return }
        preview = DryRunParser(customTemplates: store.templates, templates: templates)
            .preview(trimmed, senderId: sender.trimmedNonEmpty)
        seedTeachForm()
    }

    /// Defer to AI when the deterministic result is wrong/missing. AI is useful
    /// here because regex already failed. On success it pre-fills the teach form for confirmation.
    func askAI() async {
        aiNote = nil
        aiBusy = true; defer { aiBusy = false }
        let client = OnDeviceAIClient.system(userEnabled: FeatureFlags.persistedAIEnabled())
        guard client.isAvailable else {
            switch client.availability.unavailableReason {
            case .disabledByUser:    aiNote = String(localized: "On-device AI is turned off in Settings — turn it on to use this.")
            case .deviceUnsupported: aiNote = String(localized: "This device doesn’t support on-device AI.")
            case .modelNotReady:     aiNote = String(localized: "On-device AI is still getting ready — try again shortly.")
            case .requiresPremium, .none: aiNote = String(localized: "This device doesn’t support on-device AI.")
            }
            return
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // AI-1: the deterministic dry-run preview (`preview?.result`) may already have anchored some
        // fields even though the user tapped "Ask AI" (e.g. it recognised amount/direction/date but not
        // the merchant) — hand those over as `known` so the request is constrained to the actual gap
        // instead of re-asking for everything. `preview` is nil / has no `result` (nothing recognised at
        // all) exactly when there's nothing to hand over, which resolves to the pre-AI-1 "ask everything"
        // shape automatically.
        let known = preview?.result?.aiKnownFields ?? .none
        let missing = preview?.result?.aiMissingFields ?? ParsedFieldKind.aiExtractable
        if let extraction = await client.extractTransaction(
            rawMessage: trimmed, senderId: sender.trimmedNonEmpty, known: known, missing: missing
        ), extraction.hasRequiredFields {
            correctDirection = extraction.direction ?? .debit
            correctAmount = extraction.amount?.decimalString ?? correctAmount
            showTeach = true
            aiNote = String(localized: "AI extracted the fields below — confirm to teach a template.")
        } else {
            aiNote = String(localized: "AI couldn't extract a transaction from this message.")
        }
    }

    /// Turn the confirmed fields into an on-device custom template (no transaction is stored).
    func teach() {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let confirmed = CustomTemplate.Confirmed(
            amountText: correctAmount.trimmingCharacters(in: .whitespaces),
            direction: correctDirection,
            balanceText: correctBalance.trimmedNonEmpty
        )
        guard let template = CustomTemplate.learned(
            name: sender.trimmedNonEmpty ?? String(localized: "My template"),
            senderId: sender.trimmedNonEmpty,
            rawMessage: trimmed,
            confirmed: confirmed
        ) else {
            savedNote = String(localized: "Couldn't find that amount in the message — check it matches exactly.")
            return
        }
        guard store.add(template) else { return }
        removeDriftMatching(trimmed)   // this drifted format is now taught — clear it from the fix-it list
        savedNote = String(localized: "Saved. This format will now parse on its own.")
        analyze()   // re-run so the result reflects the new custom template
    }

    private func seedTeachForm() {
        guard let r = preview?.result else { return }
        correctAmount = r.amount.value?.decimalString ?? ""
        correctBalance = r.balance.value?.decimalString ?? ""
        correctDirection = r.direction.value ?? .debit
    }
}

struct ParseTestDriveView: View {
    @ObservedObject private var store: CustomTemplateStore
    @StateObject private var model: TestDriveViewModel
    /// EASE-020: dismissible one-time tip (shared dismissal via UserDefaults).
    @ObservedObject private var seenTips = SeenTipsStore.shared

    init(store: CustomTemplateStore) {
        self.store = store
        _model = StateObject(wrappedValue: TestDriveViewModel(store: store))
    }

    var body: some View {
        Form {
            ContextualTipView(tip: ContextualTips.testParser, store: seenTips)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            Section {
                // A11Y: unlike `TextField`, `TextEditor` has no title parameter and gets no default
                // accessibility label -- VoiceOver would announce nothing about what this box is for.
                TextEditor(text: $model.input)
                    .frame(minHeight: 90)
                    .font(.callout.monospaced())
                    .accessibilityLabel(String(localized: "parseTestDrive.input.a11y.label", defaultValue: "Bank message to test", comment: "Accessibility label for the pasted-message text editor in the parser test drive"))
                TextField("Sender (optional, e.g. BankMuscat)", text: $model.sender)
                    .textInputAutocapitalization(.never)
                Button("Analyze") { model.analyze() }
                    .disabled(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("Paste a bank message")
            } footer: {
                Text("Nothing here is saved to your transactions — this is just to test the parser.")
            }

            if let preview = model.preview {
                Section("What the parser found") {
                    LabeledContent("Recognised by", value: layerLabel(preview))
                    ForEach(preview.fields) { field in
                        LabeledContent(field.label, value: field.value ?? "—")
                            .foregroundStyle(field.isFound ? ThemeTokens.textPrimary : ThemeTokens.textSecondary)
                    }
                }

                Section {
                    Button {
                        Task { await model.askAI() }
                    } label: {
                        HStack {
                            Label("Not right? Ask AI to extract it", systemImage: "sparkles")
                            if model.aiBusy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(model.aiBusy)

                    DisclosureGroup("Teach a template for this format", isExpanded: $model.showTeach) {
                        Picker("Direction", selection: $model.correctDirection) {
                            Text("Debit").tag(TransactionDirection.debit)
                            Text("Credit").tag(TransactionDirection.credit)
                        }
                        TextField("Amount (exactly as in the message)", text: $model.correctAmount)
                            .keyboardType(.decimalPad)
                            .numericFieldAlignment()
                        TextField("Balance (optional)", text: $model.correctBalance)
                            .keyboardType(.decimalPad)
                            .numericFieldAlignment()
                        Button("Save template for this format") { model.teach() }
                            .disabled(model.correctAmount.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } footer: {
                    if let note = model.aiNote { Text(note).foregroundStyle(ThemeTokens.semanticCredit) }
                    if let saved = model.savedNote { Text(saved).foregroundStyle(ThemeTokens.semanticCredit) }
                }
            }

            if !model.driftMessages.isEmpty {
                Section {
                    ForEach(model.driftMessages) { message in
                        Button {
                            model.loadDrift(message)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(message.displayName).foregroundStyle(ThemeTokens.textPrimary)
                                Text(message.rawMessage)
                                    .font(ThemeTokens.fontFootnote)
                                    .foregroundStyle(ThemeTokens.textSecondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .onDelete { offsets in offsets.map { model.driftMessages[$0] }.forEach(model.dismissDrift) }
                } header: {
                    Text("Unread messages from your banks")
                } footer: {
                    Text("Messages a bank sent that Ghawazi couldn’t read yet. Tap one to load it, then teach a template so this format parses on its own.")
                }
            }

            if !store.templates.isEmpty {
                Section("Your saved templates") {
                    ForEach(store.templates) { t in
                        LabeledContent(t.name, value: t.senderId ?? String(localized: "any sender"))
                    }
                    .onDelete { offsets in offsets.map { store.templates[$0] }.forEach(store.remove) }
                }
            }
        }
        .navigationTitle("Test the parser")
        .keyboardDismissToolbar()
        .task { model.reloadDrift() }
    }

    private func layerLabel(_ p: ParsePreview) -> String {
        switch p.layer {
        case .custom:    return String(localized: "Your custom template")
        case .template:  return String(localized: "Bank template (\(p.bankId ?? "—"))")
        case .generic:   return String(localized: "Generic bank")
        case .heuristic: return String(localized: "Smart guess — please verify")
        case .none:      return String(localized: "Not recognised")
        }
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

#Preview {
    NavigationStack { ParseTestDriveView(store: CustomTemplateStore()) }
}
