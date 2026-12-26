// Task 73 — the personalized setup checklist card, shown on Home until the user finishes setup.
//
// Reads the pure `SetupChecklist` over a `SetupState` snapshot built from live app state. Each row is a
// tappable nudge to the relevant action; completed rows show a check. Never blocks — every step is
// optional and the card can be dismissed. Brand-flat, no gradients.
import SwiftUI

/// A compact progress card listing the few first-run setup steps and their completion. Drives the user
/// toward an immediately-useful app without forcing any path.
struct SetupChecklistView: View {
    let state: SetupState
    @State private var expanded = false
    /// Invoked when a step row is tapped, so the host can route to the matching screen.
    var onSelect: (SetupStep) -> Void
    /// Optional dismiss action (the user can hide the checklist).
    var onDismiss: (() -> Void)?

    private let checklist = SetupChecklist()

    private var items: [SetupChecklist.Item] {
        checklist.items(for: state)
    }

    private var progress: (completed: Int, total: Int) {
        checklist.progress(for: state)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
            if state.transactionCount > 0 {
                DisclosureGroup(isExpanded: $expanded) {
                    rows
                } label: {
                    Text("onboarding.checklist.compact")
                        .font(ThemeTokens.fontBodyMedium)
                        .frame(minHeight: 44)
                }
            } else {
                rows
            }
        }
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            header
            ProgressView(value: Double(progress.completed), total: Double(max(1, progress.total)))
                .tint(ThemeTokens.brand)
                .accessibilityHidden(true)
            ForEach(items) { item in
                row(item)
                if item.id != items.last?.id {
                    Divider().background(ThemeTokens.separator)
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(LocalizedStringKey(checklist.isFinished(for: state) ? "onboarding.checklist.complete" : "onboarding.checklist.title"))
                    .font(ThemeTokens.fontTitle3)
                    .accessibilityAddTraits(.isHeader)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text(String(
                    format: NSLocalizedString("onboarding.checklist.progress", comment: ""),
                    progress.completed, progress.total
                ))
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
            }
            Spacer()
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("onboarding.checklist.dismiss"))
            }
        }
    }

    private func tone(for step: SetupStep) -> MuscatTone {
        switch step {
        case .pickBank: .sky
        case .addAccount: .iris
        case .firstTransaction: .honey
        case .enableAutoInput: .mint
        case .importHistory: .neutral
        }
    }

    private func row(_ item: SetupChecklist.Item) -> some View {
        Button {
            onSelect(item.step)
        } label: {
            HStack(spacing: ThemeTokens.spaceMD) {
                MuscatIcon(systemName: item.isComplete ? "checkmark" : item.step.iconSystemName,
                           tone: item.isComplete ? .mint : tone(for: item.step))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(LocalizedStringKey(item.step.localizationKey))
                        .font(ThemeTokens.fontBodyMedium)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(item.isComplete ? ThemeTokens.textSecondary : ThemeTokens.textPrimary)
                    if item.step == .enableAutoInput {
                        ShortcutReceiptView(progress: state.shortcut)
                    }
                }
                Spacer()
                if !item.isComplete {
                    Image(systemName: "chevron.forward")
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            // H6: make the WHOLE row tappable. Without this the Spacer gap between the label and the
            // chevron wasn't part of the button's hit area, so taps there didn't register.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(item.isComplete ? Text("onboarding.checklist.done") : Text("onboarding.checklist.pending"))
    }
}
