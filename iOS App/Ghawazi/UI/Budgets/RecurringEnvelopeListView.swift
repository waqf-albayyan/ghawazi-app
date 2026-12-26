// FEAT-002 (NF-054) — the FREE budgeting-lite surface: user-defined recurring spending envelopes with a
// per-period cap and a live progress bar. Reuses the deterministic `EnvelopeScheduler.progress(for:)`
// engine. Deliberately distinct from the premium Budgets subsystem — this must never be premium-gated.
import SwiftUI

struct RecurringEnvelopeListView: View {
    @ObservedObject var store: RecurringEnvelopeStore
    let repository: any TransactionRepository
    let categories: [Category]

    @Environment(\.locale) private var locale
    @State private var transactions: [Transaction] = []
    @State private var showAdd = false
    @State private var editing: RecurringEnvelope?
    private let scheduler = EnvelopeScheduler()

    var body: some View {
        List {
            Section {
                if store.envelopes.isEmpty {
                    Text("No envelopes yet. Add one to cap a category of spending each period.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    ForEach(store.envelopes) { envelope in
                        Button { editing = envelope } label: { envelopeRow(envelope) }
                            .buttonStyle(.plain)
                    }
                    .onDelete { idx in idx.map { store.envelopes[$0] }.forEach(store.remove) }
                }
            } footer: {
                Text("A simple, free spending cap per period — a lighter alternative to the full budgets subsystem. Optionally scope an envelope to one category.")
            }
        }
        .muscatPage()
        .navigationTitle(Text("Spending envelopes"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel(Text("Add envelope"))
            }
        }
        .task { await loadTransactions() }
        .refreshable { await loadTransactions() }
        .sheet(isPresented: $showAdd) {
            RecurringEnvelopeEditView(store: store, categories: categories)
        }
        .sheet(item: $editing) { envelope in
            RecurringEnvelopeEditView(store: store, categories: categories, existing: envelope)
        }
    }

    @ViewBuilder private func envelopeRow(_ envelope: RecurringEnvelope) -> some View {
        let progress = scheduler.progress(for: envelope, transactions: transactions)
        let category = categories.first { $0.id == envelope.categoryId }
        let icon = category.map { MuscatIcon(category: $0) } ?? MuscatIcon(systemName: "envelope", tone: .honey)
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            PlanningValueRow(icon: icon) {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(envelope.name).font(ThemeTokens.fontBodyMedium).foregroundStyle(ThemeTokens.textPrimary)
                    Text(envelope.period.displayName(locale: locale))
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            } value: {
                VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                    CurrencyAmount(progress.committed, symbolHeight: 14)
                        .font(ThemeTokens.fontBodyMedium.weight(.semibold))
                        .foregroundStyle(progress.isOverBudget ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
                    CurrencyAmount(envelope.target, prefix: "/ ", symbolHeight: 12)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
            // Progress meter (basis points → fraction). Over-budget turns the bar the expense color.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(ThemeTokens.textTertiary.opacity(0.18))
                    Capsule()
                        .fill(progress.isOverBudget ? ThemeTokens.selectedDebit : ThemeTokens.brand)
                        .frame(width: geo.size.width * CGFloat(progress.progressBasisPoints) / 10_000)
                }
            }
            .frame(height: 6)
            .accessibilityLabel(Text("\(envelope.name), \(progress.progressBasisPoints / 100) percent of cap used"))
        }
        .listRowDensity()
    }

    private func loadTransactions() async {
        transactions = (try? await repository.fetch(query: TransactionQuery())) ?? []
    }
}

/// Add/edit an envelope: name, per-period cap, period, optional category, rollover policy. FREE.
struct RecurringEnvelopeEditView: View {
    @ObservedObject var store: RecurringEnvelopeStore
    let categories: [Category]
    var existing: RecurringEnvelope?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @State private var name = ""
    @State private var amountText = ""
    @State private var currency: Currency = .omr
    @State private var period: EnvelopePeriod = .monthly
    @State private var categoryId: UUID?
    @State private var rollover: EnvelopeRolloverPolicy = .none
    @State private var invalid = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Groceries)", text: $name)
                    HStack {
                        Text("Cap per period")
                        Spacer()
                        TextField("0", text: $amountText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    Picker("Resets", selection: $period) {
                        ForEach(EnvelopePeriod.allCases) { p in Text(p.displayName(locale: locale)).tag(p) }
                    }
                    if invalid {
                        Text("Enter a name and a valid cap (up to \(currency.minorUnitScale) decimals).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
                Section {
                    Picker("Category (optional)", selection: $categoryId) {
                        Text("All spending").tag(UUID?.none)
                        ForEach(categories.filter { $0.direction == .expense }) { c in
                            Text(c.localizedName()).tag(Optional(c.id))
                        }
                    }
                    Picker("Rollover", selection: $rollover) {
                        ForEach(EnvelopeRolloverPolicy.allCases) { r in Text(r.displayName(locale: locale)).tag(r) }
                    }
                } footer: {
                    Text("Scope to one category to track just that spend, or leave on \u{201C}All spending\u{201D}. Rollover carries an unspent (or overspent) balance into the next period.")
                }
            }
            .navigationTitle(existing == nil ? Text("New envelope") : Text("Edit envelope"))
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
        guard let e = existing else { return }
        if name.isEmpty {
            name = e.name
            currency = e.target.currency
            amountText = e.target.decimalString
            period = e.period
            categoryId = e.categoryId
            rollover = e.rolloverPolicy
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = try? Money.parse(amountText, currency: currency).money, parsed.amountMinor > 0 else {
            invalid = true; return
        }
        store.upsert(RecurringEnvelope(
            id: existing?.id ?? UUID(),
            name: trimmed,
            target: parsed,
            period: period,
            categoryId: categoryId,
            rolloverPolicy: rollover,
            createdAt: existing?.createdAt ?? Date()
        ))
        dismiss()
    }
}
