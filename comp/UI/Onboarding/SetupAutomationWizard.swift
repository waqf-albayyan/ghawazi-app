// Guides the user through Shortcuts. Only an incoming action proves receipt.
import SwiftUI

// merge-dep: `ThemeTokens` (design-token enum) and `withMotion(reduceMotion:_:_:)` (Reduce-Motion
// helper in UI/Theme/MotionTokens.swift) both live in the Xcode target, not comp/. On merge this file
// compiles against them as-is — no shim needed.

// MARK: - Step model

/// One page of the wizard: an SF-Symbol illustration plus a localized title and body. Kept as a small
/// value type so the whole script is a single declarative array — reordering or adding a step is a
/// one-line edit, and there is no per-step view code.
struct WizardStep: Identifiable {
    let id = UUID()
    /// SF Symbol name for the hero illustration (never an emoji).
    let systemImage: String
    let title: LocalizedStringKey
    let body: LocalizedStringKey
    /// Optional scannable, checkable fixes shown below `body` (used only by the troubleshooting step).
    /// Empty for every other step, which keeps their existing centered single-paragraph layout.
    let bullets: [LocalizedStringKey]

    init(systemImage: String, title: LocalizedStringKey, body: LocalizedStringKey,
         bullets: [LocalizedStringKey] = []) {
        self.systemImage = systemImage
        self.title = title
        self.body = body
        self.bullets = bullets
    }
}

// MARK: - Wizard

/// The guided Shortcuts-automation setup wizard.
///
/// A segmented progress bar tracks position; Back/Next drive a horizontal slide between steps (Back is
/// hidden on the first step, so step 1 shows only Next; the final step's primary button reads "Done"
/// and calls `onFinish`). A top-trailing Skip also finishes — the flow never blocks, mirroring the rest
/// of onboarding.
struct SetupAutomationWizard: View {
    let onFinish: () -> Void
    @EnvironmentObject private var onboarding: OnboardingState
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Honor Reduce Motion: the step change still applies, just without the slide when it's on.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var index = 0
    /// Slide direction for the current transition (true = advancing, false = going back). Drives the
    /// asymmetric move so Back visually reverses Next. Leading/trailing edges auto-flip under RTL.
    @State private var forward = true

    private let steps: [WizardStep] = [
        WizardStep(systemImage: "arrow.up.forward.app.fill",
                   title: "setupAutomation.step.open.title",
                   body: "setupAutomation.step.open.body"),
        WizardStep(systemImage: "clock.arrow.circlepath",
                   title: "setupAutomation.step.tab.title",
                   body: "setupAutomation.step.tab.body"),
        WizardStep(systemImage: "person.crop.circle.badge.plus",
                   title: "setupAutomation.step.new.title",
                   body: "setupAutomation.step.new.body"),
        WizardStep(systemImage: "message.fill",
                   title: "setupAutomation.step.trigger.title",
                   body: "setupAutomation.step.trigger.body"),
        WizardStep(systemImage: "bolt.fill",
                   title: "setupAutomation.step.sender.title",
                   body: "setupAutomation.step.sender.body"),
        WizardStep(systemImage: "tray.and.arrow.down.fill",
                   title: "setupAutomation.step.action.title",
                   body: "setupAutomation.step.action.body"),
        WizardStep(systemImage: "checkmark.circle.fill",
                   title: "setupAutomation.step.confirm.title",
                   body: "setupAutomation.step.confirm.body"),
        WizardStep(systemImage: "checklist",
                   title: "setupAutomation.step.troubleshoot.title",
                   body: "setupAutomation.step.troubleshoot.body",
                   bullets: [
                       "setupAutomation.step.troubleshoot.bullet.disabled",
                       "setupAutomation.step.troubleshoot.bullet.confirmEveryTime",
                       "setupAutomation.step.troubleshoot.bullet.wrongTrigger",
                       "setupAutomation.step.troubleshoot.bullet.filterTooNarrow",
                       "setupAutomation.step.troubleshoot.bullet.notificationsOff"
                   ]),
        WizardStep(systemImage: "checkmark.seal.fill",
                   title: "setupAutomation.step.done.title",
                   body: "setupAutomation.step.done.body")
    ]

