// Tasks 70/73/74/75/76 — the first-run onboarding flow and its steps.
//
// A calm, multi-step flow shown on first launch: welcome → guided first-parse moment (74) → bank picker
// (70) → automation setup (O-01/O-04, new) → restore-on-fresh-install offer (75), then it dismisses to
// the home screen where the personalized setup checklist (73) lives. The import-from-other-app wizard
// (71/72) and the migration summary (76) are reachable from both the flow and the checklist.
//
// O-01/O-04 (2026-07-14 onboarding rework): reordered so the "aha" parse moment comes right after
// welcome (value before commitment) and introduced the automation step — the canonical Shortcuts-
// forwarding path (PROJECT_DESCRIPTION "Canonical iPhone-first automation path") was previously never
// shown during first run at all, only orphaned inside Home's post-flow checklist.
//
// UI discipline: flat, deep-Omani-green brand (`ThemeTokens.brand`), no gradients on content surfaces,
// minimal and premium. Every user-facing string is localized (en + ar). The flow never blocks: each
// step has a Skip, and the app is fully usable manually/offline regardless of what's chosen here.
import SwiftUI
import Combine

/// The container that drives the onboarding step sequence. Presented as a full-screen cover from the
/// root (`RootTabView`) whenever `OnboardingState.hasCompletedOnboarding` is false — both the genuine
/// first-run showing and any later Settings-triggered replay (B7: there is a single gate flag now).
struct OnboardingFlowView: View {
    @EnvironmentObject private var onboarding: OnboardingState
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    /// Honor Reduce Motion: the step change still applies, just without the slide/fade when it's on.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// B7 — false when this is a Settings-triggered replay rather than the genuine first run. The
    /// restore-on-fresh-install step re-imports a backup file; replaying it against a device that already
    /// has live data isn't what it's for, so replay skips it and jumps straight to `finish()` after the
    /// last remaining step.
    var includeRestoreStep: Bool = true

    /// The ordered steps of the first-run tour. (The checklist itself lives on Home, post-flow.)
    ///
    /// O-01/O-04: `firstParse` now comes right after `welcome` (the "aha" moment before any setup
    /// commitment) and `automation` is new — it sits between `bankPicker` and `restore` so the canonical
    /// Shortcuts-forwarding path is introduced during first run instead of only ever surfacing later,
    /// orphaned, in Home's checklist.
    private enum Step: Int, CaseIterable {
        case welcome, firstParse, bankPicker, automation, restore
    }

    /// The steps actually shown this run — `restore` is dropped on replay (see `includeRestoreStep`).
    private var orderedSteps: [Step] {
        includeRestoreStep ? Step.allCases : Step.allCases.filter { $0 != .restore }
    }

    @State private var step: Step = .welcome
    @State private var saving = false

    var body: some View {
        NavigationStack {
            ZStack {
                ThemeTokens.backgroundPrimary.ignoresSafeArea()
                content
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("onboarding.skip") {
                        guard !saving, !env.isRestoring else { return }
                        if step == .automation { onboarding.recordWizard(.skipped) }
                        finish()
                    }
                        .disabled(saving || env.isRestoring)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
        }
        .tint(ThemeTokens.brand)
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .welcome:
            OnboardingWelcomeView(onContinue: { advance() })
        case .firstParse:
            GuidedFirstParseView(saving: $saving, onContinue: { advance() }, onSkip: { advance() })
        case .bankPicker:
            BankPickerStepView(onContinue: { advance() })
        case .automation:
            AutomationStepView(onContinue: { advance() }, onSkip: { advance() })
        case .restore:
            RestoreOnFreshInstallView(onFinish: { finish() })
        }
    }

    private func advance() {
        guard let index = orderedSteps.firstIndex(of: step), index + 1 < orderedSteps.count else {
            finish(); return
        }
        let next = orderedSteps[index + 1]
        withMotion(reduceMotion: reduceMotion, .easeInOut) { step = next }
    }

    private func finish() {
        onboarding.finish()
        dismiss()
    }
}

// MARK: - Welcome

