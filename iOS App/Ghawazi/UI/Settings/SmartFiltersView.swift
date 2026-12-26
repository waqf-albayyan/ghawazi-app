// Advanced (#109): saved smart-filter views — list, build, and preview a reusable transaction filter.
import SwiftUI

struct SmartFiltersView: View {
    @ObservedObject var store: SmartFilterStore
    let repository: any TransactionRepository
    // ST-03: no `= SampleData.categories` default — a real mount must pass the user's actual category
    // catalog; defaulting to sample data here previously meant a forgotten call site would silently
    // filter/save against decoy categories instead of failing to compile.
    let categories: [Category]

    @State private var readFailed = false
    @State private var showingEditor = false

    var body: some View {
        Form {
            if readFailed {
                LedgerReadFailure { readFailed = !store.retryLoad() }
            } else {
                savedFilters
            }

            Section {
                Button("New filter") { showingEditor = true }
                    .disabled(readFailed)
            }
        }
        .onAppear { readFailed = !store.retryLoad() }
        .navigationTitle("Smart filters")
        .sheet(isPresented: $showingEditor) {
            NavigationStack {
                SmartFilterEditorView(categories: categories, store: store, readFailed: $readFailed) { filter in
                    readFailed = !store.save(filter)
                    if !readFailed { showingEditor = false }
                }
            }
        }
    }

    private var savedFilters: some View {
        Section {
            ForEach(store.filters) { filter in
                NavigationLink {
                    SmartFilterResultsView(filter: filter, repository: repository, categories: categories)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(filter.name).font(ThemeTokens.fontBodyMedium)
                        Text(summary(filter)).font(ThemeTokens.fontFootnote).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { offsets in offsets.map { store.filters[$0] }.forEach(store.remove) }
        } header: {
            Text("Saved views")
        } footer: {
            if store.filters.isEmpty {
                Text("Save a filter — e.g. dining over OMR 10 — to reopen it with one tap.")
            }
        }
    }

    private func summary(_ filter: SmartFilter) -> String {
        var parts: [String] = []
        if let d = filter.direction { parts.append(d == .debit ? String(localized: "Debit") : String(localized: "Credit")) }
        if filter.uncategorizedOnly { parts.append(String(localized: "Uncategorized")) }
        else if let cid = filter.categoryId, let c = categories.first(where: { $0.id == cid }) { parts.append(c.localizedName()) }
        if let needle = filter.searchText, !needle.isEmpty { parts.append("“\(needle)”") }
        return parts.isEmpty ? String(localized: "All transactions") : parts.joined(separator: " · ")
    }
}

/// Builds a `SmartFilter` from form fields. Money bounds are entered as decimal text and parsed into
/// integer minor units for OMR (the 3-decimal home currency), never stored as a Double.
struct SmartFilterEditorView: View {
    var categories: [Category]
    @ObservedObject var store: SmartFilterStore
    @Binding var readFailed: Bool
    var onSave: (SmartFilter) -> Void

    @State private var name = ""
    @State private var searchText = ""
    @State private var directionFilter: DirectionChoice = .any
    @State private var categoryId: UUID?
    @State private var uncategorizedOnly = false
    @State private var minAmountText = ""
    @State private var maxAmountText = ""
    @State private var maxConfidence: ConfidenceChoice = .any

    enum DirectionChoice: Hashable { case any, debit, credit }
    enum ConfidenceChoice: Hashable { case any, low, medium }

    var body: some View {
        Form {
            Section("Name") {
                TextField("Filter name", text: $name)
            }
            Section("Match") {
                TextField("Search merchant or note", text: $searchText)
                Picker("Direction", selection: $directionFilter) {
                    Text("Any").tag(DirectionChoice.any)
                    Text("Debit").tag(DirectionChoice.debit)
                    Text("Credit").tag(DirectionChoice.credit)
                }
                Toggle("Uncategorized only", isOn: $uncategorizedOnly)
                if !uncategorizedOnly {
                    Picker("Category", selection: $categoryId) {
                        Text("Any").tag(UUID?.none)
                        ForEach(categories) { c in
                            Text(c.localizedName()).tag(UUID?.some(c.id))
                        }
                    }
                }
                Picker("Confidence at most", selection: $maxConfidence) {
                    Text("Any").tag(ConfidenceChoice.any)
                    Text("Medium").tag(ConfidenceChoice.medium)
                    Text("Low").tag(ConfidenceChoice.low)
                }
            }
            Section {
                TextField("Min amount (OMR)", text: $minAmountText)
                    .keyboardType(.decimalPad)
                    .numericFieldAlignment()
                TextField("Max amount (OMR)", text: $maxAmountText)
                    .keyboardType(.decimalPad)
                    .numericFieldAlignment()
            } header: {
                Text("Amount range")
            } footer: {
                if amountRangeInverted {
                    Text("Min can't be larger than max.")
                        .foregroundStyle(ThemeTokens.semanticDebit)
                } else {
                    Text("Amounts are in OMR. Leave blank for no bound.")
                }
            }
            Section {
                if readFailed { LedgerReadFailure { readFailed = !store.retryLoad() } }
                Button("Save filter") { onSave(build()) }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || amountRangeInverted)
            }
        }
        .navigationTitle("New filter")
        .keyboardDismissToolbar()
    }

    /// True when both bounds parse and min exceeds max — a filter that could never match.
    private var amountRangeInverted: Bool {
        guard let minMinor = SmartFilterEditorView.minor(from: minAmountText),
              let maxMinor = SmartFilterEditorView.minor(from: maxAmountText) else { return false }
        return minMinor > maxMinor
    }

    private func build() -> SmartFilter {
        let minMinor = SmartFilterEditorView.minor(from: minAmountText)
        let maxMinor = SmartFilterEditorView.minor(from: maxAmountText)
        return SmartFilter(
            name: name.trimmingCharacters(in: .whitespaces),
            searchText: searchText.trimmingCharacters(in: .whitespaces).isEmpty ? nil : searchText,
            direction: directionFilter == .debit ? .debit : (directionFilter == .credit ? .credit : nil),
            categoryId: uncategorizedOnly ? nil : categoryId,
            uncategorizedOnly: uncategorizedOnly,
            maxConfidenceLevel: maxConfidence == .low ? .low : (maxConfidence == .medium ? .medium : nil),
            minAmountMinor: minMinor,
            maxAmountMinor: maxMinor,
            amountCurrency: (minMinor != nil || maxMinor != nil) ? .omr : nil
        )
    }

    /// Parse an OMR decimal string into minor units, or nil when blank/invalid. Reuses `Money` so the
    /// 3-decimal scale is honored exactly (never a Double).
    static func minor(from text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return (try? Money(decimalString: trimmed, currency: .omr))?.amountMinor
    }
}

/// Renders the transactions that match a saved filter — the "open this view" destination.
struct SmartFilterResultsView: View {
    let filter: SmartFilter
    let repository: any TransactionRepository
    var categories: [Category]

    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var read = LedgerReadState<[Transaction]>()
    @State private var attempt = 0

