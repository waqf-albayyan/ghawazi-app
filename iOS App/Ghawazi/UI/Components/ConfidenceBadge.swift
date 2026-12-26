// Reusable badge that marks a transaction's parse confidence (low/medium) in lists and detail.
import SwiftUI

/// Keep high confidence silent and let the list give low confidence an actionable label.
struct ConfidenceBadge: View {
    let level: ConfidenceLevel
    var inList = false

    var body: some View {
        if let descriptor = Self.descriptor(for: level) {
            let title = inList
                ? (descriptor.isProminent ? String(localized: "Needs review")
                   : String(localized: "list.confidence.medium", defaultValue: "Medium confidence"))
                : String(localized: String.LocalizationValue(descriptor.text))
            Label(title, systemImage: descriptor.icon)
                .labelStyle(.titleAndIcon)
                .font(ThemeTokens.fontSubheadline.weight(descriptor.isProminent ? .medium : .regular))
                .foregroundStyle(descriptor.isProminent ? ThemeTokens.warningText : ThemeTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(descriptor.accessibilityLabel)
        }
    }

    /// What a badge shows for a given level, or `nil` when no badge should appear (`.high`).
    /// Pure value type with no SwiftUI/Color members so the mapping is cheap to unit-test.
    struct Descriptor: Equatable {
        let text: String
        let icon: String
        let accessibilityLabel: String
        /// Only low confidence uses the warning colour.
        let isProminent: Bool
    }

    static func descriptor(for level: ConfidenceLevel) -> Descriptor? {
        switch level {
        case .high:
            return nil
        case .medium:
            return Descriptor(
                text: "Medium",
                icon: "circle.bottomhalf.filled",
                accessibilityLabel: String(localized: "Medium confidence — tap to inspect"),
                isProminent: false
            )
        case .low:
            return Descriptor(
                text: "Low",
                icon: "exclamationmark.triangle.fill",
                accessibilityLabel: String(localized: "Low confidence — tap to review"),
                isProminent: true
            )
        }
    }
}

// MARK: - Previews

#Preview("Badges") {
    VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
        ForEach(ConfidenceLevel.allCases, id: \.self) { level in
            HStack(spacing: ThemeTokens.spaceMD) {
                Text(level.rawValue.capitalized)
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .frame(width: 80, alignment: .leading)
                ConfidenceBadge(level: level)
                Spacer()
            }
        }
    }
    .padding(ThemeTokens.spaceLG)
    .background(ThemeTokens.backgroundPrimary)
}
