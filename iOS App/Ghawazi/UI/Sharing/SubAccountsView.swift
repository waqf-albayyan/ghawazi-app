// #119 Allowance / kids sub-accounts. A named pocket per family member with its own derived balance, a
// top-up/spend ledger, an optional recurring allowance (deterministic — proposes the due amount the
// user confirms), and an optional soft spending cap. Free tier — this is core tracking, no AI, offline,
// money in integer minor units (OMR is 3-decimal).
import SwiftUI

struct SubAccountsView: View {
    @ObservedObject var store: SharingStore
    @State private var creating = false

    private let engine = SharingEngine()
    private var active: [SubAccount] { store.subAccounts.filter { !$0.isArchived } }

    var body: some View {
        List {
            if active.isEmpty {
                ContentUnavailableView(
                    "No allowance accounts",
                    systemImage: "figure.2.and.child.holdinghands",
                    description: Text("Give each child a pocket: top it up, track spends, and set a weekly or monthly allowance.")
                )
            } else {
                ForEach(active) { sub in
                    NavigationLink {
                        SubAccountDetailView(store: store, subId: sub.id)
                    } label: {
                        SubAccountRow(sub: sub, due: engine.dueAllowance(for: sub))
                    }
                }
            }
        }
        .muscatPage()
        .sharingFeedback(store)
        .navigationTitle("Allowance accounts")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { creating = true } label: { Label("New pocket", systemImage: "plus") }
            }
        }
        .sheet(isPresented: $creating) { SubAccountEditView(store: store, existing: nil) }
    }
}

private struct SubAccountRow: View {
    let sub: SubAccount
    let due: Money?
    var body: some View {
        PlanningValueRow(icon: MuscatIcon(systemName: "wallet.pass", tone: .honey)) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(sub.name).font(ThemeTokens.fontBodyMedium)
                if due != nil {
                    Text("Allowance due").font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.brand)
                }
            }
        } value: {
            CurrencyAmount(sub.balance, symbolHeight: 14)
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(sub.balanceMinor < 0 ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }
}

// MARK: - Detail

struct SubAccountDetailView: View {
    @ObservedObject var store: SharingStore
    let subId: UUID

    @State private var topUpText = ""
    @State private var spendText = ""
    @State private var editing = false

    private let engine = SharingEngine()
    private var sub: SubAccount? { store.subAccounts.first { $0.id == subId } }

    var body: some View {
        Group {
            if let sub {
                List {
                    Section {
                        PlanningValueRow {
                            Text("Balance").foregroundStyle(ThemeTokens.textSecondary)
                        } value: {
                            CurrencyAmount(sub.balance, symbolHeight: 18).font(ThemeTokens.fontTitle3)
                                .foregroundStyle(sub.balanceMinor < 0 ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
                        }
                        if engine.isOverCap(sub) {
                            Label("Over the spending cap", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(ThemeTokens.warningText)
                                .font(ThemeTokens.fontSubheadline)
                        }
                    }

                    if let due = engine.dueAllowance(for: sub) {
                        Section {
                            Button {
                                store.confirmAllowance(subId: sub.id)
                            } label: {
                                PlanningValueRow {
                                    Label("Pay allowance", systemImage: "calendar.badge.plus")
                                } value: {
                                    CurrencyAmount(due, symbolHeight: 13).font(ThemeTokens.fontSubheadline)
                                }
                                .contentShape(Rectangle())
                            }
                        } footer: {
                            Text("Recorded as a top-up; the next one becomes due after the cadence.")
                        }
                    }

                    Section(header: Text("Top up")) {
                        amountField(text: $topUpText, currency: sub.currency, placeholder: "0.000") {
                            if addEntry(sign: 1, text: topUpText, currency: sub.currency) { topUpText = "" }
                        }
                    }
                    Section(header: Text("Record a spend")) {
                        amountField(text: $spendText, currency: sub.currency, placeholder: "0.000") {
                            if addEntry(sign: -1, text: spendText, currency: sub.currency) { spendText = "" }
                        }
                    }

                    Section(header: Text("Activity")) {
                        if sub.entries.isEmpty {
                            Text("No activity yet").foregroundStyle(ThemeTokens.textSecondary)
                        } else {
                            let sortedEntries = sortedEntries(sub.entries)
                            ForEach(sortedEntries) { entry in
                                SubAccountEntryRow(entry: entry, currency: sub.currency)
                            }
                            .onDelete { offsets in
                                offsets.map { sortedEntries[$0] }.forEach { store.removeSubAccountEntry($0.id, from: sub.id) }
                            }
                        }
                    }
                }
                .muscatPage()
                .sharingFeedback(store)
                .navigationTitle(sub.name)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit") { editing = true }
                    }
                }
                .keyboardDismissToolbar()
                .sheet(isPresented: $editing) { SubAccountEditView(store: store, existing: sub) }
            } else {
                ContentUnavailableView("Pocket not found", systemImage: "questionmark.folder")
            }
        }
    }

    @ViewBuilder
    private func amountField(text: Binding<String>, currency: Currency,
                            placeholder: String, onAdd: @escaping () -> Void) -> some View {
        HStack {
            TextField(placeholder, text: text).keyboardType(.decimalPad)
                .numericFieldAlignment()
                .moneyEntryAccessibility(text.wrappedValue, currency: currency)
            Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
            Button("Add", action: onAdd)
                .disabled((try? MoneyEntry.parse(text.wrappedValue, currency: currency).get()) == nil)
        }
        MoneyEntryFeedback(text: text.wrappedValue, currency: currency)
    }