    var body: some View {
        List {
            if read.phase == .loading {
                ProgressView()
            } else if read.current == nil {
                LedgerReadFailure(lastSuccess: read.lastSuccess) { attempt += 1 }
            } else if read.phase == .empty {
                Text("No transactions match this filter.")
                    .foregroundStyle(.secondary)
            } else if let matches = read.current {
                ForEach(matches) { tx in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tx.merchantName ?? String(localized: "Unknown merchant"))
                            .font(ThemeTokens.fontBodyMedium)
                        Text(tx.amount.displayString())
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(tx.isTransfer ? ThemeTokens.textSecondary
                                             : (tx.isDebit ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit))
                    }
                    // A11Y: a plain VStack row (no Button/NavigationLink to auto-combine it) would otherwise
                    // read as two separate VoiceOver stops -- merchant name, then amount.
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .muscatPage()
        .navigationTitle(filter.name)
        .task(id: attempt) {
            await read.reload(scope: LedgerReadScope(environment: env), isEmpty: \.isEmpty) {
                let all = try await repository.fetchAll()
                return filter.apply(to: all).sorted { $0.date > $1.date }
            }
        }
    }
}

#Preview {
    NavigationStack {
        SmartFiltersView(store: SmartFilterStore(), repository: AppEnvironment.preview().repository, categories: SampleData.categories)
    }
}
