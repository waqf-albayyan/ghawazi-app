// Advanced (#113): per-bank field-mapping presets — author a named capture map per bank and test it.
import SwiftUI

struct FieldMappingPresetsView: View {
    @ObservedObject var store: FieldMappingPresetStore
    /// History corpus for the inline sandbox (#114 reuse).
    let repository: any TransactionRepository

    @State private var readFailed = false
    @State private var draft = FieldMappingPreset(name: "", amountPattern: "")
    @State private var sample = ""
    @State private var previewResult: ParseResult?
    @State private var didPreview = false
    @State private var errorMessage: String?
    @State private var savedNote: String?

    var body: some View {
        Form {
            Section {
                TextField("Preset name", text: $draft.name)
                TextField("Bank or sender (optional)", text: senderBinding)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Preset")
            } footer: {
                Text("Name the mapping for one bank. A sender limits it to that bank; leave blank to match by content.")
            }

            Section {
                patternField("Amount text to capture (required)", text: $draft.amountPattern)
                patternField("Balance text to capture", text: optionalBinding(\.balancePattern))
                patternField("Date text to capture", text: optionalBinding(\.datePattern))
                TextField("Date formats (comma-separated)", text: dateFormatsBinding)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("What to capture")
            } footer: {
                Text("Each line picks out one piece of the message. Date formats like d/M/yyyy tell the app how to read the date.")
            }

            Section("Direction") {
                TextField("Debit keyword", text: optionalBinding(\.debitKeyword))
                TextField("Credit keyword", text: optionalBinding(\.creditKeyword))
                Picker("Default direction", selection: $draft.defaultDirection) {
                    Text("Debit").tag(TransactionDirection.debit)
                    Text("Credit").tag(TransactionDirection.credit)
                }
                .pickerStyle(.segmented)
            }

            Section {
                // A11Y: unlike `TextField`, `TextEditor` has no title parameter and gets no default
                // accessibility label from its surroundings -- VoiceOver announces nothing about what
                // this box is for. State it explicitly.
                TextEditor(text: $sample)
                    .frame(minHeight: 80)
                    .font(.callout.monospaced())
                    .accessibilityLabel(String(localized: "fieldMapping.sample.a11y.label", defaultValue: "Sample message text", comment: "Accessibility label for the sample-message text editor used to test a field-mapping preset"))
                Button("Test on this message") { runPreview() }
                    .disabled(sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.isValid)
                NavigationLink("Test against my history") {
                    RegexSandboxView(template: draft.makeTemplate(),
                                     senderId: draft.senderId,
                                     repository: repository)
                }
                .disabled(!draft.isValid)

                if didPreview {
                    if let result = previewResult {
                        LabeledContent("Direction", value: result.direction.value.map { $0 == .debit ? String(localized: "Debit") : String(localized: "Credit") } ?? "—")
                        LabeledContent("Amount", value: result.amount.value?.formatted() ?? "—")
                        LabeledContent("Balance", value: result.balance.value?.formatted() ?? "—")
                    } else {
                        Text("This preset didn't match the message.")
                            .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.warningText)
                    }
                }
            } header: {
                Text("Test")
            } footer: {
                if let errorMessage { Text(errorMessage).foregroundStyle(ThemeTokens.warningText) }
            }

            Section {
                Button("Save preset") { save() }.disabled(!draft.isValid)
                if let savedNote { Text(savedNote).font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.semanticCredit) }
            }

            if readFailed {
                LedgerReadFailure { readFailed = !store.retryLoad() }
            } else if !store.presets.isEmpty {
                Section("Your presets") {
                    ForEach(store.presets) { preset in
                        LabeledContent(preset.name, value: preset.senderId ?? String(localized: "any sender"))
                    }
                    .onDelete { offsets in offsets.map { store.presets[$0] }.forEach(store.remove) }
                }
            }
        }
        .onAppear { readFailed = !store.retryLoad() }
        .navigationTitle("Field-mapping presets")
    }

    // MARK: - Bindings for the optional draft fields

    private var senderBinding: Binding<String> { optionalBinding(\.senderId) }

    private var dateFormatsBinding: Binding<String> {
        Binding(
            get: { (draft.dateFormats ?? []).joined(separator: ", ") },
            set: { draft.dateFormats = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        )
    }

    private func optionalBinding(_ keyPath: WritableKeyPath<FieldMappingPreset, String?>) -> Binding<String> {
        Binding(
            get: { draft[keyPath: keyPath] ?? "" },
            set: { draft[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
        )
    }

    private func patternField(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())
    }

    private func runPreview() {
        errorMessage = nil; savedNote = nil
        if let error = draft.validate() {
            errorMessage = Self.message(for: error); didPreview = false; return
        }
        previewResult = draft.testExtract(on: sample.trimmingCharacters(in: .whitespacesAndNewlines))
        didPreview = true
    }

    private func save() {
        if let error = draft.validate() { errorMessage = Self.message(for: error); return }
        errorMessage = nil
        savedNote = nil
        readFailed = !store.add(draft)
        guard !readFailed else { return }
        savedNote = String(localized: "Preset saved. This bank's format will now parse on its own.")
        draft = FieldMappingPreset(name: "", amountPattern: "")
    }

    private static func message(for error: FieldMappingPreset.PresetError) -> String {
        switch error {
        case .emptyAmountPattern:      return String(localized: "Add an amount pattern (with a capture group).")
        case .invalidRegex(let field): return String(localized: "The \(field) pattern isn't a valid regular expression.")
        }
    }
}

#Preview {
    NavigationStack {
        FieldMappingPresetsView(store: FieldMappingPresetStore(),
                                repository: AppEnvironment.preview().repository)
    }
}
