import SwiftUI

/// Keep the amount aligned with its peers until the name or value needs the full row.
struct PlanningValueRow<Label: View, Value: View>: View {
    var icon: MuscatIcon? = nil
    @ViewBuilder var label: Label
    @ViewBuilder var value: Value

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: ThemeTokens.spaceSM) {
                heading
                Spacer(minLength: 0)
                value
            }
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                heading
                value.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var heading: some View {
        if let icon {
            HStack(spacing: ThemeTokens.spaceSM) {
                icon.accessibilityHidden(true)
                label
            }
        } else {
            label
        }
    }
}
