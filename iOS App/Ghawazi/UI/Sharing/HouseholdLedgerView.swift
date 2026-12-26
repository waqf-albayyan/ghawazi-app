import SwiftUI
import Foundation

struct HouseholdLedgerView: View {
    @ObservedObject var store: SharingStore

    @State private var creating = false
    @State private var selected: Household?
    private var activeHouseholds: [Household] { store.households.filter { !$0.isArchived } }

    var body: some View {
        householdList
        .sharingFeedback(store)
        .navigationTitle("Household ledger")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { creating = true } label: { Label("New household", systemImage: "plus") }
            }
        }
        .sheet(isPresented: $creating) { HouseholdEditView(store: store, existing: nil) }
        .sheet(item: $selected) { household in HouseholdDetailView(store: store, householdId: household.id) }
    }

    /// The full local household set (including archived) encoded as JSON — the export payload.
    private var exportJSON: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(store.households)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private var householdList: some View {
        List {
            Section {
                Label("This household ledger is stored on this device.",
                      systemImage: "icloud.slash")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }

            if activeHouseholds.isEmpty {
                Section {
                    ContentUnavailableView(
                        "No households yet",
                        systemImage: "house",
                        description: Text("Track shared expenses for a home — who paid for what — and settle up evenly.")
                    )
                }
            } else {
                ForEach(activeHouseholds) { household in
                    Button { selected = household } label: { HouseholdRow(store: store, household: household) }
                        .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    offsets.map { activeHouseholds[$0] }.forEach { store.removeHousehold($0) }
                }
            }
            if !store.households.isEmpty, let json = exportJSON {
                ShareLink(item: json,
                          preview: SharePreview("Households export")) {
                    Label("Export households (JSON)", systemImage: "square.and.arrow.up")
                }
            }
        }
        .muscatPage()
    }
}

private struct HouseholdRow: View {
    @ObservedObject var store: SharingStore
    let household: Household

    private var entryCount: Int { store.entries(for: household.id).count }

    var body: some View {
        HStack(spacing: ThemeTokens.spaceSM) {
            MuscatIcon(systemName: "house", tone: .mint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(household.name).font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text("\(household.members.count) people · \(entryCount) entries")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            Spacer()
            // RTL-2: chevron.forward mirrors under RTL (app convention — see InsightsView.swift comment);
            // chevron.right does not.
            Image(systemName: "chevron.forward")
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textSecondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }
}

// MARK: - Create / edit a household

struct HouseholdEditView: View {
    @ObservedObject var store: SharingStore
    let existing: Household?

    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var members: [SplitParticipant] = []
    @State private var showContactPicker = false

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Household name", text: $name) }

                Section {
                    ForEach($members) { $member in
                        if member.isMe {
                            Label(member.displayName, systemImage: "person.crop.circle.fill")
                                .foregroundStyle(ThemeTokens.brand)
                        } else if member.contactIdentifier != nil {
                            Text(member.displayName)
                        } else {
                            TextField("Name", text: $member.name)
                        }
                    }
                    .onDelete { members.remove(atOffsets: $0) }

                    Button { addMe() } label: { Label("Add me", systemImage: "person.crop.circle") }
                        .disabled(members.contains { $0.isMe })
                    Button { members.append(SplitParticipant(name: "")) } label: {
                        Label("Add person", systemImage: "person.badge.plus")
                    }
                    Button { showContactPicker = true } label: {
                        Label("Add from Contacts", systemImage: "person.crop.circle.badge.plus")
                    }
                } header: {
                    Text("People")
                }
            }
            .sharingFeedback(store)
            .navigationTitle(existing == nil ? "New household" : "Edit household")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!canSave)
                }
            }
            .sheet(isPresented: $showContactPicker) {
                ContactPicker { contactName, identifier in
                    members.append(SplitParticipant(name: contactName, contactIdentifier: identifier))
                }
            }
            .onAppear(perform: loadExisting)
        }
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !members.isEmpty
    }

    private func addMe() {
        members.append(SplitParticipant(name: String(localized: "Me"), isMe: true))
    }

    private func loadExisting() {
        guard let existing, members.isEmpty, name.isEmpty else { return }
        name = existing.name
        members = existing.members
    }

    private func save() {
        let household = Household(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespaces),
            members: members,
            isArchived: existing?.isArchived ?? false,
            createdAt: existing?.createdAt ?? Date()
        )
        if store.upsertHousehold(household) { dismiss() }
    }
}

// MARK: - Household detail: ledger + settlement

struct HouseholdDetailView: View {
    @ObservedObject var store: SharingStore
    let householdId: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var addingEntry = false

    private let engine = SplitEngine()
    private let currency: Currency = .omr