/// Larger counterpart to the list icons for a single, centered setup step.
struct OnboardingEmblem: View {
    let systemName: String
    let tone: MuscatTone
    @ScaledMetric(relativeTo: .largeTitle) private var diameter: CGFloat = 96

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: diameter * 0.46, weight: .medium))
            .foregroundStyle(tone.ink)
            .frame(width: diameter, height: diameter)
            .background(tone.fill, in: Circle())
            .accessibilityHidden(true)
    }
}

private struct OnboardingWelcomeView: View {
    let onContinue: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: ThemeTokens.spaceLG) {
                OnboardingEmblem(systemName: "wallet.pass", tone: .mint)
                Text("onboarding.welcome.title")
                    .font(ThemeTokens.fontTitle1)
                    .accessibilityAddTraits(.isHeader)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text("onboarding.welcome.subtitle")
                    .font(ThemeTokens.fontBody)
                    .foregroundStyle(ThemeTokens.textSecondary)
                Button(action: onContinue) {
                    Text("onboarding.getStarted")
                        .font(ThemeTokens.fontBodyMedium)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
            }
            .multilineTextAlignment(.center)
            .padding(ThemeTokens.spaceLG)
        }
    }
}

// MARK: - Task 70 — Bank picker step

/// The bank-picker onboarding step: a searchable list of the supported Oman banks (from `BankCatalog`),
/// multi-select, persisted to `OnboardingState`. Choosing here both personalizes the checklist and tells
/// the user which banks the deterministic parser already supports.
struct BankPickerStepView: View {
    @EnvironmentObject private var onboarding: OnboardingState
    let onContinue: () -> Void

    @Environment(\.locale) private var locale
    @State private var query: String = ""

    private var options: [BankOption] { BankCatalog.filtered(by: query) }

    var body: some View {
        VStack(spacing: 0) {
            List {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    Text("onboarding.bankPicker.title")
                        .font(ThemeTokens.fontTitle2)
                        .accessibilityAddTraits(.isHeader)
                    Text("onboarding.bankPicker.subtitle")
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                ForEach(options) { option in
                    Button {
                        onboarding.toggleBank(option.id)
                    } label: {
                        HStack(spacing: ThemeTokens.spaceMD) {
                            MuscatIcon(systemName: option.iconSystemName,
                                       tone: onboarding.pickedBankIds.contains(option.id) ? .mint : .sky)
                                .accessibilityHidden(true)
                            Text(option.name(locale: locale))
                                .font(ThemeTokens.fontBodyMedium)
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(ThemeTokens.textPrimary)
                            Spacer()
                            if onboarding.pickedBankIds.contains(option.id) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(ThemeTokens.brand)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(option.name(locale: locale)))
                    .accessibilityAddTraits(onboarding.pickedBankIds.contains(option.id) ? .isSelected : [])
                }
            }
            .muscatPage()
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: Text("onboarding.bankPicker.searchPrompt"))

            Button(action: onContinue) {
                Text("onboarding.continue")
                    .font(ThemeTokens.fontBodyMedium)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(ThemeTokens.brand)
            .padding(ThemeTokens.spaceLG)
        }
    }
}

// MARK: - Task 74 / O-03 — Guided first-parse moment

/// A preview is scoped to one immutable input. Save rechecks the live extraction
/// before any duplicate claim, staging or store operation.
struct GuidedFirstParseView: View {
    @Binding var saving: Bool
    let onContinue: () -> Void
    let onSkip: () -> Void
    @State private var draft = GuidedMessageDraft()
    @State private var showSample = false
    @State private var feedback: String?
    @State private var needsReview = false
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                HStack(spacing: ThemeTokens.spaceSM) {
                    MuscatIcon(systemName: "message", tone: .sky)
                        .accessibilityHidden(true)
                    Text("onboarding.firstParse.title")
                        .font(ThemeTokens.fontTitle2)
                        .foregroundStyle(ThemeTokens.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                }
                Text("onboarding.firstParse.subtitle")
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)

