// NF-018 — in-app "paste a message" capture that writes a REAL transaction.
//
// The parse test-drive (`ParseTestDriveView`) and the guided first-parse (`GuidedFirstParse`) only
// ever *demonstrate* what the parser found — they are dry-run and never touch the store. This screen
// is the missing manual-capture surface: it runs the user's pasted bank message through the SAME
// deterministic templates as the live ingestion pipeline and, on a good parse, **actually stores** the
// transaction via `IngestionService` — inheriting its dedupe, balance reconcile, and review routing.
//
// Free, offline, and ungated by design (NF-018): auto-input (Shortcuts/Share forwarding) is the
// Premium feature; a *manual* paste an offline free user types by hand must always work. Nothing here
// makes a network or AI call — the injected service is the regex-only `IngestionService`.
import SwiftUI

/// Manual paste-to-capture. The user pastes one bank message, optionally previews what the
/// deterministic parser found (dry-run, identical to the live templates), then taps Save — which
/// ingests it through `IngestionService.ingest(rawMessage:source:.manual)` exactly as the Shortcuts
/// path would, so it dedupes against the same ledger, reconciles against the same running balance, and
/// routes a low-confidence parse to the same review queue.
///
/// `ingest` is injected (defaulting to the process-lifetime `IngestionComposition.shared`) so tests and
/// previews can supply a fake without standing up the real store. The default keeps this a thin shell:
/// all parsing/dedupe/storage stays in the service — no intake logic is duplicated here.
struct PasteMessageView: View {

    /// The capture closure. Takes the raw pasted text and returns the service's `Outcome` so the view
    /// can surface stored / duplicate / unrecognized distinctly. Defaults to the shared live service
    /// with `source: .manual` — a manual paste is never the (Premium-gated) automated `.shortcutsSMS`.
    typealias Capture = @Sendable (_ rawMessage: String) async throws -> IngestionService.Outcome

    private let capture: Capture
    private let onCaptured: (() -> Void)?

    @State private var input = ""
    @FocusState private var editingMessage: Bool
    @State private var preview: GuidedParseOutcome?
    @State private var result: CaptureResult?
    @State private var isBusy = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    /// Default to the live, shared service (same instance the Shortcuts path writes through), forcing
    /// `source: .manual`. Callers/tests may inject any capture closure (e.g. against an in-memory store).
    init(
        onCaptured: (() -> Void)? = nil,
        capture: @escaping Capture = { try await IngestionComposition.shared.ingest(rawMessage: $0, source: .manual) }
    ) {
        self.capture = capture
        self.onCaptured = onCaptured
    }

    /// E-13a: the same upper bound `ForwardMessageIntent.maxMessageLength` enforces on a forwarded SMS
    /// body — a real bank message (or an email forward wrapping one) is at most a few hundred characters;
    /// pasting something vastly larger is almost certainly not a single bank message.
    static let maxInputLength = 16_384

    private var trimmedInput: String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// E-13a: whether the current input exceeds the length cap — blocks Preview/Save and shows an inline
    /// message instead of letting a giant paste run through de-chrome/parsing.
    private var isTooLong: Bool { trimmedInput.count > Self.maxInputLength }

    private var canSubmit: Bool { !trimmedInput.isEmpty && !isTooLong && !isBusy }

