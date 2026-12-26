// Structured files use the importer. On-device scans require review before posting.
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// What kind of intake a picked/dropped attachment maps to. Pure value — testable without any UI.
enum AttachmentIntakeKind: Equatable {
    /// CSV / OFX / QIF / plain-text / JSON — deterministic, free, offline import wizard.
    case structuredImport
    /// A bank statement PDF — on-device (Vision + PDFKit) statement-scan pipeline.
    case statementPDF
    /// A receipt photo / scanned image — on-device (Vision) receipt-scan pipeline.
    case receiptImage
    /// Unrecognised type we can't route.
    case unsupported
}

/// Pure classifier: maps a `UTType` (plus a filename-extension fallback for exports that ship without a
/// registered UTI) to an `AttachmentIntakeKind`. Deterministic — no I/O, no entitlement awareness.
enum AttachmentIntakeClassifier {

    /// Structured/financial-data types the deterministic importer can already handle.
    /// Order matters only for readability; membership is what routes.
    static let structuredTypes: [UTType] = [.commaSeparatedText, .plainText, .json, .tabSeparatedText]

    /// Lower-cased filename extensions that map to the deterministic structured leg even when the system
    /// reports a generic `.data`/`.item` UTI (common for `.ofx`/`.qif` exports without a registered UTI).
    static let structuredExtensions: Set<String> = ["csv", "tsv", "txt", "json", "ofx", "qfx", "qif"]

    static func classify(utType: UTType?, fileExtension: String?) -> AttachmentIntakeKind {
        let ext = fileExtension?.lowercased()

        // 1) Extension wins for the structured leg — exports frequently lack a precise UTI.
        if let ext, structuredExtensions.contains(ext) { return .structuredImport }

        // 2) UTType-driven routing.
        if let t = utType {
            if t.conforms(to: .pdf) { return .statementPDF }
            if t.conforms(to: .image) { return .receiptImage }
            for s in structuredTypes where t.conforms(to: s) { return .structuredImport }
        }

        // 3) Extension fallbacks for the scan routes.
        if let ext {
            if ext == "pdf" { return .statementPDF }
            if ["png", "jpg", "jpeg", "heic", "heif", "tiff", "gif", "webp"].contains(ext) { return .receiptImage }
        }
        return .unsupported
    }

    /// Convenience overload for a picked `URL`.
    static func classify(url: URL) -> AttachmentIntakeKind {
        let type = UTType(filenameExtension: url.pathExtension)
        return classify(utType: type, fileExtension: url.pathExtension)
    }
}

