// Tasks 71/72/76 — the "import from another app" migration wizard.
//
// A thin shell over the pure importers (`CSVImporter` for CSV, `OFXQIFImporter` for OFX/QIF). The view
// only collects input (a picked file) and routes into the SHARED `ImportPreviewView` review/confirm
// surface; all parsing, validation, and dedupe live in the importers. On a successful commit it shows
// the migration summary (Task 76) and marks the onboarding "history imported" step done.
//
// Offline-first and deterministic: no network, no AI. Brand-flat UI.
import SwiftUI
import UniformTypeIdentifiers

struct ImportFromOtherAppView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var onboarding: OnboardingState
    @Environment(\.dismiss) private var dismiss

    /// Accounts the import can target (the user picks which account the rows post to).
    let accounts: [Account]

    @State private var selectedAccountId: UUID?
    @State private var isFileImporterPresented = false
    @State private var preview: CSVImportPreview?
    @State private var previewOrigin: MigrationSummary.Origin = .csv
    @State private var showingPreview = false
    @State private var summary: MigrationSummary?
    @State private var errorMessage: String?
    @State private var isBusy = false
    /// JI-15: when the CSV importer can't auto-detect a required column (a foreign-app export whose
    /// headers Ghawazi doesn't recognize), fall back to the manual column-mapping sheet instead of just
    /// showing an error — mirrors the affordance the now-archived `CSVImportView` offered.
    @State private var showingColumnMapping = false
    @State private var mappingCSVText: String = ""
    @State private var mappingAccount: Account?
    @State private var mappingLayout: CSVColumnLayout?

    init(accounts: [Account], preselectedAccountId: UUID? = nil) {
        self.accounts = accounts
        _selectedAccountId = State(initialValue: preselectedAccountId ?? accounts.first?.id)
    }

    private var selectedAccount: Account? { accounts.first { $0.id == selectedAccountId } }

    var body: some View {
        NavigationStack {
            Group {
                if accounts.isEmpty {
                    ContentUnavailableView(
                        "import.wizard.noAccounts.title",
                        systemImage: "creditcard",
                        description: Text("import.wizard.noAccounts.message")
                    )
                } else if let summary {
                    MigrationSummaryView(summary: summary, onDone: { dismiss() })
                } else {
                    form
                }
            }
            .navigationTitle("import.wizard.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("import.wizard.cancel") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: allowedTypes,
                onCompletion: handleFile
            )
            .navigationDestination(isPresented: $showingPreview) {
                if let preview {
                    ImportPreviewView(
                        preview: ImportPreview(csv: preview, sourceName: previewOrigin.rawValue.uppercased()),
                        confirm: { try await commit(preview) },
                        cancel: { showingPreview = false }
                    )
                }
            }
            // JI-15: manual column-mapping fallback for a CSV whose columns couldn't be auto-detected.
            // Push the preview only after the sheet fully dismisses (mirrors the ease-19 fix in the
            // now-archived `CSVImportView`), so the navigationDestination push doesn't race the dismissal.
            .sheet(isPresented: $showingColumnMapping, onDismiss: {
                if preview != nil { showingPreview = true }
            }) {
                if let mappingAccount, let mappingLayout {
                    CSVColumnMappingView(
                        csvText: mappingCSVText, account: mappingAccount, importer: CSVImporter(), layout: mappingLayout,
                        onConfirm: { built in
                            preview = built
                            previewOrigin = .csv
                        }
                    )
                }
            }
        }
        .tint(ThemeTokens.brand)
    }

    /// CSV, OFX, QIF and a generic data fallback (some exports lack a registered UTI).
    private var allowedTypes: [UTType] {
        [.commaSeparatedText, .plainText, .json, .data]
    }

    @ViewBuilder
    private var form: some View {
        Form {
            Section("import.wizard.account.section") {
                Picker("import.wizard.account.label", selection: $selectedAccountId) {
                    ForEach(accounts) { account in
                        Text(account.name).tag(Optional(account.id))
                    }
                }
            }

            Section {
                Button {
                    isFileImporterPresented = true
                } label: {
                    HStack(spacing: ThemeTokens.spaceSM) {
                        MuscatIcon(systemName: "doc.badge.arrow.up", tone: .sky)
                            .accessibilityHidden(true)
                        Text("import.wizard.pickFile")
                            .font(ThemeTokens.fontBodyMedium)
                    }
                    .frame(minHeight: 44)
                }
                .disabled(selectedAccount == nil || isBusy)
            } header: {
                Text("import.wizard.file.section")
            } footer: {
                Text("import.wizard.file.footer")
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(ThemeTokens.warningText)
                        .font(ThemeTokens.fontFootnote)
                }
            }
        }
    }

    // MARK: - File handling

    private func handleFile(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let url):
            buildPreview(from: url)
        }
    }

    /// JI-14: thrown when the existing-transactions fetch fails, so `buildPreview` stops instead of
    /// silently deduping against an empty baseline — which would re-import every row of a file already
    /// imported once.
    private struct ExistingTransactionsUnavailable: LocalizedError {
        var errorDescription: String? {
            String(
                localized: "import.wizard.existingFetchFailed",
                defaultValue: "Couldn't check your existing transactions, so this import was stopped to avoid creating duplicates. Please try again."
            )
        }
    }

    private func buildPreview(from url: URL) {
        guard let account = selectedAccount else { return }
        errorMessage = nil
        isBusy = true
        // JI-19: annotate the Task @MainActor (matching AttachmentIntakeView's pattern) — this view's
        // methods are not implicitly MainActor-isolated, so a plain `Task { }` mutating `@State` here ran
        // off the main actor, an intermittent-lost-update hazard.
        Task { @MainActor in
            defer { isBusy = false }
            // JI-15: captured as soon as it's decoded so the `catch` below (a sibling scope to `do`) can
            // still reach it when routing a `.missingColumns` failure to the manual-mapping sheet.
            var decodedCSVText: String?
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                // SEC-201: reject oversized files before reading them into memory.
                guard ImportSizeGuard.isWithinLimit(url) else {
                    throw CocoaError(.fileReadTooLarge)
                }
                let data = try Data(contentsOf: url)
                // JI-14 (bug-22): try strict UTF-8 first, then the SAME multi-encoding fallback the
                // now-archived `CSVImportView` used (UTF-16, Windows-1256 Arabic, Windows-1252, ISO
                // Latin-1). A Gulf bank export is frequently NOT UTF-8; `String(decoding:as: UTF8.self)`
                // never fails — it silently replaces every invalid byte with U+FFFD — so Arabic
                // merchant/description text was garbled instead of read via the right encoding.
                guard let text = String(data: data, encoding: .utf8) ?? Self.decodeCSV(data) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                decodedCSVText = text
                // JI-14: a failed existing-transactions fetch must not silently fall back to an EMPTY
                // dedupe baseline (the prior `(try? …) ?? []`) — that re-imports every row of a file
                // already imported once. Stop the import instead of proceeding as if nothing existed.
                guard let existing = try? await env.repository.fetchAll() else {
                    throw ExistingTransactionsUnavailable()
                }

                if let format = StatementFormat.detect(in: text) {
                    let importer = OFXQIFImporter()
                    let parsed = try await importer.makePreviewOffMain(
                        text: text, format: format, account: account, existing: existing
                    )
                    previewOrigin = format == .ofx ? .ofx : .qif
                    preview = parsed
                } else {
                    // No OFX/QIF signature → treat it as CSV (the wizard also accepts CSV exports).
                    let importer = CSVImporter()
                    let parsed = try await importer.makePreviewOffMain(
                        csvText: text, account: account, existing: existing
                    )
                    previewOrigin = .csv
                    preview = parsed
                }
                showingPreview = true
            } catch let importError as CSVImporter.ImportError {
                switch importError {
                case .missingColumns:
                    // JI-15: instead of a dead-end error, let the user point Ghawazi at the right columns.
                    if let csvText = decodedCSVText, let layout = try? CSVImporter().detectLayout(csvText: csvText) {
                        mappingCSVText = csvText
                        mappingAccount = account
                        mappingLayout = layout
                        showingColumnMapping = true
                    } else {
                        errorMessage = String(localized: "Couldn't read this CSV.")
                    }
                case .emptyFile:
                    errorMessage = String(localized: "This file has no rows.")
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// JI-14 (bug-22): decode CSV/OFX/QIF bytes that aren't valid UTF-8, trying encodings common in Gulf
    /// bank exports (UTF-16 with/without BOM, Windows-1256 Arabic, Windows-1252, ISO Latin-1) in order
    /// before giving up. Originally copied from the now-archived `CSVImportView.decodeCSV` (JI-15).
    private static func decodeCSV(_ data: Data) -> String? {
        let windowsArabic = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsArabic.rawValue)))
        let encodings: [String.Encoding] = [.utf16, windowsArabic, .windowsCP1252, .isoLatin1]
        for encoding in encodings {
            if let decoded = String(data: data, encoding: encoding), !decoded.isEmpty {
                return decoded
            }
        }
        return nil
    }

    // MARK: - Commit + summary (Task 76)

    private func commit(_ preview: CSVImportPreview) async throws {
        // Both importers share the same commit path via `CSVImporter` (the persisted set is identical:
        // exactly the rows the preview marked `.valid`).
        let result = try await CSVImporter().commit(preview, into: env.repository)
        let built = MigrationSummary.from(preview: preview, summary: result, origin: previewOrigin)
        onboarding.markHistoryImported()
        await MainActor.run {
            showingPreview = false
            summary = built
        }
        // Refresh the widget snapshot so the home/widget totals reflect the migrated history.
        await env.refreshWidgetSnapshot()
    }
}

