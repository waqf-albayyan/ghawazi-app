// #117 Bill splitting + #118 who-owes-me UI. Deterministic per-person breakdown from `SplitEngine`,
// shown live as the user edits the bill, with a contacts picker (optional) and a settle toggle that
// feeds the who-owes-me tracker. Free tier — bill splitting is core tracking. Money stays integer
// minor units; the OMR symbol renders via `CurrencyAmount`.
import SwiftUI

// MARK: - List of bills

struct BillSplitListView: View {
    @ObservedObject var store: SharingStore
    @State private var editing: BillSplit?
    @State private var creating = false

    var body: some View {
        List {
            if store.splits.isEmpty {
                Section {
                    ContentUnavailableView(
                        "No split bills yet",
                        systemImage: "person.2.square.stack",
                        description: Text("Split a dinner, a trip, or a shared purchase — evenly, by exact amounts, by percent, or by shares.")
                    )
                }
            } else {
                ForEach(store.splits) { split in
                    Button { editing = split } label: { BillSplitRow(split: split) }
                        .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    offsets.map { store.splits[$0] }.forEach { store.removeSplit($0) }
                }
            }
        }
        .muscatPage()
        .sharingFeedback(store)
        .navigationTitle("Split a bill")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { creating = true } label: { Label("New split", systemImage: "plus") }
            }
        }
        .sheet(isPresented: $creating) { BillSplitEditView(store: store, existing: nil) }
        .sheet(item: $editing) { split in BillSplitEditView(store: store, existing: split) }
    }
}

private struct BillSplitRow: View {
    let split: BillSplit
    var body: some View {
        PlanningValueRow(icon: MuscatIcon(systemName: "person.2", tone: .sky)) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(split.title).font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text("\(split.participants.count) people · \(split.method.localizedName)")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        } value: {
            CurrencyAmount(split.total, symbolHeight: 14).font(ThemeTokens.fontBodyMedium)
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }
}

// MARK: - Create / edit a split

struct BillSplitEditView: View {
    @ObservedObject var store: SharingStore
    let existing: BillSplit?

    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var amountText = ""
    @State private var method: SplitMethod = .equal
    @State private var participants: [SplitParticipant] = []
    @State private var showContactPicker = false

    private let engine = SplitEngine()
    private var currency: Currency { existing?.currency ?? .omr }

    private var totalMoney: Money? {
        try? MoneyEntry.parse(amountText, currency: currency).get()
    }

    /// The draft split used to compute the live breakdown.
    private var draft: BillSplit {
        BillSplit(title: title, currency: currency, totalMinor: totalMoney?.amountMinor ?? 0,
                  method: method, participants: participants)
    }