struct AttachmentIntakeView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    /// Accounts the structured-import leg can target (forwarded to `ImportFromOtherAppView`).
    let accounts: [Account]
    /// Optionally pre-select the account the structured importer posts to.
    let preselectedAccountId: UUID?

    @State private var isFileImporterPresented = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickedURL: URL?
    @State private var showStructuredWizard = false
    @State private var receipt: ReceiptPreview?
    @State private var infoMessage: String?
    @State private var errorMessage: String?
    @State private var statementPreview: StatementPreview?
    @State private var showStatementPassword = false
    @State private var statementPassword = ""
    @State private var scan: Task<Void, Never>?
    @State private var scanID: UUID?
    @State private var progress: OnDeviceOCR.Progress?

    init(accounts: [Account], preselectedAccountId: UUID? = nil) {
        self.accounts = accounts
        self.preselectedAccountId = preselectedAccountId
    }

    private var allowedTypes: [UTType] {
        [.commaSeparatedText, .tabSeparatedText, .plainText, .json, .pdf, .image, .data]
    }

    /// Per-leg capability flags (so each on-device scan leg can be dark-launched independently).
    /// Deterministic structured import never consults either.
    private var receiptLegEnabled: Bool { env.featureFlags.receiptScanEnabled }
    private var statementLegEnabled: Bool { env.featureFlags.pdfStatementImportEnabled }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        errorMessage = nil
                        infoMessage = nil
                        isFileImporterPresented = true
                    } label: {
                        Label(String(localized: "intake.pickAttachment"), systemImage: "tray.and.arrow.down")
                    }
                    .disabled(scan != nil)
                } header: {
                    Text(String(localized: "intake.section.header"))
                } footer: {
                    Text(String(localized: "intake.section.footer"))
                }

                Section(String(localized: "intake.routes.header")) {
                    routeRow(icon: "tablecells", titleKey: "intake.route.structured",
                             subtitleKey: "intake.route.structured.detail")
                    routeRow(icon: "doc.text.magnifyingglass", titleKey: "intake.route.statement",
                             subtitleKey: "intake.scan.detail")
                    routeRow(icon: "doc.viewfinder", titleKey: "intake.route.receipt",
                             subtitleKey: "intake.scan.detail")
                }

                if scan != nil {
                    Section {
                        if let progress {
                            ProgressView(value: Double(progress.page - 1), total: Double(progress.total)) {
                                Text(String(format: progress.usingVision
                                            ? String(localized: "intake.scan.vision")
                                            : String(localized: "intake.scan.text"),
                                            progress.page, progress.total))
                            }
                        } else {
                            ProgressView(String(localized: "Scanning on your device…"))
                        }
                        Button(String(localized: "import.wizard.cancel"), role: .cancel) { cancelScan() }
                    }
                }
                if let infoMessage {
                    Section { Text(infoMessage).font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary) }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
            }
            .navigationTitle(String(localized: "intake.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "import.wizard.cancel")) { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: allowedTypes,
                onCompletion: handlePick
            )
            .navigationDestination(isPresented: $showStructuredWizard) {
                ImportFromOtherAppView(accounts: accounts, preselectedAccountId: preselectedAccountId)
            }
            .alert(String(localized: "intake.statement.password.title"), isPresented: $showStatementPassword) {
                SecureField(String(localized: "intake.statement.password.field"), text: $statementPassword)
                Button(String(localized: "import.wizard.cancel"), role: .cancel) { statementPassword = "" }
                Button(String(localized: "intake.statement.password.unlock")) {
                    let password = statementPassword
                    statementPassword = ""
                    if let pickedURL { startScan(pickedURL, statement: true, password: password) }
                }
            } message: {
                Text(String(localized: "intake.statement.password.help"))
            }
            .sheet(item: $statementPreview) { preview in
                StatementImportPreviewView(
                    preview: preview,
                    accounts: accounts.filter {
                        !$0.isArchived && $0.currency == .omr && !$0.isCash &&
                        $0.id != IngestionComposition.unassignedAccountId
                    },
                    preselectedAccountId: preselectedAccountId,
                    repository: env.repository
                )
            }
            .sheet(item: $receipt) { preview in
                ReceiptReview(preview: preview, service: receiptService) {
                    infoMessage = String(localized: "intake.receipt.attached")
                    receipt = nil
                }
            }
            .onDisappear { cancelScan() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    cancelScan()
                    statementPassword = ""
                    showStatementPassword = false
                }
            }
        }
        .tint(ThemeTokens.brand)
    }

    @ViewBuilder
    private func routeRow(icon: String, titleKey: String.LocalizationValue,
                          subtitleKey: String.LocalizationValue) -> some View {
        HStack(alignment: .top, spacing: ThemeTokens.spaceMD) {
            Image(systemName: icon)
                .foregroundStyle(ThemeTokens.brand)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: titleKey))
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text(String(localized: subtitleKey))
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Pick + route

    private func handlePick(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let url):
            route(url: url)
        }
    }

    func route(url: URL) {
        cancelScan()
        pickedURL = url
        errorMessage = nil
        infoMessage = nil
        switch AttachmentIntakeClassifier.classify(url: url) {
        case .structuredImport:
            showStructuredWizard = true
        case .statementPDF:
            startScan(url, statement: true)
        case .receiptImage:
            startScan(url, statement: false)
        case .unsupported:
            errorMessage = String(localized: "intake.unsupported")
        }
    }

    private var receiptService: ReceiptDecisionService {
        ReceiptDecisionService(transactions: env.repository, accounts: env.accountRepository)
    }

    private func cancelScan() {
        scanID = nil
        scan?.cancel()
        scan = nil
        progress = nil
    }

    private func startScan(_ url: URL, statement: Bool, password: String? = nil) {
        guard statement ? statementLegEnabled : receiptLegEnabled else {
            infoMessage = String(localized: "On-device scanning is turned off right now.")
            return
        }
        cancelScan()
        let id = UUID()
        scanID = id
        scan = Task { @MainActor in
            defer {
                if scanID == id {
                    scan = nil
                    scanID = nil
                    progress = nil
                }
            }
            do {
                let data = try await OnDeviceOCR.readAttachment(url)
                if statement {
                    let preview = try await StatementPreview.read(data, password: password) { value in
                        await MainActor.run { if scanID == id { progress = value } }
                    }
                    guard scanID == id, !Task.isCancelled else { return }
                    statementPreview = preview
                } else {
                    let (image, outcome) = try await OnDeviceOCR.receipt(from: data)
                    try Task.checkCancellation()
                    let draft = try await receiptService.prepare(outcome: outcome)
                    guard scanID == id, !Task.isCancelled else { return }
                    receipt = ReceiptPreview(draft: draft, outcome: outcome, image: image)
                }
            } catch {
                guard scanID == id, !Task.isCancelled else { return }
                switch error {
                case OnDeviceOCRError.pdfPasswordRequired:
                    showStatementPassword = true
                case OnDeviceOCRError.limitExceeded:
                    errorMessage = String(localized: "intake.scan.limit")
                case OnDeviceOCRError.unreadablePage(let number):
                    errorMessage = String(format: String(localized: "intake.scan.unreadable"), number)
                case is StatementTableError:
                    errorMessage = String(localized: "intake.statement.unverified")
                default:
                    errorMessage = statement
                        ? String(localized: "We couldn't scan this statement on your device. Try exporting a text-based PDF, or import a CSV instead.")
                        : String(localized: "We couldn't scan this receipt on your device. Try a clearer photo, or add it manually.")
                }
            }
        }
    }
}

