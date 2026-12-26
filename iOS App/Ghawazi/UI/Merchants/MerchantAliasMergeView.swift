// Task 49 UI — manage user merchant-alias merges. Pick two or more merchant names, choose the canonical
// display name, and merge. Existing merges are listed and removable. Flat brand surfaces, no gradients.
import SwiftUI

struct MerchantAliasMergeView: View {
    /// All distinct merchant display names currently in the data (canonical, from MerchantInsights).
    let merchants: [String]
    @ObservedObject var store: MerchantAliasStore

    // Preserve the user's selection order so merge sources aren't reordered by Set hashing.
    @State private var selected: [String] = []
    @State private var canonical: String = ""
    // Auto-fill the canonical only on the very first selection; never silently repopulate
    // after the user has cleared or edited the field.
    @State private var didAutofill: Bool = false

    private var canMerge: Bool {
        selected.count >= 2 && !canonical.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Group {
            // UI-N: merchants only ever comes from the user's own transaction history — with none yet
            // (or no merchant-bearing transactions), there's nothing to merge and the picker/merge-list
            // below would render as a permanently-empty section instead of explaining why.
            if merchants.isEmpty && store.sortedAliases.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "merchantAlias.empty.title", defaultValue: "No merchants yet", comment: "Empty state title on Merge merchants when there are no merchant names to merge"), systemImage: "person.2.slash")
                } description: {
                    Text(String(localized: "merchantAlias.empty.body", defaultValue: "Once you have transactions with merchant names, you can merge the ones that are really the same place.", comment: "Empty state body on Merge merchants when there are no merchant names to merge"))
                }
            } else {
                content
            }
        }
        .navigationTitle(String(localized: "Merge merchants"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var content: some View {
        List {
            Section {
                Text(String(localized: "Select two or more names that are really the same merchant, then choose how it should appear."))
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }

            Section(String(localized: "Merchants")) {
                ForEach(merchants, id: \.self) { name in
                    Button {
                        toggle(name)
                    } label: {
                        HStack {
                            Image(systemName: selected.contains(name) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(name) ? ThemeTokens.brand : ThemeTokens.textTertiary)
                                // Selection is shown only by the checkmark shape/colour; carry it to
                                // VoiceOver via the row's selected trait instead.
                                .accessibilityHidden(true)
                            Text(name).foregroundStyle(ThemeTokens.textPrimary)
                        }
                    }
                    .accessibilityAddTraits(selected.contains(name) ? .isSelected : [])
                }
            }

            if selected.count >= 2 {
                Section(String(localized: "Display as")) {
                    TextField(String(localized: "Canonical name"), text: $canonical)
                    Button(String(localized: "Merge")) { merge() }
                        .disabled(!canMerge)
                        .foregroundStyle(canMerge ? ThemeTokens.brand : ThemeTokens.textTertiary)
                }
            }

            if !store.sortedAliases.isEmpty {
                Section(String(localized: "Your merges")) {
                    ForEach(store.sortedAliases) { alias in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(alias.canonical)
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.textPrimary)
                            Text(String(format: String(localized: "%d merged names"), alias.foldedSources.count))
                                .font(ThemeTokens.fontCaption)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                    .onDelete { offsets in
                        let toRemove = offsets.map { store.sortedAliases[$0] }
                        toRemove.forEach(store.remove)
                    }
                }
            }
        }
        .muscatPage()
    }

    private func toggle(_ name: String) {
        if let idx = selected.firstIndex(of: name) { selected.remove(at: idx) } else { selected.append(name) }
        // Pre-fill the canonical with the first selected name as a sensible default,
        // but only once: don't repopulate after the user has cleared or edited it.
        if !didAutofill, let first = selected.first {
            canonical = first
            didAutofill = true
        }
    }

    private func merge() {
        store.merge(sources: selected, into: canonical)
        selected.removeAll()
        canonical = ""
        didAutofill = false
    }
}