    private var computedShares: [SplitShare] { (try? engine.shares(for: draft)) ?? [] }
    private var validationMessage: LocalizedStringKey? {
        guard totalMoney != nil, !participants.isEmpty else { return nil }
        if method == .exactAmounts && participants.contains(where: { $0.exactMinor == nil }) {
            return "Enter a valid amount."
        }
        do { _ = try engine.shares(for: draft); return nil }
        catch let e as SplitError { return e.localizedMessage }
        catch { return nil }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What was it for?", text: $title)
                    HStack {
                        Text("Total")
                        Spacer()
                        TextField("0.000", text: $amountText)
                            .moneyEntryAccessibility(amountText, currency: currency)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    MoneyEntryFeedback(text: amountText, currency: currency)
                    Picker("Split method", selection: $method) {
                        ForEach(SplitMethod.allCases) { m in
                            Text(m.localizedName).tag(m)
                        }
                    }
                }

                Section {
                    ForEach($participants) { $participant in
                        ParticipantEditRow(participant: $participant, method: method,
                                           currency: currency,
                                           share: computedShares.first { $0.participant.id == participant.id }?.amountMinor)
                    }
                    .onDelete { offsets in participants.remove(atOffsets: offsets) }

                    Button { addMe() } label: { Label("Add me", systemImage: "person.crop.circle") }
                        .disabled(participants.contains { $0.isMe })
                    Button { participants.append(SplitParticipant(name: "")) } label: {
                        Label("Add person", systemImage: "person.badge.plus")
                    }
                    Button { showContactPicker = true } label: {
                        Label("Add from Contacts", systemImage: "person.crop.circle.badge.plus")
                    }
                } header: {
                    Text("People")
                } footer: {
                    if let validationMessage { Text(validationMessage).foregroundStyle(ThemeTokens.selectedDebit) }
                }

                if let validationMessage {
                    // Explain why the breakdown is unavailable instead of silently hiding it.
                    Section(header: Text("Each person pays")) {
                        Label(validationMessage, systemImage: "exclamationmark.triangle")
                            .font(ThemeTokens.fontSubheadline)
                            .foregroundStyle(ThemeTokens.selectedDebit)
                    }
                } else if !computedShares.isEmpty {
                    Section(header: Text("Each person pays")) {
                        ForEach(computedShares) { share in
                            HStack {
                                Text(share.participant.displayName)
                                Spacer()
                                CurrencyAmount(Money(amountMinor: share.amountMinor, currency: currency),
                                               symbolHeight: 13)
                                    .font(ThemeTokens.fontSubheadline)
                            }
                        }
                    }
                }
            }
            .sharingFeedback(store)
            .navigationTitle(existing == nil ? "New split" : "Edit split")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!canSave)
                }
            }
            .keyboardDismissToolbar()
            .sheet(isPresented: $showContactPicker) {
                ContactPicker { name, identifier in
                    participants.append(SplitParticipant(name: name, contactIdentifier: identifier))
                }
            }
            .onAppear(perform: loadExisting)
        }
    }

    private var canSave: Bool {
        guard let total = totalMoney, total.amountMinor > 0,
              !title.trimmingCharacters(in: .whitespaces).isEmpty,
              !participants.isEmpty else { return false }
        return validationMessage == nil
    }

    private func addMe() {
        participants.append(SplitParticipant(name: String(localized: "Me"), isMe: true))
    }

    private func loadExisting() {
        guard let existing, participants.isEmpty, title.isEmpty else { return }
        title = existing.title
        amountText = existing.total.decimalString
        method = existing.method
        participants = existing.participants
    }

    private func save() {
        guard canSave, let total = totalMoney else { return }
        let split = BillSplit(
            id: existing?.id ?? UUID(),
            title: title.trimmingCharacters(in: .whitespaces),
            currency: currency,
            totalMinor: total.amountMinor,
            method: method,
            participants: participants,
            date: existing?.date ?? Date(),
            note: existing?.note,
            transactionId: existing?.transactionId,
            createdAt: existing?.createdAt ?? Date()
        )
        if store.upsertSplit(split) { dismiss() }
    }
}

// MARK: - Participant row (name + per-method input + computed share)

private struct ParticipantEditRow: View {
    @Binding var participant: SplitParticipant
    let method: SplitMethod
    let currency: Currency
    let share: Int64?

    @State private var exactText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            HStack {
                if participant.isMe {
                    Label(participant.displayName, systemImage: "person.crop.circle.fill")
                        .foregroundStyle(ThemeTokens.brand)
                } else if participant.contactIdentifier != nil {
                    Text(participant.displayName)
                } else {
                    TextField("Name", text: $participant.name)
                }
                Spacer()
                if let share {
                    CurrencyAmount(Money(amountMinor: share, currency: currency), symbolHeight: 12)
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
            methodInput
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var methodInput: some View {
        switch method {
        case .equal:
            EmptyView()
        case .exactAmounts:
            HStack {
                Text("Exact").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                TextField("0.000", text: exactBinding).keyboardType(.decimalPad)
                    .moneyEntryAccessibility(exactBinding.wrappedValue, currency: currency, allowZero: true)
                    .multilineTextAlignment(.trailing).font(ThemeTokens.fontCaption)
            }
            if let exactText, participant.exactMinor == nil {
                MoneyEntryFeedback(text: exactText, currency: currency, showWhenEmpty: true, allowZero: true)
            }
        case .percentage:
            HStack {
                Text("Percent").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                TextField("0", text: intBinding(\.percent)).keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing).font(ThemeTokens.fontCaption)
                Text("%").font(ThemeTokens.fontCaption)
            }
        case .shares:
            HStack {
                Text("Shares").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                TextField("1", text: intBinding(\.shares)).keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing).font(ThemeTokens.fontCaption)
            }
        }
    }

    private var exactBinding: Binding<String> {
        Binding(
            get: {
                if let exactText { return exactText }
                guard let m = participant.exactMinor else { return "" }
                return Money(amountMinor: m, currency: currency).decimalString
            },
            set: { text in
                exactText = text
                participant.exactMinor = try? MoneyEntry.parse(text, currency: currency, allowZero: true).get().amountMinor
            }
        )
    }