                TextEditor(text: Binding(get: { draft.message }, set: { value in
                    guard !draft.isSaving else { return }
                    draft.edit(value)
                    feedback = nil
                    needsReview = false
                }))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 120)
                .padding(ThemeTokens.spaceSM)
                .muscatCard()
                .accessibilityLabel(Text("onboarding.firstParse.message"))
                .privacySensitive()

                Button(action: parse) {
                    Text("onboarding.firstParse.parseButton")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(!draft.canParse)
                if draft.isParsing { ProgressView() }
                if !draft.canParse, !draft.isParsing, !draft.isSaving,
                   !draft.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("onboarding.firstParse.invalidInput")
                        .foregroundStyle(ThemeTokens.warningText)
                }

                Button { showSample = true } label: {
                    Text("onboarding.firstParse.trySample")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }

                if let feedback {
                    Text(feedback)
                        .font(ThemeTokens.fontBodyMedium)
                }
                if let preview = draft.preview {
                    GuidedParseResultCard(outcome: presentation(preview))
                    Button(action: runSave) {
                        HStack {
                            Text(needsReview ? String(localized: "onboarding.firstParse.confirmChanges") : Self.saveButtonTitle)
                                .frame(maxWidth: .infinity, minHeight: 44)
                            if draft.isSaving { ProgressView() }
                        }
                    }
                    .buttonStyle(.bordered)
                } else if draft.unrecognized {
                    GuidedParseResultCard(outcome: .unrecognized)
                }