private struct ReceiptPreview: Identifiable {
    let draft: ReceiptDecisionService.Draft
    let outcome: ReceiptParseOutcome
    let image: UIImage
    var id: UUID { draft.id }
}

private struct ReceiptReview: View {
    @Environment(\.dismiss) private var dismiss
    let preview: ReceiptPreview
    let service: ReceiptDecisionService
    let saved: () -> Void
    @State private var refreshed: ReceiptDecisionService.Draft?
    @State private var choice: ReceiptDecisionService.Decision?
    @State private var confirming = false
    @State private var saving = false
    @State private var photoOnly = false
    @State private var message: String?
    private var draft: ReceiptDecisionService.Draft { refreshed ?? preview.draft }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Image(uiImage: preview.image).resizable().scaledToFit().frame(maxHeight: 180)
                        .accessibilityHidden(true)
                    if let merchant = draft.merchant { Text(merchant) }
                    Text(draft.amount.displayString(showCode: true))
                    Text(draft.date, style: .date)
                }
                if let message {
                    Section {
                        Text(message).foregroundStyle(ThemeTokens.warningText)
                        if choice != nil {
                            Button(String(localized: "intake.scan.retry")) { save() }
                        }
                    }
                }
                if !photoOnly {
                    choices
                }
                if saving { ProgressView() }
            }
            .disabled(saving)
            .navigationTitle(String(localized: "intake.receipt.review"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "import.wizard.cancel")) { dismiss() }.disabled(saving)
                }
            }
            .interactiveDismissDisabled(saving)
            .confirmationDialog(String(localized: "intake.receipt.confirm"), isPresented: $confirming,
                                titleVisibility: .visible) {
                if case .link = choice {
                    Button(String(localized: "intake.receipt.link")) { save() }
                } else {
                    Button(String(localized: "intake.receipt.purchase")) { save() }
                }
                Button(String(localized: "import.wizard.cancel"), role: .cancel) { choice = nil }
            }
        }
    }

    @ViewBuilder private var choices: some View {
        if !draft.matches.isEmpty {
            Section(String(localized: "intake.receipt.matches")) {
                ForEach(draft.matches) { transaction in
                    Button {
                        choose(.link(transaction.id))
                    } label: {
                        VStack(alignment: .leading) {
                            if let name = transaction.merchantName { Text(name) }
                            Text(transaction.amount.displayString(showCode: true))
                            Text(transaction.date, format: .dateTime.day().month().year().hour().minute())
                            if let account = draft.accounts.first(where: { $0.id == transaction.accountId }) {
                                Text(account.displayNameWithReference)
                            }
                            if let reference = transaction.reference { Text(verbatim: reference) }
                        }
                        .frame(minHeight: 44)
                    }
                }
            }
        }
        if !draft.accounts.isEmpty {
            Section(String(localized: "intake.receipt.new")) {
                ForEach(draft.accounts) { account in
                    Button { choose(.purchase(account.id)) } label: {
                        Text(account.displayNameWithReference).frame(minHeight: 44)
                    }
                }
            }
        } else if draft.matches.isEmpty {
            Text(String(localized: "intake.receipt.noAccount"))
        }
    }

    private func choose(_ decision: ReceiptDecisionService.Decision) {
        choice = decision
        message = nil
        confirming = true
    }

    private func save() {
        guard let choice, !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                _ = try await service.commit(draft, decision: choice, image: preview.image)
                saved()
            } catch ReceiptDecisionService.Failure.photoSave {
                // The row is already durable. Keep this exact draft and decision for photo-only retry.
                photoOnly = true
                message = String(localized: "intake.receipt.photoRetry")
            } catch ReceiptDecisionService.Failure.stale {
                do {
                    refreshed = try await service.prepare(outcome: preview.outcome)
                    self.choice = nil
                    photoOnly = false
                    message = String(localized: "intake.receipt.changed")
                } catch {
                    message = String(localized: "intake.receipt.failed")
                }
            } catch ReceiptDecisionService.Failure.alreadyAttached {
                self.choice = nil
                message = String(localized: "intake.receipt.exists")
            } catch {
                message = String(localized: "intake.receipt.failed")
            }
        }
    }
}