    private func intBinding(_ keyPath: WritableKeyPath<SplitParticipant, Int?>) -> Binding<String> {
        Binding(
            get: { participant[keyPath: keyPath].map(String.init) ?? "" },
            set: { newValue in
                // Empty clears the value; otherwise only accept a valid integer, so non-numeric input
                // is rejected rather than silently coerced to 0 (which would hide the validation state).
                let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    participant[keyPath: keyPath] = nil
                } else if let n = Int(trimmed) {
                    participant[keyPath: keyPath] = n
                }
            }
        )
    }
}

// MARK: - #118 Who owes me

struct WhoOwesMeView: View {
    @ObservedObject var store: SharingStore
    private let engine = SplitEngine()

    // Bill-split netting models the user as the payer, so `netBalances` only ever yields people who owe
    // the user (never the reverse). There is therefore no "I owe" case to show here — that direction
    // would need owe-tracking (splits where the user is NOT the payer), which this surface doesn't model.
    private var owesMe: [OwedBalance] { engine.netBalances(across: store.splits).filter { $0.owesMe } }

    var body: some View {
        List {
            if owesMe.isEmpty {
                ContentUnavailableView(
                    "All settled up",
                    systemImage: "checkmark.seal",
                    description: Text("When you split a bill and add yourself as the payer, what each person owes you shows here.")
                )
            } else {
                Section(header: Text("Owes me")) {
                    ForEach(owesMe) { balance in
                        OwedRow(balance: balance) { store.settleAll(contactKey: balance.contactKey, currency: balance.currency) }
                    }
                }
            }
        }
        .muscatPage()
        .sharingFeedback(store)
        .navigationTitle("Who owes me")
    }
}

private struct OwedRow: View {
    let balance: OwedBalance
    let onSettle: (() -> Void)?

    var body: some View {
        let symbol = balance.owesMe ? "arrow.down.left" : "arrow.up.right"
        PlanningValueRow(icon: MuscatIcon(systemName: symbol, tone: balance.owesMe ? .mint : .iris)) {
            Text(balance.name.isEmpty ? String(localized: "Someone") : balance.name)
                .font(ThemeTokens.fontBodyMedium)
        } value: {
            CurrencyAmount(Money(amountMinor: abs(balance.netMinor), currency: balance.currency),
                           symbolHeight: 14)
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(balance.owesMe ? ThemeTokens.selectedCredit : ThemeTokens.selectedDebit)
        }
        // A11Y: announce direction (owes me / I owe) since the figure is always a positive
        // `abs(netMinor)` -- state it as a sentence via `Money.displayString`, not the raw color+number.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabelText)
        .swipeActions {
            if let onSettle {
                Button { onSettle() } label: { Label("Settle", systemImage: "checkmark") }
                    .tint(ThemeTokens.brand)
            }
        }
    }

    private var accessibilityLabelText: String {
        let name = balance.name.isEmpty ? String(localized: "Someone") : balance.name
        let amount = Money(amountMinor: abs(balance.netMinor), currency: balance.currency).displayString(showCode: true)
        return balance.owesMe
            ? String(localized: "billSplit.owedRow.a11y.owesMe", defaultValue: "\(name) owes you \(amount)", comment: "Accessibility label: this contact owes the user money")
            : String(localized: "billSplit.owedRow.a11y.iOwe", defaultValue: "You owe \(name) \(amount)", comment: "Accessibility label: the user owes this contact money")
    }
}

// MARK: - Localized helpers

extension SplitMethod {
    var localizedName: String {
        switch self {
        case .equal:        return String(localized: "Equally")
        case .exactAmounts: return String(localized: "Exact amounts")
        case .percentage:   return String(localized: "By percent")
        case .shares:       return String(localized: "By shares")
        }
    }
}

extension SplitParticipant {
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "Someone") : trimmed
    }
}

extension SplitError {
    var localizedMessage: LocalizedStringKey {
        switch self {
        case .noParticipants:                return "Add at least one person."
        case .exactAmountsMismatch:          return "Exact amounts must add up to the total."
        case .percentagesMustSumTo100:       return "Percentages must add up to 100%."
        case .sharesMustBePositive:          return "Give at least one person a share."
        }
    }
}