                Button(action: onContinue) {
                    Text("onboarding.continue").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                Button(action: onSkip) {
                    Text("onboarding.firstParse.skip")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(ThemeTokens.textSecondary)
            }
            .padding(ThemeTokens.spaceLG)
            .disabled(draft.isSaving)
        }
        .sheet(isPresented: $showSample) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                        Text("onboarding.firstParse.demo")
                        Text(verbatim: GuidedMessageDraft.sampleMessage)
                            .environment(\.layoutDirection, .leftToRight)
                        GuidedParseResultCard(outcome: GuidedFirstParse.parse(GuidedMessageDraft.sampleMessage, locale: locale))
                    }
                    .padding(ThemeTokens.spaceLG)
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("setupAutomation.done") { showSample = false }
                    }
                }
            }
        }
    }

    private func parse() {
        guard let request = draft.beginPreview() else { return }
        feedback = nil
        needsReview = false
        Task {
            let engine = ParsingEngine(templates: GuidedFirstParse.templates,
                                       heuristicParser: GuidedFirstParse.heuristic,
                                       genericTemplate: GenericBankTemplate(),
                                       customTemplates: CustomTemplateStore.load() + FieldMappingPresetStore.templates())
            let result = try? await engine.parse(rawMessage: request.message, senderId: nil, source: .manual)
            draft.finishPreview(request, result: result)
        }
    }

    private func runSave() {
        guard let reviewed = draft.beginSave() else { return }
        saving = true
        feedback = nil
        Task {
            defer { saving = false }
            do {
                let outcome = try await IngestionComposition.shared.ingest(
                    rawMessage: reviewed.request.message, source: .manual,
                    review: { try reviewed.validate($0) }
                )
                switch outcome {
                case .stored: feedback = Self.savedToast
                case .storedForReview: feedback = Self.savedForReviewToast
                case .duplicate: feedback = Self.alreadyAddedToast
                case .unrecognized:
                    draft.finishSave(success: false)
                    feedback = Self.saveFailedMessage
                    return
                }
                draft.finishSave(success: true)
                needsReview = false
            } catch let change as GuidedReviewChange {
                draft.requireReview(change)
                needsReview = true
                feedback = String(localized: "onboarding.firstParse.changed")
            } catch {
                draft.finishSave(success: false)
                feedback = Self.saveFailedMessage
            }
        }
    }

    private func presentation(_ preview: GuidedMessagePreview) -> GuidedParseOutcome {
        let result = preview.result
        guard let money = result.amount.value, let direction = result.direction.value else { return .unrecognized }
        var fields: [GuidedParseOutcome.Field] = []
        func add(_ label: String, _ value: String) { fields.append(.init(label: label, value: value)) }
        func isolated(_ text: String) -> String { "\u{2066}" + text + "\u{2069}" }
        add(String(localized: "onboarding.firstParse.field.amount"),
            isolated(money.displayString(locale: locale, showCode: true)))
        add(String(localized: "onboarding.firstParse.field.direction"),
            direction == .debit ? String(localized: "onboarding.firstParse.direction.debit")
                                : String(localized: "onboarding.firstParse.direction.credit"))
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = ReportingService.reportCalendar.timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        let date = isolated(formatter.string(from: result.date.value ?? preview.request.receivedAt))
        add(String(localized: "onboarding.firstParse.field.date"), result.date.value == nil
            ? String(format: String(localized: "onboarding.firstParse.date.assumed"), date) : date)
        if let merchant = result.merchant.value {
            add(String(localized: "onboarding.firstParse.field.merchant"), merchant)
        }
        if let id = result.bankId {
            add(String(localized: "onboarding.firstParse.bank"), Institution.resolve(bankId: id).localizedName(locale: locale))
        }
        if let reference = result.accountRef.value {
            add(String(localized: "Account"), isolated("•••• " + String(reference.suffix(4))))
        }
        if let balance = result.balance.value {
            add(String(localized: "onboarding.firstParse.balance"), isolated(balance.displayString(locale: locale, showCode: true)))
        }
        if let category = SampleData.categories.first(where: { $0.id == result.category.value }) {
            add(String(localized: "Category"), category.localizedName(locale: locale))
        }
        let status: String
        switch result.status {
        case .posted: status = String(localized: "onboarding.firstParse.posted")
        case .declined: status = String(localized: "Declined")
        case .reversed: status = String(localized: "Reversed")
        case .unpaid: status = String(localized: "onboarding.firstParse.unpaid")
        }
        add(String(localized: "onboarding.firstParse.status"),
            result.needsDeclineConfirmation ? String(localized: "onboarding.firstParse.checkStatus") : status)
        return .parsed(fields)
    }

    // MARK: Copy

    private static let saveButtonTitle = String(
        localized: "onboarding.firstParse.save",
        defaultValue: "Save this transaction",
        comment: "Onboarding guided-first-parse: button that persists the just-parsed message as a real transaction."
    )
    private static let savedToast = String(
        localized: "onboarding.firstParse.savedToast",
        defaultValue: "Saved to your transactions.",
        comment: "Onboarding guided-first-parse: toast shown after the pasted message is saved as a transaction."
    )
    private static let savedForReviewToast = String(
        localized: "onboarding.firstParse.savedForReviewToast",
        defaultValue: "Saved — flagged for a quick review.",
        comment: "Onboarding guided-first-parse: toast shown when the saved transaction needs low-confidence review."
    )
    private static let alreadyAddedToast = String(
        localized: "onboarding.firstParse.alreadyAddedToast",
        defaultValue: "Already added — nothing new to save.",
        comment: "Onboarding guided-first-parse: toast shown when the pasted message is a duplicate of an existing transaction."
    )
    private static let saveFailedMessage = String(
        localized: "onboarding.firstParse.saveFailed",
        defaultValue: "Couldn't save this message. Please try again.",
        comment: "Onboarding guided-first-parse: error shown when saving the parsed message fails."
    )
}

