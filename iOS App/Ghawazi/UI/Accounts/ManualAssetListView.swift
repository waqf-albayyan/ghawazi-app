// FEAT-001 — list + add/edit of user-entered non-cash assets (property, vehicle, equity, …). Feeds the
// net-worth picture and the zakatable base. FREE, deterministic, on-device (no market price fetch).
import SwiftUI

struct ManualAssetListView: View {
    @ObservedObject var store: ManualAssetStore
    var currency: Currency = .omr

    @Environment(\.locale) private var locale
    @State private var showAdd = false
    @State private var editing: ManualAsset?

    var body: some View {
        List {
            Section {
                if store.assets.isEmpty {
                    Text("No assets yet. Add property, a vehicle, investments, or anything you own of value.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    ForEach(store.assets) { asset in
                        Button { editing = asset } label: { assetRow(asset) }
                            .buttonStyle(.plain)
                    }
                    .onDelete { idx in idx.map { store.assets[$0] }.forEach(store.remove) }
                }
            } header: {
                if !store.assets.isEmpty {
                    let total = store.assets.totalValue(in: currency)
                    HStack {
                        Text("My assets")
                        Spacer()
                        CurrencyAmount(total, symbolHeight: 13)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                }
            } footer: {
                Text("Your own value estimates — Ghawazi never fetches a market price. Assets marked zakatable count toward your zakat base.")
            }
        }
        .muscatPage()
        .navigationTitle(Text("Assets"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel(Text("Add asset"))
            }
        }
        .sheet(isPresented: $showAdd) { ManualAssetEditView(store: store, defaultCurrency: currency) }
        .sheet(item: $editing) { asset in ManualAssetEditView(store: store, defaultCurrency: currency, existing: asset) }
    }

    @ViewBuilder private func assetRow(_ asset: ManualAsset) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(asset.name).foregroundStyle(ThemeTokens.textPrimary)
                Text(Self.typeLabel(asset.type, locale: locale) + (asset.isZakatable ? "" : " · non-zakatable"))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            Spacer()
            CurrencyAmount(asset.currentValue, symbolHeight: 14)
                .foregroundStyle(ThemeTokens.textPrimary)
        }
    }

    static func typeLabel(_ type: ManualAssetType, locale: Locale) -> String {
        let ar = locale.language.languageCode?.identifier == "ar"
        switch type {
        case .property:    return ar ? "عقار" : "Property"
        case .vehicle:     return ar ? "مركبة" : "Vehicle"
        case .equity:      return ar ? "أسهم واستثمارات" : "Investments"
        case .business:    return ar ? "حصة تجارية" : "Business"
        case .collectible: return ar ? "مقتنيات ثمينة" : "Collectible"
        case .other:       return ar ? "أخرى" : "Other"
        }
    }
}

/// Add/edit a manual asset: name, type, current value, optional note + zakatable override. FREE.
struct ManualAssetEditView: View {
    @ObservedObject var store: ManualAssetStore
    var defaultCurrency: Currency = .omr
    var existing: ManualAsset?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @State private var name = ""
    @State private var type: ManualAssetType = .property
    @State private var valueText = ""
    @State private var currency: Currency = .omr
    @State private var note = ""
    @State private var zakatableOverride: Bool?
    @State private var invalid = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Flat 4B, Land Cruiser)", text: $name)
                    Picker("Type", selection: $type) {
                        ForEach(ManualAssetType.allCases, id: \.self) { t in
                            Text(ManualAssetListView.typeLabel(t, locale: locale)).tag(t)
                        }
                    }
                    HStack {
                        Text("Current value")
                        Spacer()
                        TextField("0", text: $valueText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    if invalid {
                        Text("Enter a name and a valid value (up to \(currency.minorUnitScale) decimals).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
                Section {
                    TextField("Note (optional)", text: $note)
                    Toggle("Counts toward zakat", isOn: Binding(
                        get: { zakatableOverride ?? type.defaultZakatable },
                        set: { zakatableOverride = $0 }
                    ))
                } footer: {
                    Text("By default, investments and business/collectible holdings count toward zakat; property and vehicles don't. Override per asset if your situation differs.")
                }
            }
            .navigationTitle(existing == nil ? Text("New asset") : Text("Edit asset"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .keyboardDismissToolbar()
            .onAppear(perform: seed)
        }
    }

    private func seed() {
        if let a = existing, name.isEmpty {
            name = a.name
            type = a.type
            currency = a.currency
            valueText = a.currentValue.decimalString
            note = a.note ?? ""
            zakatableOverride = a.isZakatable
        } else if name.isEmpty {
            currency = defaultCurrency
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = try? Money.parse(valueText, currency: currency).money, parsed.amountMinor > 0 else {
            invalid = true; return
        }
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        store.upsert(ManualAsset(
            id: existing?.id ?? UUID(),
            name: trimmed,
            type: type,
            currentValue: parsed,
            note: n.isEmpty ? nil : n,
            isZakatable: zakatableOverride ?? type.defaultZakatable,
            valuedAt: Date(),
            createdAt: existing?.createdAt ?? Date()
        ))
        dismiss()
    }
}