// MARK: - NF-033 — Attachment-aware intake entry point

extension ImportFromOtherAppView {
    /// NF-033: the unified, attachment-aware intake surface that decides — by `UTType` — whether a picked
    /// file/photo is a deterministic structured import (CSV/OFX/QIF — free, routes back here), a bank
    /// statement PDF (Premium, ON-DEVICE), or a receipt image (Premium, ON-DEVICE). Callers that want the
    /// "drop a file or photo" dispatcher present THIS instead of the wizard directly; the wizard remains the
    /// free structured-import leg the dispatcher hands off to. Additive — the existing initializers and the
    /// callers that present `ImportFromOtherAppView` directly are unchanged.
    ///
    /// Both scan legs run entirely on-device (Apple Vision + PDFKit — see `OnDeviceOCR`), with the money
    /// interpretation done by the deterministic `ReceiptTextParser`/`StatementTextParser`. This doc used to
    /// say "Premium + server" / "Premium + server/AI" from when the plan was a server visual-LLM pipeline;
    /// nothing here sends a receipt or a statement off the device, and the trust copy must not imply it.
    static func intakeDispatcher(accounts: [Account],
                                 preselectedAccountId: UUID? = nil) -> AttachmentIntakeView {
        AttachmentIntakeView(accounts: accounts, preselectedAccountId: preselectedAccountId)
    }
}

