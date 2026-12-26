// Category/subcategory picker for assigning or recategorizing a transaction.
import SwiftUI

/// One direction's worth of categories, for a picker section. Pure value type so the grouping is
/// unit-testable without rendering.
struct CategoryGroup: Identifiable, Equatable {
    let direction: CategoryDirection
    let items: [Category]
    var id: CategoryDirection { direction }
}

/// A grouped, bilingual category picker. The caller injects the frozen category list (a real category
/// store arrives later); selecting a row calls `onSelect` with the category id, or `nil` to clear.
/// Top-level only for now — the v0.0.2 tree is flat — but `groups(from:)` already ignores any
/// subcategory rows so a later two-level tree won't accidentally list children at the top.
struct CategoryPickerView: View {
    let categories: [Category]
    let selectedId: UUID?
    let onSelect: (UUID?) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    selectableRow(title: String(localized: "No category"), isSelected: selectedId == nil) {
                        onSelect(nil)
                        dismiss()
                    }
                }
                ForEach(Self.groups(from: categories)) { group in
                    Section(Self.title(for: group.direction)) {
                        ForEach(group.items) { category in
                            selectableRow(title: category.localizedName(), category: category, isSelected: category.id == selectedId) {
                                onSelect(category.id)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .muscatPage()
            .navigationTitle("Category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func selectableRow(title: String, category: Category? = nil, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                MuscatIcon(category: category)
                Text(title)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(ThemeTokens.brand)
                        .fontWeight(.semibold)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Pure grouping

    /// Top-level categories grouped by direction in a fixed order (expense → income → transfer),
    /// alphabetized by localized name within each group. Empty groups are omitted.
    static func groups(from categories: [Category], locale: Locale = .current) -> [CategoryGroup] {
        let order: [CategoryDirection] = [.expense, .income, .transfer]
        return order.compactMap { direction in
            let items = categories
                .filter { $0.isTopLevel && $0.direction == direction }
                .sorted {
                    $0.localizedName(locale: locale)
                        .localizedCaseInsensitiveCompare($1.localizedName(locale: locale)) == .orderedAscending
                }
            return items.isEmpty ? nil : CategoryGroup(direction: direction, items: items)
        }
    }

    static func title(for direction: CategoryDirection) -> String {
        switch direction {
        case .expense:  return String(localized: "Expenses")
        case .income:   return String(localized: "Income")
        case .transfer: return String(localized: "Transfers")
        }
    }
}

// MARK: - Previews

#Preview("Light") {
    CategoryPickerView(
        categories: SampleData.categories,
        selectedId: SampleData.catGroceryId,
        onSelect: { _ in }
    )
    .preferredColorScheme(.light)
}

#Preview("Dark") {
    CategoryPickerView(
        categories: SampleData.categories,
        selectedId: nil,
        onSelect: { _ in }
    )
    .preferredColorScheme(.dark)
}
