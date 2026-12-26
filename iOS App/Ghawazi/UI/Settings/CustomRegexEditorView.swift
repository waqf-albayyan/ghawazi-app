// Advanced-mode custom regex editor: author, live-test, and save a `CustomTemplate` by hand (v0.13.6).
//
// PROJECT_DESCRIPTION lists "custom regex" as an advanced-mode unlock. The parse test-drive (v0.7.9) lets
// a user *teach* a template from one confirmed example; this screen is the power-user counterpart — type
// the regex patterns directly, test them against a pasted message, and save. It reuses the exact same
// `CustomTemplate` extraction the engine runs, so what the editor previews is what ingestion will produce.
// Gated behind `FeatureFlags.advancedMode` at the call site.
import SwiftUI

/// SwiftUI-free form state, so the validate/build/test logic is pure and unit-testable (and reusable on
/// Android later). The view owns one as `@State`.
struct CustomRegexDraft {
    var name: String = ""
    var senderId: String = ""
    var amountPattern: String = ""
    var balancePattern: String = ""
    var datePattern: String = ""
    /// Comma-separated `DateFormatter` patterns to try on the date capture (e.g. "d/M/yyyy, d/M/yy").
    var dateFormatsText: String = ""
    var debitKeyword: String = ""
    var creditKeyword: String = ""
    /// Fallback direction used only when no keyword (and no in-message signal) resolves it.
    var defaultDirection: TransactionDirection = .debit

    enum DraftError: Error, Equatable {
        case emptyAmountPattern
        case invalidRegex(field: String)

        var userMessage: String {
            switch self {
            case .emptyAmountPattern:      return String(localized: "Add an amount pattern (with a capture group).")
            case .invalidRegex(let field): return String(localized: "The \(field) pattern isn't a valid regular expression.")
            }
        }
    }

    /// The date formats split from `dateFormatsText`, trimmed and de-blanked.
    var dateFormats: [String] {
        dateFormatsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// First validation problem, or `nil` when the draft is buildable: amount is required and every
    /// supplied pattern must compile.
    func validate() -> DraftError? {
        let amount = amountPattern.trimmingCharacters(in: .whitespaces)
        guard !amount.isEmpty else { return .emptyAmountPattern }
        for (field, pattern) in [("amount", amount), ("balance", balancePattern), ("date", datePattern)] {
            let trimmed = pattern.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if (try? NSRegularExpression(pattern: trimmed)) == nil { return .invalidRegex(field: field) }
        }
        return nil
    }

    var isValid: Bool { validate() == nil }

    /// Build the `CustomTemplate`, or report the first problem. Empty optional fields become `nil`.
    func makeTemplate() -> Result<CustomTemplate, DraftError> {
        if let error = validate() { return .failure(error) }
        let formats = dateFormats
        let template = CustomTemplate(
            name: name.trimmedNonEmpty ?? String(localized: "Custom template"),
            senderId: senderId.trimmedNonEmpty,
            amountPattern: amountPattern.trimmingCharacters(in: .whitespaces),
            balancePattern: balancePattern.trimmedNonEmpty,
            datePattern: datePattern.trimmedNonEmpty,
            dateFormats: formats.isEmpty ? nil : formats,
            debitKeyword: debitKeyword.trimmedNonEmpty,
            creditKeyword: creditKeyword.trimmedNonEmpty,
            // Always carry a fallback direction so a message with no keyword still resolves; the in-message
            // signal and any keyword still take precedence inside CustomTemplate.extract.
            defaultDirection: defaultDirection
        )
        return .success(template)
    }

    /// Run the built template against `sample` to preview what it would extract — the live "test" panel.
    func testExtract(on sample: String) -> ParseResult? {
        guard case .success(let template) = makeTemplate() else { return nil }
        return template.extract(rawMessage: sample, senderId: senderId.trimmedNonEmpty, source: .manual)
    }
}

struct CustomRegexEditorView: View {
    @ObservedObject var store: CustomTemplateStore

    @State private var draft = CustomRegexDraft()
    @State private var sample = ""
    @State private var previewResult: ParseResult?
    @State private var didPreview = false
    @State private var errorMessage: String?
    @State private var savedNote: String?