// MARK: - Task 76 — Migration summary screen

/// The final screen of the migration wizard: a calm confirmation of what landed, with the per-currency
/// net effect. Reads only the pure `MigrationSummary` value; brand-flat, no gradients.
struct MigrationSummaryView: View {
    let summary: MigrationSummary
    let onDone: () -> Void

    var body: some View {
        ScrollView {
            summaryContent
                .padding(ThemeTokens.spaceLG)
        }
        .background(ThemeTokens.backgroundPrimary.ignoresSafeArea())
    }

    private var summaryContent: some View {
        VStack(spacing: ThemeTokens.spaceLG) {
            OnboardingEmblem(systemName: summary.importedNothing ? "tray" : "checkmark.seal.fill",
                             tone: summary.importedNothing ? .neutral : .mint)

            // Spelled as an explicit LocalizedStringKey: a ternary of two string literals types as
            // `String`, which selects Text's NON-localizing initializer and prints the key verbatim.
            Text(summary.importedNothing
                 ? LocalizedStringKey("import.summary.nothing.title")
                 : LocalizedStringKey("import.summary.title"))
                .font(ThemeTokens.fontTitle2)
                .foregroundStyle(ThemeTokens.textPrimary)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: ThemeTokens.spaceSM) {
                summaryRow(labelKey: "import.summary.imported", value: "\(summary.imported)")
                if summary.skippedDuplicates > 0 {
                    summaryRow(labelKey: "import.summary.duplicates", value: "\(summary.skippedDuplicates)")
                }
                if summary.invalid > 0 {
                    summaryRow(labelKey: "import.summary.invalid", value: "\(summary.invalid)")
                }
            }
            .padding(ThemeTokens.spaceMD)
            .frame(maxWidth: .infinity)
            .muscatCard()

            if !summary.netByCurrency.isEmpty {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    Text("import.summary.net.section")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                    ForEach(summary.netByCurrency.keys.sorted(), id: \.self) { code in
                        // Skip currencies whose net is exactly zero (equal debits/credits): a zero
                        // net isn't worth a colored row and coloring it as a "credit" is misleading.
                        if let money = summary.netByCurrency[code], !money.isZero {
                            HStack {
                                Text(code).foregroundStyle(ThemeTokens.textSecondary)
                                Spacer()
                                Text(money.displayString(showCode: false))
                                    .foregroundStyle(money.isNegative ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit)
                                    .monospacedDigit()
                            }
                            .font(ThemeTokens.fontSubheadline)
                        }
                    }
                }
                .padding(ThemeTokens.spaceMD)
                .frame(maxWidth: .infinity)
                .muscatCard()
            }

            Button(action: onDone) {
                Text("import.summary.done").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(ThemeTokens.brand)
        }
    }

    private func summaryRow(labelKey: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(labelKey).foregroundStyle(ThemeTokens.textSecondary)
            Spacer()
            Text(value).foregroundStyle(ThemeTokens.textPrimary).monospacedDigit()
        }
        .font(ThemeTokens.fontBody)
    }
}
