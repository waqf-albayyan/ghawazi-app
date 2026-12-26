import SwiftUI

/// Stages per-row choices only. The parent applies the entire reviewed archive once.
struct BackupRestoreConflictView: View {
    let conflicts: [RestoreConflict]
    @Binding var selected: Set<UUID>

    var body: some View {
        ForEach(conflicts) { conflict in
            conflictRow(conflict)
        }
    }

    // MARK: Row

    @ViewBuilder
    private func conflictRow(_ conflict: RestoreConflict) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(entityLabel(conflict.entity).uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ThemeTokens.textSecondary)

            Text(conflict.title)
                .font(.headline)
                .foregroundStyle(ThemeTokens.textPrimary)

            VStack(alignment: .leading, spacing: 4) {
                summaryLine(label: t(en: "On device", ar: "على الجهاز"), value: conflict.localSummary)
                summaryLine(label: t(en: "In backup", ar: "في النسخة الاحتياطية"), value: conflict.backupSummary)
            }

            Picker("", selection: binding(for: conflict.id)) {
                Text(t(en: "Keep on device", ar: "الاحتفاظ بنسخة الجهاز")).tag(ConflictResolution.keepLocal)
                Text(t(en: "Use backup", ar: "استخدام النسخة الاحتياطية")).tag(ConflictResolution.useBackup)
            }
            .pickerStyle(.menu)
            .accessibilityLabel(Text(conflict.title))
        }
        .padding(.vertical, 4)
    }

    private func summaryLine(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label + ":")
                .font(.caption)
                .foregroundStyle(ThemeTokens.textSecondary)
            Text(value)
                .font(.caption)
                .foregroundStyle(ThemeTokens.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Actions

    private func binding(for id: UUID) -> Binding<ConflictResolution> {
        Binding(
            get: { selected.contains(id) ? .useBackup : .keepLocal },
            set: { if $0 == .useBackup { selected.insert(id) } else { selected.remove(id) } }
        )
    }

    // MARK: Localization (bilingual MSA Arabic + English)

    /// The app is localized via `Localizable.strings`, but this SEC-05 screen ships its copy inline so the
    /// whole feature lives in one file. Copy is selected by the user's preferred language; Arabic is MSA.
    private func entityLabel(_ entity: RestoreEntity) -> String {
        switch entity {
        case .account:     return t(en: "Account", ar: "حساب")
        case .transaction: return t(en: "Transaction", ar: "معاملة")
        }
    }

    private var isArabic: Bool {
        (Locale.preferredLanguages.first ?? "en").hasPrefix("ar")
    }

    private func t(en: String, ar: String) -> String { isArabic ? ar : en }
}