    var body: some View {
        Form {
            Section {
                TextField("Name (optional)", text: $draft.name)
                TextField("Sender (optional, e.g. BankMuscat)", text: $draft.senderId)
                    .textInputAutocapitalization(.never)
            } header: {
                Text("Template")
            } footer: {
                Text("A sender limits this template to that bank's messages. Leave it blank to match by content.")
            }

            Section {
                patternField("Amount pattern", text: $draft.amountPattern, required: true)
                patternField("Balance pattern", text: $draft.balancePattern)
                patternField("Date pattern", text: $draft.datePattern)
                TextField("Date formats (comma-separated)", text: $draft.dateFormatsText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Patterns")
            } footer: {
                Text("Each pattern needs one capture group — e.g. used for\\D{0,10}?([\\d,]+\\.\\d{1,3}). Date formats like d/M/yyyy parse the date capture.")
            }

            Section {
                TextField("Debit keyword (optional)", text: $draft.debitKeyword)
                TextField("Credit keyword (optional)", text: $draft.creditKeyword)
                Picker("Default direction", selection: $draft.defaultDirection) {
                    Text("Debit").tag(TransactionDirection.debit)
                    Text("Credit").tag(TransactionDirection.credit)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Direction")
            } footer: {
                Text("A keyword (e.g. “debited”) sets the direction when present; otherwise the default is used.")
            }

            Section {
                // A11Y: unlike `TextField`, `TextEditor` has no title parameter and gets no default
                // accessibility label -- VoiceOver would announce nothing about what this box is for.
                TextEditor(text: $sample)
                    .frame(minHeight: 80)
                    .font(.callout.monospaced())
                    // Shared key with FieldMappingPresetsView's identical sample-message text editor.
                    .accessibilityLabel(String(localized: "fieldMapping.sample.a11y.label", defaultValue: "Sample message text", comment: "Accessibility label for the sample-message text editor used to test a custom regex template"))
                Button("Test on this message") { runPreview() }
                    .disabled(sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draft.isValid)

                if didPreview {
                    if let result = previewResult {
                        LabeledContent("Direction", value: result.direction.value.map { $0 == .debit ? String(localized: "Debit") : String(localized: "Credit") } ?? "—")
                        LabeledContent("Amount", value: result.amount.value?.formatted() ?? "—")
                        LabeledContent("Date", value: result.date.value.map(Self.dateString) ?? "—")
                        LabeledContent("Balance", value: result.balance.value?.formatted() ?? "—")
                    } else {
                        Text("This template didn't match the message.")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
            } header: {
                Text("Test")
            } footer: {
                if let errorMessage { Text(errorMessage).foregroundStyle(ThemeTokens.warningText) }
            }

            Section {
                Button("Save template") { save() }
                    .disabled(!draft.isValid)
                if let savedNote {
                    Text(savedNote).font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.semanticCredit)
                }
            }

            if !store.templates.isEmpty {
                Section("Your templates") {
                    ForEach(store.templates) { template in
                        LabeledContent(template.name, value: template.senderId ?? String(localized: "any sender"))
                    }
                    .onDelete { offsets in offsets.map { store.templates[$0] }.forEach(store.remove) }
                }
            }
        }
        .navigationTitle("Custom regex")
    }

    private func patternField(_ title: String, text: Binding<String>, required: Bool = false) -> some View {
        TextField(required ? "\(title) (required)" : title, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())
    }

    private func runPreview() {
        errorMessage = nil; savedNote = nil
        if let error = draft.validate() { errorMessage = error.userMessage; didPreview = false; return }
        previewResult = draft.testExtract(on: sample.trimmingCharacters(in: .whitespacesAndNewlines))
        didPreview = true
    }

    private func save() {
        switch draft.makeTemplate() {
        case .failure(let error):
            errorMessage = error.userMessage
        case .success(let template):
            errorMessage = nil
            guard store.add(template) else { return }
            savedNote = String(localized: "Saved. This format will now parse on its own.")
        }
    }

    nonisolated(unsafe) private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Muscat")
        f.dateFormat = "dd/MM/yyyy HH:mm"
        return f
    }()

    static func dateString(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

#Preview {
    NavigationStack { CustomRegexEditorView(store: CustomTemplateStore()) }
}