/// Renders a guided-parse outcome: the extracted fields on success, or a calm "couldn't read it" note.
private struct GuidedParseResultCard: View {
    let outcome: GuidedParseOutcome

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            switch outcome {
            case .parsed(let fields):
                Label("onboarding.firstParse.success", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(ThemeTokens.semanticCredit)
                    .font(ThemeTokens.fontBodyMedium)
                ForEach(fields, id: \.label) { field in
                    LabeledContent {
                        Text(field.value).foregroundStyle(ThemeTokens.textPrimary)
                    } label: {
                        Text(field.label).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    .accessibilityElement(children: .combine)
                    .font(ThemeTokens.fontSubheadline)
                }
            case .unrecognized:
                Label("onboarding.firstParse.unrecognized", systemImage: "questionmark.circle")
                    .foregroundStyle(ThemeTokens.warningText)
                    .font(ThemeTokens.fontBodyMedium)
                Text("onboarding.firstParse.unrecognizedHint")
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
        .padding(ThemeTokens.spaceMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .muscatCard()
    }
}

// MARK: - O-01/O-04 — Automation step (new)

struct AutomationStepView: View {
    @EnvironmentObject private var onboarding: OnboardingState
    let onContinue: () -> Void
    let onSkip: () -> Void

    @State private var showWizard = false
    @State private var advanceOnDismiss = false

    var body: some View {
        ScrollView {
            VStack(spacing: ThemeTokens.spaceLG) {
                OnboardingEmblem(systemName: "bolt", tone: .iris)
                Text("onboarding.automation.title")
                    .font(ThemeTokens.fontTitle2)
                    .accessibilityAddTraits(.isHeader)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text("onboarding.automation.body")
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                ShortcutReceiptView(progress: onboarding.shortcut)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .padding(ThemeTokens.spaceMD)
                    .muscatCard()
                Button {
                    showWizard = true
                } label: {
                    Text(Self.setUpButton).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    onboarding.recordWizard(.skipped)
                    onSkip()
                } label: {
                    Text(Self.laterButton)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(ThemeTokens.textSecondary)
            }
            .multilineTextAlignment(.center)
            .padding(ThemeTokens.spaceLG)
        }
        .onAppear { onboarding.recordWizard(.offered) }
        .sheet(isPresented: $showWizard, onDismiss: {
            if advanceOnDismiss { onContinue() }
        }) {
            SetupAutomationWizard(onFinish: {
                advanceOnDismiss = true
                showWizard = false
            })
        }
    }

    private static let setUpButton = String(
        localized: "onboarding.automation.setUp",
        defaultValue: "Set it up",
        comment: "Onboarding automation step primary button — presents the SetupAutomationWizard sheet."
    )
    private static let laterButton = String(
        localized: "onboarding.automation.later",
        defaultValue: "Later",
        comment: "Onboarding automation step secondary button — skips to the next onboarding step without opening the wizard."
    )
}

// MARK: - Task 75 — Restore on fresh install

/// Offers to restore a previous backup on a fresh install. Keeps it optional and graceful (offline-first):
/// the user can start fresh, restore from iCloud, or import a portable file. The actual restore runs
/// through the existing `BackupService`; this step only offers and reports.
struct RestoreOnFreshInstallView: View {
    @EnvironmentObject private var onboarding: OnboardingState
    @EnvironmentObject private var env: AppEnvironment
    let onFinish: () -> Void

    @State private var showRestore = false
    @State private var restored: (accounts: Int, transactions: Int)?
    @State private var invalidated = false
    @Environment(\.manualEntryAccounts) private var activeAccounts

    private var isLiveScope: Bool {
        guard let active = activeAccounts as? AccountStore, let live = env.accountRepository as? AccountStore else {
            return false
        }
        return active === live
    }

    private var canRestore: Bool { isLiveScope && !env.appLock.isLocked && !env.isRestoring }

    var body: some View {
        ScrollView {
            VStack(spacing: ThemeTokens.spaceLG) {
                OnboardingEmblem(systemName: "arrow.clockwise.icloud", tone: .sky)
                Text("onboarding.restore.title")
                    .font(ThemeTokens.fontTitle2)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text("onboarding.restore.subtitle")
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                if let restored {
                    Text(String(format: NSLocalizedString("onboarding.restore.done", comment: ""),
                                restored.transactions, restored.accounts))
                        .foregroundStyle(ThemeTokens.semanticCredit)
                } else {
                    Button {
                        guard canRestore else { return }
                        invalidated = false
                        showRestore = true
                    } label: {
                        Label("onboarding.restore.choose", systemImage: "arrow.clockwise.icloud")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!canRestore)
                }
                Button(action: onFinish) {
                    Text("onboarding.continue").frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(env.isRestoring)
            }
            .multilineTextAlignment(.center)
            .padding(ThemeTokens.spaceLG)
        }
        .sheet(isPresented: $showRestore) {
            RestoreChooserView(service: env.makeBackupService(destination: FileBackupDestination(
                url: FileManager.default.temporaryDirectory.appendingPathComponent("unused")
            )), onRestored: { accounts, transactions in
                guard isLiveScope, !invalidated else { return }
                PersistenceController.clearNeedsRecoveryRestore()
                onboarding.markHistoryImported()
                restored = (accounts, transactions)
            })
            .disabled(invalidated)
            .opacity(invalidated ? 0 : 1)
            .accessibilityHidden(invalidated)
        }
        .onReceive(env.appLock.$isLocked) { locked in
            if locked { invalidateRestore() }
        }
        .onChange(of: isLiveScope) { _, live in
            if !live { invalidateRestore() }
        }
        .onChange(of: env.isRestoring) { _, active in
            if !active && invalidated { showRestore = false }
        }
    }

    private func invalidateRestore() {
        guard showRestore else { return }
        invalidated = true
        if !env.isRestoring { showRestore = false }
    }

    // MARK: UI3-06 / UES-4 / E-16 — friendly restore-failure messaging

    /// Maps a restore error to a user-actionable message. A file that isn't a Ghawazi backup (or one
    /// this build can't read) fails to decode; the raw `BackupError` string isn't user-facing, so we
    /// surface a clear "this isn't a Ghawazi backup" instead. Genuinely actionable read/permission
    /// errors keep their own description.
    ///
    /// SEC-071 — `.unsupportedFormatVersion` is distinct from a corrupt/foreign file: the decode guards
    /// throw it only when the backup's `formatVersion` exceeds this build's supported max, i.e. the
    /// file was written by a NEWER Ghawazi. Point the user at updating the app instead of implying the
    /// file is invalid.
    ///
    /// UES-4/E-16 — `.importTooLarge` and `.noBackupFound` previously fell through to the `default`
    /// branch's bare `error.localizedDescription`, which for a plain (non-`LocalizedError`) `BackupError`
    /// renders as the generic Cocoa "(BackupError error N.)" rather than anything actionable. `.wrongPassword`
    /// is new here too (D-03's encrypted-restore path can now actually produce it in this flow). These stay
    /// explicit even if `BackupError` later adopts `LocalizedError` — an explicit case here can't regress if
    /// that default description ever changes.
    static func restoreFailureMessage(for error: Error) -> String {
        switch error as? BackupError {
        case .unsupportedFormatVersion:
            return String(
                localized: "onboarding.restore.newerVersion",
                defaultValue: "This backup was made by a newer version of Ghawazi. Update the app, then restore.",
                comment: "Shown when a restore-from-file pick was exported by a newer app version than this build can read."
            )
        case .decodeFailed, .referentialIntegrity:
            return String(
                localized: "onboarding.restore.notABackup",
                defaultValue: "This isn't a Ghawazi backup file. Choose a backup exported from Ghawazi.",
                comment: "Shown when a restore-from-file pick isn't a valid Ghawazi backup."
            )
        case .importTooLarge:
            return String(
                localized: "onboarding.restore.tooLarge",
                defaultValue: "This backup contains more records than can be safely restored at once.",
                comment: "UES-4/E-16: shown when BackupError.importTooLarge is thrown restoring during onboarding."
            )
        case .noBackupFound:
            return String(
                localized: "onboarding.restore.noBackupFound",
                defaultValue: "No backup file was found there. Choose a Ghawazi backup file.",
                comment: "UES-4: shown when BackupError.noBackupFound is thrown restoring during onboarding."
            )
        case .wrongPassword:
            return String(
                localized: "onboarding.restore.wrongPassphrase",
                defaultValue: "That passphrase doesn't open this file. Check it and try again — the file itself is intact.",
                comment: "E-16: shown when an encrypted restore's passphrase is wrong."
            )
        default:
            return error.localizedDescription
        }
    }
}