    var body: some View {
        NavigationStack {
            Form {
                inputSection
                if isTooLong { tooLongSection }
                if let preview { previewSection(preview) }
                if let result { resultSection(result) }
                if let errorMessage { errorSection(errorMessage) }
            }
            .navigationTitle("Paste a message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(isBusy)
                }
            }
            .safeAreaInset(edge: .bottom) { saveBar }
        }
    }

    // MARK: - Sections

    private var inputSection: some View {
        Section {
            // Clear transient feedback only for a user edit. Clearing a stored message
            // programmatically must leave its review or success confirmation visible.
            TextEditor(text: Binding(get: { input }, set: { value in
                guard !isBusy, input != value else { return }
                input = value
                resetForNewInput()
            }))
                .frame(minHeight: 110)
                .font(ThemeTokens.fontBody)
                .accessibilityLabel(Text("Bank message"))
                .focused($editingMessage)
                .disabled(isBusy)
        } header: {
            Text("Bank message")
        } footer: {
            // Sets the free/offline expectation up front (NF-018 promise).
            Text("Paste a transaction alert exactly as your bank sent it. Works offline, no shortcut needed — Ghawazi reads it with the same parser as automatic input.")
        }
    }

    /// Deterministic dry-run of what *will* be captured, shown before committing so a low-confidence or
    /// wrong parse is reviewable up front (PROJECT_DESCRIPTION: low-confidence outputs must be reviewable).
    /// Uses `GuidedFirstParse` — the same template list the real ingestion path runs.
    @ViewBuilder
    private func previewSection(_ preview: GuidedParseOutcome) -> some View {
        switch preview {
        case .parsed(let fields):
            Section("What Ghawazi found") {
                ForEach(fields, id: \.label) { field in
                    LabeledContent(field.label, value: field.value)
                }
            }
        case .unrecognized:
            Section {
                Label(
                    String(localized: "Ghawazi couldn’t read this as a transaction. You can still save it and fix the details, or add it manually instead."),
                    systemImage: "questionmark.circle"
                )
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
    }

    private func resultSection(_ result: CaptureResult) -> some View {
        Section {
            PlanningValueRow(icon: MuscatIcon(systemName: result.symbol, tone: result.tone)) {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(result.title)
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(ThemeTokens.textPrimary)
                    if let status = result.status { StatusPill(status: status) }
                    Text(result.detail)
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            } value: {
                if let amount = result.amount { amount }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func errorSection(_ message: String) -> some View {
        Section {
            Text(message)
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.warningText)
        }
    }

    /// E-13a: shown instead of letting an over-long paste reach de-chrome/parsing.
    private var tooLongSection: some View {
        Section {
            Text(String(localized: "paste.tooLong", defaultValue: "That text is too long to be a bank message. Paste one message at a time."))
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.warningText)
        }
    }

    private var saveBar: some View {
        VStack(spacing: ThemeTokens.spaceSM) {
            if preview == nil {
                Button(action: runPreview) {
                    Text("Preview").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!canSubmit)
            }
            Button(action: runCapture) {
                HStack {
                    Text("Save transaction").frame(maxWidth: .infinity)
                    if isBusy { ProgressView() }
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canSubmit)
        }
        .padding(ThemeTokens.spaceMD)
        .background(.bar)
    }

    // MARK: - Actions

    /// Editing the text invalidates any prior preview/result so the user never confirms stale output.
    private func resetForNewInput() {
        preview = nil
        result = nil
        errorMessage = nil
    }

    /// Deterministic, offline dry-run — no store write. Mirrors the live template set via `GuidedFirstParse`.
    private func runPreview() {
        guard !isTooLong else { return }   // E-13a: defensive re-check (see `runCapture`)
        errorMessage = nil
        result = nil
        preview = GuidedFirstParse.parse(trimmedInput)
    }

    /// Commit: run the paste through the real `IngestionService` (same dedupe/store/review as automatic
    /// input), then surface the outcome. The CPU-bound parse and the store write both live in the actor.
    private func runCapture() {
        let raw = trimmedInput
        // E-13a: defensive re-check — `canSubmit` already disables the button, but never store/parse an
        // over-long paste even if this were reached some other way.
        guard !raw.isEmpty, !isTooLong else { return }
        editingMessage = false
        isBusy = true
        errorMessage = nil
        result = nil
        // JI-19: annotate the Task @MainActor (matching AttachmentIntakeView's pattern) — this view's
        // methods are not implicitly MainActor-isolated, so a plain `Task { }` mutating `@State` here ran
        // off the main actor, an intermittent-lost-update hazard.
        Task { @MainActor in
            do {
                let outcome = try await capture(raw)
                result = CaptureResult(outcome)
                if outcome.didStore {
                    input = ""
                    preview = nil
                    onCaptured?()
                }
            } catch {
                errorMessage = String(localized: "Couldn’t save this message. Please try again.")
            }
            isBusy = false
        }
    }
}

// MARK: - Outcome → user-facing result

private extension PasteMessageView {

    /// A localized, theme-tinted rendering of one `IngestionService.Outcome`, so each case reads
    /// differently: stored, stored-but-needs-review, already-have-it (duplicate), or not-a-transaction.
    struct CaptureResult {
        let title: String
        let detail: String
        let symbol: String
        let tone: MuscatTone
        var status: TransactionStatus?
        var amount: TransactionAmountLabel?

        init(_ outcome: IngestionService.Outcome) {
            switch outcome {
            case .stored(let transaction):
                title = String(localized: "Saved.")
                detail = Self.summary(transaction)
                status = transaction.status
                amount = TransactionAmountLabel(transaction)
                symbol = "checkmark.circle.fill"
                tone = .mint
            case .storedForReview(let transaction, _):
                title = String(localized: "Saved — please review.")
                detail = Self.summary(transaction)
                status = transaction.status
                amount = TransactionAmountLabel(transaction)
                symbol = "checkmark.circle.badge.questionmark"
                tone = .honey
            case .duplicate:
                title = String(localized: "Already added.")
                detail = String(localized: "You’ve already captured this transaction — nothing was added.")
                symbol = "doc.on.doc"
                tone = .neutral
            case .unrecognized:
                title = String(localized: "Couldn’t read a transaction.")
                detail = String(localized: "No amount or direction was found. Try adding it manually instead.")
                symbol = "exclamationmark.triangle.fill"
                tone = .honey
            }
        }

        private static func summary(_ transaction: Transaction) -> String {
            var parts: [String] = []
            if let merchant = transaction.merchantName, !merchant.isEmpty { parts.append(merchant) }
            parts.append(DisplayDate.abbreviated(transaction.date, preference: FeatureFlags.persistedCalendar()))
            return parts.joined(separator: " · ")
        }
    }
}

private extension IngestionService.Outcome {
    /// Whether this outcome actually persisted a transaction (so the input can be cleared and the host
    /// notified). Duplicate and unrecognized leave the store untouched.
    var didStore: Bool {
        switch self {
        case .stored, .storedForReview: return true
        case .duplicate, .unrecognized: return false
        }
    }
}

// MARK: - Preview

#Preview("parsed") {
    PasteMessageView(capture: { _ in
        .stored(Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 12_500, currency: .omr),
            direction: .debit,
            date: Date(),
            merchantName: "Lulu Hypermarket"
        ))
    })
}

#Preview("duplicate") {
    PasteMessageView(capture: { _ in .duplicate })
}
