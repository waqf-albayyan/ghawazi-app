// Reusable label that flags a transaction's settlement status (e.g. a reversal) in lists and detail.
import SwiftUI

/// Marks reversals and preserved historical non-movements; ordinary posted rows stay quiet.
///
/// The visual mapping lives in a pure `descriptor(for:)` so the status → pill decision is
/// unit-testable without rendering SwiftUI.
struct StatusPill: View {
    let status: TransactionStatus

    var body: some View {
        if let descriptor = Self.descriptor(for: status) {
            Label(descriptor.text, systemImage: descriptor.icon)
                .labelStyle(.titleAndIcon)
                .font(ThemeTokens.fontSubheadline.weight(.medium))
                .foregroundStyle(ThemeTokens.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(descriptor.accessibilityLabel)
        }
    }

    /// What a pill shows for a given status; ordinary posted rows return nil.
    struct Descriptor: Equatable {
        let text: String
        let icon: String
        let accessibilityLabel: String
    }

    static func descriptor(for status: TransactionStatus) -> Descriptor? {
        switch status {
        case .posted:
            return nil
        case .unpaid:
            return Descriptor(text: String(localized: "Pending payment"), icon: "clock", accessibilityLabel: String(localized: "Pending payment — no settled movement"))
        case .declined:
            return Descriptor(text: String(localized: "Declined"), icon: "xmark.circle", accessibilityLabel: String(localized: "Declined — no money moved"))
        case .reversed:
            return Descriptor(
                text: String(localized: "Reversed"),
                icon: "arrow.uturn.backward",
                accessibilityLabel: String(localized: "Reversed — an earlier transaction was undone")
            )
        }
    }
}

// MARK: - Previews

#Preview("Status pills") {
    VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
        ForEach(TransactionStatus.allCases, id: \.self) { status in
            HStack(spacing: ThemeTokens.spaceMD) {
                Text(status.rawValue.capitalized)
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .frame(width: 80, alignment: .leading)
                StatusPill(status: status)
                Spacer()
            }
        }
    }
    .padding(ThemeTokens.spaceLG)
    .background(ThemeTokens.backgroundPrimary)
}