    /// Deterministic, id-tiebroken ordering so equal-date entries sort identically
    /// across the rendered list and the `.onDelete` handler (Swift's `sort(by:)` is
    /// not guaranteed stable, so re-sorting could delete the wrong row).
    private func sortedEntries(_ entries: [SubAccountEntry]) -> [SubAccountEntry] {
        entries.sorted {
            $0.date != $1.date ? $0.date > $1.date : $0.id.uuidString > $1.id.uuidString
        }
    }

    private func addEntry(sign: Int64, text: String, currency: Currency) -> Bool {
        guard case let .success(money) = MoneyEntry.parse(text, currency: currency) else { return false }
        return store.addSubAccountEntry(SubAccountEntry(amountMinor: sign * money.amountMinor), to: subId) != nil
    }
}

private struct SubAccountEntryRow: View {
    let entry: SubAccountEntry
    let currency: Currency
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.amountMinor >= 0
                     ? (entry.isAllowance ? String(localized: "Allowance") : String(localized: "Top-up"))
                     : String(localized: "Spend"))
                    .font(ThemeTokens.fontSubheadline)
                Text(entry.date, style: .date).font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            Spacer()
            CurrencyAmount(Money(amountMinor: abs(entry.amountMinor), currency: currency),
                           prefix: entry.amountMinor >= 0 ? "+" : "−", symbolHeight: 13)
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(entry.amountMinor >= 0 ? ThemeTokens.selectedCredit : ThemeTokens.selectedDebit)
        }
        // A11Y: the "+"/"−" prefix passed to `CurrencyAmount` is a hand-formatted visual glyph, not
        // spoken text -- state the entry as one sentence via `Money.displayString` instead.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabelText)
    }

    private var accessibilityLabelText: String {
        let kind = entry.amountMinor >= 0
            ? (entry.isAllowance ? String(localized: "Allowance") : String(localized: "Top-up"))
            : String(localized: "Spend")
        let amount = Money(amountMinor: abs(entry.amountMinor), currency: currency).displayString(showCode: true)
        return "\(kind), \(amount)"
    }
}

// MARK: - Create / edit a pocket

struct SubAccountEditView: View {
    @ObservedObject var store: SharingStore
    let existing: SubAccount?

    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var hasAllowance = false
    @State private var allowanceText = ""
    @State private var cadence: AllowanceSchedule.Cadence = .weekly
    @State private var hasCap = false
    @State private var capText = ""

    private var currency: Currency { existing?.currency ?? .omr }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name (e.g. Sara)", text: $name) }

                Section {
                    Toggle("Recurring allowance", isOn: $hasAllowance)
                    if hasAllowance {
                        HStack {
                            TextField("0.000", text: $allowanceText).keyboardType(.decimalPad)
                                .numericFieldAlignment()
                                .accessibilityLabel("Recurring allowance")
                                .moneyEntryAccessibility(allowanceText, currency: currency)
                            Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                        }
                        MoneyEntryFeedback(text: allowanceText, currency: currency, showWhenEmpty: true)
                        Picker("Cadence", selection: $cadence) {
                            Text("Weekly").tag(AllowanceSchedule.Cadence.weekly)
                            Text("Monthly").tag(AllowanceSchedule.Cadence.monthly)
                        }
                    }
                } header: { Text("Allowance") }

                Section {
                    Toggle("Spending cap", isOn: $hasCap)
                    if hasCap {
                        HStack {
                            TextField("0.000", text: $capText).keyboardType(.decimalPad)
                                .numericFieldAlignment()
                                .accessibilityLabel("Spending cap")
                                .moneyEntryAccessibility(capText, currency: currency)
                            Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                        }
                        MoneyEntryFeedback(text: capText, currency: currency, showWhenEmpty: true)
                    }
                } header: {
                    Text("Cap")
                } footer: {
                    Text("A soft warning when the pocket runs past the cap — never a hard block.")
                }

                if existing != nil {
                    Section {
                        Button("Delete pocket", role: .destructive) {
                            if let existing, store.removeSubAccount(existing) { dismiss() }
                        }
                    }
                }
            }
            .sharingFeedback(store)
            .navigationTitle(existing == nil ? "New pocket" : "Edit pocket")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!canSave)
                }
            }
            .keyboardDismissToolbar()
            .onAppear(perform: loadExisting)
        }
    }

    private func loadExisting() {
        guard let existing, name.isEmpty else { return }
        name = existing.name
        if let a = existing.allowance {
            hasAllowance = true
            allowanceText = Money(amountMinor: a.amountMinor, currency: existing.currency).decimalString
            cadence = a.cadence
        }
        if let cap = existing.spendingCapMinor {
            hasCap = true
            capText = Money(amountMinor: cap, currency: existing.currency).decimalString
        }
    }

    private var limits: SubAccountLimits? {
        SubAccountLimits(allowance: hasAllowance ? allowanceText : nil,
                         cap: hasCap ? capText : nil, currency: currency)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && limits != nil && store.failure == nil
    }

    private func save() {
        guard let limits, canSave else { return }
        var sub = existing ?? SubAccount(name: name, currency: currency)
        sub.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if store.upsertSubAccount(limits.applying(to: sub, cadence: cadence)) { dismiss() }
    }
}