    private var household: Household? { store.households.first { $0.id == householdId } }
    private var entries: [HouseholdLedgerEntry] {
        store.entries(for: householdId).sorted { $0.date > $1.date }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let household {
                    detail(for: household)
                } else {
                    ContentUnavailableView("Household not found", systemImage: "questionmark")
                }
            }
            .sharingFeedback(store)
            .navigationTitle(household?.name ?? String(localized: "Household"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { addingEntry = true } label: { Label("Add entry", systemImage: "plus") }
                        .disabled(household == nil)
                }
            }
            .sheet(isPresented: $addingEntry) {
                if let household {
                    HouseholdEntryEditView(store: store, household: household, currency: currency)
                }
            }
        }
    }

    @ViewBuilder private func detail(for household: Household) -> some View {
        List {
            let settlements = engine.settle(household: household.members, entries: entries, currency: currency)
            if !settlements.isEmpty {
                Section {
                    ForEach(settlements) { balance in
                        PlanningValueRow {
                            Text(balance.name.isEmpty ? String(localized: "Someone") : balance.name)
                        } value: {
                            CurrencyAmount(Money(amountMinor: abs(balance.netMinor), currency: balance.currency),
                                           symbolHeight: 14)
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(balance.netMinor == 0 ? ThemeTokens.textSecondary
                                                 : balance.netMinor > 0 ? ThemeTokens.selectedCredit
                                                                        : ThemeTokens.selectedDebit)
                        }
                        // A11Y: the row shows an always-positive magnitude (`abs(netMinor)`) and encodes
                        // "owed back" vs. "still owes" purely by green/red color -- meaningless read aloud,
                        // and the footer explaining the color pairing is a separate element a VoiceOver
                        // user may never reach. State the direction and amount in one sentence, via
                        // `Money.displayString` rather than re-hand-formatting `netMinor`.
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(settlementAccessibilityLabel(balance))
                    }
                } header: {
                    Text("Settle up")
                } footer: {
                    Text("Green is owed back (they fronted money); red still owes the household their share.")
                }
            }

            Section(header: Text("Entries")) {
                if entries.isEmpty {
                    Text("No entries yet. Add who paid for what.")
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    ForEach(entries) { entry in
                        PlanningValueRow {
                            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                                Text(entry.title).foregroundStyle(ThemeTokens.textPrimary)
                                Text(payerName(entry.payerId, in: household))
                                    .font(ThemeTokens.fontCaption)
                                    .foregroundStyle(ThemeTokens.textSecondary)
                            }
                        } value: {
                            CurrencyAmount(entry.amount, symbolHeight: 13)
                                .font(ThemeTokens.fontSubheadline)
                        }
                    }
                    .onDelete { offsets in offsets.map { entries[$0] }.forEach { store.removeHouseholdEntry($0) } }
                }
            }
        }
        .muscatPage()
    }

    private func payerName(_ payerId: UUID, in household: Household) -> String {
        household.members.first { $0.id == payerId }?.displayName ?? String(localized: "Someone")
    }

    /// A11Y: spells out direction + amount for a settle-up row, since the visual row only encodes
    /// direction via color and always shows a positive (`abs`) magnitude.
    private func settlementAccessibilityLabel(_ balance: OwedBalance) -> String {
        let name = balance.name.isEmpty ? String(localized: "Someone") : balance.name
        let amount = Money(amountMinor: abs(balance.netMinor), currency: balance.currency).displayString(showCode: true)
        if balance.netMinor == 0 {
            return String(
                localized: "household.settle.a11y.settled",
                defaultValue: "\(name), settled up",
                comment: "Accessibility label for a household settle-up row when the member owes nothing"
            )
        } else if balance.netMinor > 0 {
            return String(
                localized: "household.settle.a11y.owed",
                defaultValue: "\(name) is owed \(amount)",
                comment: "Accessibility label for a household settle-up row when the member is owed money"
            )
        } else {
            return String(
                localized: "household.settle.a11y.owes",
                defaultValue: "\(name) owes \(amount)",
                comment: "Accessibility label for a household settle-up row when the member owes money"
            )
        }
    }
}

// MARK: - Add a ledger entry (who paid, how much)

private struct HouseholdEntryEditView: View {
    @ObservedObject var store: SharingStore
    let household: Household
    let currency: Currency

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var amountText = ""
    @State private var payerId: UUID?

    private var amountMoney: Money? {
        try? MoneyEntry.parse(amountText, currency: currency).get()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What was it for?", text: $title)
                    HStack {
                        Text("Amount")
                        Spacer()
                        TextField("0.000", text: $amountText)
                            .moneyEntryAccessibility(amountText, currency: currency)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    MoneyEntryFeedback(text: amountText, currency: currency)
                }
                Section(header: Text("Paid by")) {
                    Picker("Paid by", selection: $payerId) {
                        ForEach(household.members) { member in
                            Text(member.displayName).tag(Optional(member.id))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            .sharingFeedback(store)
            .navigationTitle("Add entry")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!canSave)
                }
            }
            .keyboardDismissToolbar()
            .onAppear { if payerId == nil { payerId = household.members.first?.id } }
        }
    }

    private var canSave: Bool {
        guard let amount = amountMoney, amount.amountMinor > 0,
              !title.trimmingCharacters(in: .whitespaces).isEmpty,
              payerId != nil else { return false }
        return true
    }

    private func save() {
        guard let amount = amountMoney, let payerId else { return }
        let entry = HouseholdLedgerEntry(
            householdId: household.id,
            payerId: payerId,
            title: title.trimmingCharacters(in: .whitespaces),
            currency: currency,
            amountMinor: amount.amountMinor
        )
        if store.addHouseholdEntry(entry) { dismiss() }
    }
}

#Preview {
    NavigationStack {
        HouseholdLedgerView(store: SharingStore(defaults: UserDefaults(suiteName: "preview.household")!))
            .environmentObject(AppEnvironment.preview())
    }
}