    private var isLastStep: Bool { index == steps.count - 1 }
    private var isFirstStep: Bool { index == 0 }

    var body: some View {
        VStack(spacing: 0) {
            header
            progressBar
                .padding(.horizontal, ThemeTokens.spaceLG)
                .padding(.top, ThemeTokens.spaceMD)
            stepContent
            controls
        }
        .onAppear {
            onboarding.refreshShortcut()
            onboarding.recordWizard(.offered)
        }
        .onChange(of: phase) { _, value in
            if value == .active { onboarding.refreshShortcut() }
        }
        .background(ThemeTokens.backgroundPrimary.ignoresSafeArea())
        .tint(ThemeTokens.brand)
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Text("setupAutomation.title")
                .font(ThemeTokens.fontTitle3)
                .foregroundStyle(ThemeTokens.textPrimary)
            Spacer()
            Button {
                onboarding.recordWizard(.skipped)
                onFinish()
            } label: {
                Text("setupAutomation.skip")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .font(ThemeTokens.fontSubheadline)
            .foregroundStyle(ThemeTokens.textSecondary)
        }
        .padding(.horizontal, ThemeTokens.spaceLG)
        .padding(.top, ThemeTokens.spaceMD)
    }

    // MARK: Segmented progress bar

    /// A row of equal capsule segments, filled up to (and including) the current step. Single accent,
    /// no per-step colors. Exposed to VoiceOver as one "Step X of N" element rather than N silent bars.
    private var progressBar: some View {
        HStack(spacing: ThemeTokens.spaceXS) {
            ForEach(steps.indices, id: \.self) { i in
                Capsule()
                    .fill(i <= index ? ThemeTokens.brand : ThemeTokens.separator)
                    .frame(height: 4)
                    .animation(.respectingReduceMotion(.easeInOut, reduceMotion: reduceMotion), value: index)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(progressAccessibilityLabel))
    }

    private var progressAccessibilityLabel: String {
        String(
            format: NSLocalizedString("setupAutomation.progress", comment: "Wizard step position, e.g. Step 2 of 8"),
            index + 1, steps.count
        )
    }

    // MARK: Step content (slide transition)

    private var stepContent: some View {
        ZStack {
            stepView(steps[index])
                .id(index)
                .transition(slideTransition)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var slideTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    private func stepView(_ step: WizardStep) -> some View {
        Group {
            if step.bullets.isEmpty {
                ScrollView {
                    centeredStepView(step).padding(.vertical, ThemeTokens.spaceLG)
                }
                .muscatPage()
            } else {
                checklistStepView(step)
            }
        }
        .padding(.horizontal, ThemeTokens.spaceLG)
        .frame(maxWidth: .infinity)
    }

    /// The layout every step but the troubleshooting one uses: hero icon + title + one centered
    /// paragraph, vertically centered in the available space.
    private func centeredStepView(_ step: WizardStep) -> some View {
        VStack(spacing: ThemeTokens.spaceLG) {
            Spacer(minLength: 0)
            OnboardingEmblem(systemName: step.systemImage, tone: isLastStep ? .mint : .iris)
            VStack(spacing: ThemeTokens.spaceSM) {
                Text(step.title)
                    .font(ThemeTokens.fontTitle2)
                    .accessibilityAddTraits(.isHeader)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text(step.body)
                    .font(ThemeTokens.fontBody)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            // First step gets a one-tap deep link into the Shortcuts app so the user can act on the
            // instruction immediately. Guarded so a missing scheme just hides the button (no dead tap).
            if isFirstStep || isLastStep {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    ShortcutReceiptView(progress: onboarding.shortcut)
                    Divider()
                    Text("setupAutomation.test.instructions")
                        .font(ThemeTokens.fontSubheadline)
                    Text(verbatim: OnboardingState.testMessage)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .environment(\.layoutDirection, .leftToRight)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(ThemeTokens.spaceMD)
                .muscatCard()
            }
            if (isFirstStep || isLastStep), let shortcutsURL = URL(string: "shortcuts://") {
                Button {
                    openURL(shortcutsURL)
                } label: {
                    Label("setupAutomation.openShortcuts", systemImage: "arrow.up.forward.app")
                        .font(ThemeTokens.fontBodyMedium)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(ThemeTokens.brand)
                .padding(.top, ThemeTokens.spaceXS)
            }
            Spacer(minLength: 0)
        }
    }

    /// The troubleshooting step's layout: a scrollable, left-aligned list of specific, checkable fixes
    /// instead of one centered paragraph — five short paragraphs don't fit the centered style readably,
    /// and a checklist is the right shape for "check this, then check that."
    private func checklistStepView(_ step: WizardStep) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
                HStack(spacing: ThemeTokens.spaceSM) {
                    MuscatIcon(systemName: step.systemImage, tone: .honey)
                        .accessibilityHidden(true)
                    Text(step.title)
                        .font(ThemeTokens.fontTitle2)
                        .accessibilityAddTraits(.isHeader)
                        .foregroundStyle(ThemeTokens.textPrimary)
                }
                Text(step.body)
                    .font(ThemeTokens.fontBody)
                    .foregroundStyle(ThemeTokens.textSecondary)
                VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
                    ForEach(step.bullets.indices, id: \.self) { i in
                        HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceSM) {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(ThemeTokens.brand)
                                .accessibilityHidden(true)
                            Text(step.bullets[i])
                                .font(ThemeTokens.fontBody)
                                .foregroundStyle(ThemeTokens.textPrimary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(ThemeTokens.spaceMD)
                .muscatCard()
            }
            .padding(.vertical, ThemeTokens.spaceLG)
        }
        .muscatPage()
    }

    // MARK: Controls (Back / Next / Done)

    private var controls: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: ThemeTokens.spaceSM))
            : AnyLayout(HStackLayout(spacing: ThemeTokens.spaceMD))
        return layout {
            if !isFirstStep {
                Button(action: goBack) {
                    Text("setupAutomation.back")
                        .font(ThemeTokens.fontBodyMedium)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(ThemeTokens.brand)
            }
            Button(action: primaryAction) {
                Text(LocalizedStringKey(isLastStep ? "setupAutomation.done" : "setupAutomation.next"))
                    .font(ThemeTokens.fontBodyMedium)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(ThemeTokens.brand)
        }
        .padding(dynamicTypeSize.isAccessibilitySize ? ThemeTokens.spaceSM : ThemeTokens.spaceLG)
    }

    // MARK: Navigation

    private func primaryAction() {
        if isLastStep {
            onboarding.recordWizard(.instructionsCompleted)
            onFinish()
        } else { advance() }
    }

    private func advance() {
        guard index < steps.count - 1 else { return }
        forward = true
        withMotion(reduceMotion: reduceMotion, .easeInOut) { index += 1 }
    }

    private func goBack() {
        guard index > 0 else { return }
        forward = false
        withMotion(reduceMotion: reduceMotion, .easeInOut) { index -= 1 }
    }
}

/// Separate action tests from actual ledger captures, including after a restart.
struct ShortcutReceiptView: View {
    let progress: ShortcutProgress

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            if let date = progress.lastCapture {
                Text("setupAutomation.lastCapture")
                timestamp(date)
            }
            if let date = progress.lastTest {
                Text("setupAutomation.lastTest")
                timestamp(date)
            }
            if progress.hasReceipt {
                Text("setupAutomation.evidenceOnly")
            } else {
                switch progress.stage {
                case .instructionsCompleted: Text("setupAutomation.waiting")
                case .skipped: Text("setupAutomation.skipped")
                case .notOffered, .offered: Text("setupAutomation.unverified")
                }
            }
        }
        .font(ThemeTokens.fontFootnote)
        .foregroundStyle(ThemeTokens.textSecondary)
        .accessibilityElement(children: .combine)
    }

    private func timestamp(_ date: Date) -> Text {
        Text(verbatim: "\u{2066}" + date.formatted(date: .abbreviated, time: .shortened) + "\u{2069}")
    }
}

#Preview {
    SetupAutomationWizard(onFinish: {}).environmentObject(OnboardingState())
}
