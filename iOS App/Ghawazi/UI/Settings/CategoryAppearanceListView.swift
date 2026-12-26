// S17 — task 97: per-category icon/color editor.
//
// Lists the (top-level) categories and lets the user assign each a custom SF Symbol + color from a
// curated, in-brand-friendly palette. Overrides persist in `CategoryAppearanceStore` (a side map keyed by
// category UUID), so nothing in the seeded category set or the persistence layer changes. RTL-correct via
// standard SwiftUI; flat styling.
import SwiftUI

struct CategoryAppearanceListView: View {
    @EnvironmentObject private var store: CategoryAppearanceStore
    @EnvironmentObject private var appearance: AppearanceSettings
    let categories: [Category]

    private var topLevel: [Category] { categories.filter { $0.isTopLevel } }

    var body: some View {
        List {
            ForEach(topLevel) { category in
                NavigationLink {
                    CategoryAppearanceEditorView(category: category)
                } label: {
                    HStack(spacing: ThemeTokens.spaceMD) {
                        let override = store.appearance(for: category.id)
                        // S8: fall back to the category's sensible default icon instead of a generic tag.
                        Image(systemName: override?.symbolName ?? category.defaultIconName)
                            .foregroundStyle(override?.color ?? ThemeTokens.textSecondary)
                            .frame(width: 28)
                        Text(category.localizedName())
                    }
                }
            }
        }
        .muscatPage()
        .navigationTitle("Category icons & colors")
    }
}

/// Editor for one category's icon + color, plus a reset.
struct CategoryAppearanceEditorView: View {
    @EnvironmentObject private var store: CategoryAppearanceStore
    @EnvironmentObject private var appearance: AppearanceSettings
    let category: Category

    private var current: CategoryAppearance { store.appearance(for: category.id) ?? CategoryAppearance() }

    private let iconColumns = [GridItem(.adaptive(minimum: 48), spacing: ThemeTokens.spaceSM)]
    private let colorColumns = [GridItem(.adaptive(minimum: 44), spacing: ThemeTokens.spaceMD)]

    var body: some View {
        Form {
            Section("Icon") {
                LazyVGrid(columns: iconColumns, spacing: ThemeTokens.spaceSM) {
                    ForEach(CategoryAppearance.iconChoices, id: \.self) { symbol in
                        iconCell(symbol)
                    }
                }
                .padding(.vertical, ThemeTokens.spaceXS)
            }

            Section("Color") {
                LazyVGrid(columns: colorColumns, spacing: ThemeTokens.spaceMD) {
                    ForEach(CategoryAppearance.colorChoices, id: \.self) { hex in
                        colorCell(hex)
                    }
                }
                .padding(.vertical, ThemeTokens.spaceXS)
            }

            if !current.isEmpty {
                Section {
                    Button("Reset to default", role: .destructive) {
                        guard store.clear(category.id) else { return }
                        HapticFeedback.play(.lightImpact, enabled: appearance.hapticsEnabled)
                    }
                }
            }
        }
        .navigationTitle(category.localizedName())
    }

    @ViewBuilder
    private func iconCell(_ symbol: String) -> some View {
        let selected = current.symbolName == symbol
        Button {
            var next = current; next.symbolName = selected ? nil : symbol
            guard store.set(next, for: category.id) else { return }
            HapticFeedback.play(.selection, enabled: appearance.hapticsEnabled)
        } label: {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 44, height: 44)
                .foregroundStyle(selected ? Color.white : ThemeTokens.textPrimary)
                .background(selected ? (current.color ?? ThemeTokens.brand) : ThemeTokens.surface)
                .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.cornerSM, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(symbol)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func colorCell(_ hex: UInt32) -> some View {
        let selected = current.colorHex == hex
        Button {
            var next = current; next.colorHex = selected ? nil : hex
            guard store.set(next, for: category.id) else { return }
            HapticFeedback.play(.selection, enabled: appearance.hapticsEnabled)
        } label: {
            Circle()
                .fill(Color(hex: hex))
                .frame(width: 36, height: 36)
                .overlay(
                    Circle().stroke(ThemeTokens.textPrimary, lineWidth: selected ? 3 : 0)
                )
                .overlay(Circle().stroke(ThemeTokens.separator, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(String(format: "#%06X", hex)))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

#Preview {
    NavigationStack {
        CategoryAppearanceListView(categories: SampleData.categories)
            .environmentObject(CategoryAppearanceStore())
            .environmentObject(AppearanceSettings())
    }
}