private struct StatementPreview: Identifiable, Sendable {
    let id: String
    let rows: [StatementCandidate]

    func reference(_ index: Int) -> String { "statement:\(id):\(index)" }

    static func read(_ data: Data, password: String?,
                     progress: @Sendable (OnDeviceOCR.Progress) async -> Void) async throws -> Self {
        let rows = try await OnDeviceOCR.statement(data: data, password: password, progress: progress)
        let fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Self(id: fingerprint, rows: rows)
    }

    func preflight(accountId: UUID, inboxId: UUID,
                   repository: any TransactionRepository) async throws -> [StatementReview] {
        try Task.checkCancellation()
        var existing = try await repository.fetch(query: TransactionQuery(accountId: accountId))
        try Task.checkCancellation()
        existing += try await repository.fetch(query: TransactionQuery(accountId: inboxId))
        let index = try StatementCandidateIndex(transactions: existing, accountId: accountId, inboxId: inboxId)
        var retained = 0
        return try rows.indices.map {
            let review = try index.review(rows[$0], reference: reference($0))
            retained += review.possibleMatches.count
            guard retained <= 100_000 else { throw OnDeviceOCRError.limitExceeded }
            return review
        }
    }
}

private struct StatementImportPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let preview: StatementPreview
    let accounts: [Account]
    let repository: any TransactionRepository
    @State private var selectedAccount: UUID?
    @State private var selectedRows: Set<Int> = []
    @State private var matches: [StatementReview] = []
    @State private var confirmingMatches = false
    @State private var outcomes: [Int: StatementImportResult.Outcome] = [:]
    @State private var saving = false
    @State private var failure: String?
    @State private var reloadID = UUID()

    init(preview: StatementPreview, accounts: [Account], preselectedAccountId: UUID?,
         repository: any TransactionRepository) {
        self.preview = preview
        self.accounts = accounts
        self.repository = repository
        _selectedAccount = State(initialValue: accounts.first(where: { $0.id == preselectedAccountId })?.id)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(String(localized: "intake.statement.account"), selection: $selectedAccount) {
                        Text(String(localized: "intake.statement.chooseAccount")).tag(UUID?.none)
                        ForEach(accounts) { account in
                            Text(account.displayNameWithReference).tag(Optional(account.id))
                        }
                    }
                    .disabled(!outcomes.isEmpty)
                } footer: {
                    Text(String(localized: "intake.statement.preview.help"))
                }
                if accounts.isEmpty {
                    Text(String(localized: "intake.statement.noAccount"))
                }
                if let failure {
                    Section {
                        Text(failure).foregroundStyle(ThemeTokens.warningText)
                        if matches.isEmpty {
                            Button(String(localized: "intake.scan.retry")) { reloadID = UUID() }
                        }
                    }
                }
                if !outcomes.isEmpty {
                    let summary = StatementImportResult(outcomes: Array(outcomes.values))
                    Section {
                        Text(String(format: String(localized: "intake.statement.summary"), summary.insertedCount,
                                    summary.recordedCount, summary.reviewIndices.count))
                    }
                }
                if saving || (selectedAccount != nil && matches.isEmpty && failure == nil) {
                    ProgressView(String(localized: "intake.statement.checking"))
                }
                Section {
                    ForEach(preview.rows.indices, id: \.self) { index in
                        rowToggle(index)
                    }
                }
            }
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .navigationTitle(String(localized: "intake.statement.preview.title"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(outcomes.isEmpty ? String(localized: "import.wizard.cancel")
                                            : String(localized: "intake.statement.done")) { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "intake.statement.preview.import")) {
                        if selectedRows.contains(where: { !matches[$0].possibleMatches.isEmpty }) {
                            confirmingMatches = true
                        } else {
                            submit()
                        }
                    }
                    .disabled(saving || selectedRows.isEmpty || matches.isEmpty)
                }
            }
            .confirmationDialog(String(localized: "intake.statement.confirmPossible"), isPresented: $confirmingMatches,
                                titleVisibility: .visible) {
                Button(String(localized: "intake.statement.addDistinct")) { submit() }
                Button(String(localized: "import.wizard.cancel"), role: .cancel) {}
            }
            .onChange(of: selectedAccount) { _, _ in
                selectedRows.removeAll()
                matches = []
                reloadID = UUID()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background && matches.isEmpty { reloadID = UUID() }
                if phase == .active && matches.isEmpty { reloadID = UUID() }
            }
            .task(id: reloadID) { await preflight() }
        }
    }

    private func rowToggle(_ index: Int) -> some View {
        let row = preview.rows[index]
        let match = matches.indices.contains(index) ? matches[index] : StatementReview.possible([])
        let outcome = outcomes[index]
        let canSelect: Bool
        switch outcome {
        case .needsReview(.matchesChanged): canSelect = true
        case nil: canSelect = outcomes.isEmpty && row.canImport && match != .recorded
        default: canSelect = false
        }
        return Toggle(isOn: Binding(
            get: { selectedRows.contains(index) },
            set: { selected in
                if selected { selectedRows.insert(index) }
                else { selectedRows.remove(index) }
            }
        )) {
            VStack(alignment: .leading) {
                Text(row.merchant ?? row.amount.currency.code)
                Text((row.direction == .debit ? "−" : "+") + row.amount.displayString())
                    .accessibilityLabel(Text(row.direction == .debit
                        ? String(localized: "intake.statement.debit")
                        : String(localized: "intake.statement.credit")))
                    .accessibilityValue(Text(row.amount.displayString(showCode: true)))
                if let date = row.date { Text(date, style: .date) }
                if outcome == .inserted {
                    Text(String(localized: "intake.statement.inserted"))
                } else if outcome == .recorded || match == .recorded {
                    Text(String(localized: "intake.statement.recorded"))
                } else if outcome == .needsReview(.invalidRow) {
                    Text(String(localized: "intake.statement.unverified"))
                } else if !row.canImport {
                    Text(String(localized: "intake.statement.unverifiedOpening"))
                } else {
                    if case .needsReview(.matchesChanged) = outcome {
                        Text(String(localized: "intake.statement.changed"))
                    }
                    if !match.possibleMatches.isEmpty {
                        Text(String(localized: "intake.statement.possible"))
                        if match.possibleMatches.count == 1, let item = match.possibleMatches.first {
                            if let merchant = item.merchant { Text(merchant) }
                            Text(item.amount.displayString(showCode: true))
                            Text(item.date, style: .date)
                        }
                    }
                }
            }
        }
        .disabled(!canSelect || matches.isEmpty || selectedAccount == nil)
    }

    private func preflight() async {
        failure = nil
        guard let selectedAccount, scenePhase != .background else { return }
        do {
            let values = try await preview.preflight(accountId: selectedAccount,
                                                      inboxId: IngestionComposition.unassignedAccountId,
                                                      repository: repository)
            try Task.checkCancellation()
            guard self.selectedAccount == selectedAccount else { return }
            matches = values
        } catch OnDeviceOCRError.limitExceeded {
            if !Task.isCancelled { failure = String(localized: "intake.scan.limit") }
        } catch {
            if !Task.isCancelled { failure = String(localized: "intake.statement.loadFailed") }
        }
    }

    private func submit() {
        guard !saving, let selectedAccount, !selectedRows.isEmpty, matches.count == preview.rows.count else { return }
        guard let importer = repository as? any VerifiedStatementImporting else {
            failure = String(localized: "We couldn't add any transactions from this statement.")
            return
        }
        saving = true
        failure = nil
        let indices = selectedRows.sorted()
        let selections = indices.map {
            StatementImportSelection(candidate: preview.rows[$0], reference: preview.reference($0),
                                     reviewedMatches: matches[$0].possibleMatches)
        }
        Task { @MainActor in
            defer { saving = false }
            do {
                let result = try await importer.importStatement(selections, accountId: selectedAccount,
                                                                inboxId: IngestionComposition.unassignedAccountId)
                guard result.outcomes.count == indices.count else {
                    failure = String(localized: "intake.statement.loadFailed")
                    return
                }
                for (index, outcome) in zip(indices, result.outcomes) {
                    outcomes[index] = outcome
                    if case .needsReview(.matchesChanged(let updated)) = outcome {
                        matches[index] = .possible(updated)
                    }
                }
                selectedRows.removeAll()
            } catch {
                failure = String(localized: "We couldn't add any transactions from this statement.")
            }
        }
    }
}
