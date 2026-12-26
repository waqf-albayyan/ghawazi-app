import SwiftUI
import Foundation

struct JointGoalsView: View {
    @ObservedObject var store: SharingStore

    @State private var creating = false
    @State private var editing: JointGoal?
    private var activeGoals: [JointGoal] { store.jointGoals.filter { !$0.isArchived } }

    var body: some View {
        goalList
        .sharingFeedback(store)
        .navigationTitle("Joint goals")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { creating = true } label: { Label("New joint goal", systemImage: "plus") }
            }
        }
        .sheet(isPresented: $creating) { JointGoalEditView(store: store, existing: nil) }
        .sheet(item: $editing) { goal in JointGoalDetailView(store: store, goalId: goal.id) }
    }

    /// The full local joint-goal set (including archived) encoded as JSON — the export payload.
    private var exportJSON: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(store.jointGoals)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private var goalList: some View {
        List {
            if activeGoals.isEmpty {
                ContentUnavailableView(
                    "No joint goals yet",
                    systemImage: "target",
                    description: Text("Save toward something together — a trip, a gift — and track who has chipped in.")
                )
            } else {
                ForEach(activeGoals) { goal in
                    Button { editing = goal } label: { JointGoalRow(goal: goal) }
                        .buttonStyle(.plain)
                }
                .onDelete { offsets in
                    offsets.map { activeGoals[$0] }.forEach { store.removeJointGoal($0) }
                }
            }
            if !store.jointGoals.isEmpty, let json = exportJSON {
                ShareLink(item: json,
                          preview: SharePreview("Joint goals export")) {
                    Label("Export joint goals (JSON)", systemImage: "square.and.arrow.up")
                }
            }
        }
        .muscatPage()
    }
}

private struct JointGoalRow: View {
    let goal: JointGoal
    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            PlanningValueRow(icon: MuscatIcon(systemName: "target", tone: .iris)) {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(goal.name).font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(ThemeTokens.textPrimary)
                    Text("\(goal.members.count) people")
                        .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
                }
            } value: {
                VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                    CurrencyAmount(goal.saved, symbolHeight: 14).font(ThemeTokens.fontBodyMedium)
                    HStack(spacing: ThemeTokens.spaceXS) {
                        Text("of")
                        CurrencyAmount(goal.target, symbolHeight: 12)
                    }
                    .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
                }
            }
            ProgressView(value: goal.progress)
                .tint(ThemeTokens.brand)
        }
        .padding(.vertical, ThemeTokens.spaceXS)
        .contentShape(Rectangle())
    }
}

// MARK: - Create / edit a joint goal

struct JointGoalEditView: View {
    @ObservedObject var store: SharingStore
    let existing: JointGoal?

    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var targetText = ""
    @State private var members: [SplitParticipant] = []
    @State private var showContactPicker = false

    private var currency: Currency { existing?.currency ?? .omr }

    private var targetMoney: Money? {
        try? MoneyEntry.parse(targetText, currency: currency).get()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Goal name", text: $name)
                    HStack {
                        Text("Target")
                        Spacer()
                        TextField("0.000", text: $targetText)
                            .moneyEntryAccessibility(targetText, currency: currency)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    MoneyEntryFeedback(text: targetText, currency: currency)
                }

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
            .navigationTitle(existing == nil ? "New joint goal" : "Edit joint goal")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!canSave)
                }
            }
            .keyboardDismissToolbar()
            .sheet(isPresented: $showContactPicker) {
                ContactPicker { contactName, identifier in
                    members.append(SplitParticipant(name: contactName, contactIdentifier: identifier))
                }
            }
            .onAppear(perform: loadExisting)
        }
    }

    private var canSave: Bool {
        guard let target = targetMoney, target.amountMinor > 0,
              !name.trimmingCharacters(in: .whitespaces).isEmpty,
              !members.isEmpty else { return false }
        return true
    }

    private func addMe() {
        members.append(SplitParticipant(name: String(localized: "Me"), isMe: true))
    }

    private func loadExisting() {
        guard let existing, members.isEmpty, name.isEmpty else { return }
        name = existing.name
        targetText = existing.target.decimalString
        members = existing.members
    }

    private func save() {
        guard let target = targetMoney else { return }
        let goal = JointGoal(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespaces),
            currency: currency,
            targetMinor: target.amountMinor,
            targetDate: existing?.targetDate,
            members: members,
            contributions: existing?.contributions ?? [],
            isArchived: existing?.isArchived ?? false,
            createdAt: existing?.createdAt ?? Date()
        )
        if store.upsertJointGoal(goal) { dismiss() }
    }
}

// MARK: - Joint-goal detail: per-member totals + log a contribution

struct JointGoalDetailView: View {
    @ObservedObject var store: SharingStore
    let goalId: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var contributingMember: SplitParticipant?

    private let engine = SharingEngine()

    private var goal: JointGoal? { store.jointGoals.first { $0.id == goalId } }

    var body: some View {
        NavigationStack {
            Group {
                if let goal {
                    detail(for: goal)
                } else {
                    ContentUnavailableView("Goal not found", systemImage: "questionmark")
                }
            }
            .sharingFeedback(store)
            .navigationTitle(goal?.name ?? String(localized: "Joint goal"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $contributingMember) { member in
                if let goal { ContributionEntryView(store: store, goal: goal, member: member) }
            }
        }
    }

    @ViewBuilder private func detail(for goal: JointGoal) -> some View {
        List {
            Section {
                HStack {
                    Text("Saved").foregroundStyle(ThemeTokens.textSecondary)
                    Spacer()
                    CurrencyAmount(goal.saved, symbolHeight: 14).font(ThemeTokens.fontBodyMedium)
                }
                HStack {
                    Text("Target").foregroundStyle(ThemeTokens.textSecondary)
                    Spacer()
                    CurrencyAmount(goal.target, symbolHeight: 14).font(ThemeTokens.fontBodyMedium)
                }
                ProgressView(value: goal.progress).tint(ThemeTokens.brand)
                if goal.remainingMinor > 0 {
                    HStack {
                        Text("Still needed").foregroundStyle(ThemeTokens.textSecondary)
                        Spacer()
                        CurrencyAmount(goal.remaining, symbolHeight: 13)
                            .font(ThemeTokens.fontSubheadline)
                    }
                }
            }

            Section(header: Text("Who has chipped in")) {
                ForEach(engine.memberTotals(for: goal), id: \.member.id) { row in
                    Button { contributingMember = row.member } label: {
                        HStack {
                            Text(row.member.displayName).foregroundStyle(ThemeTokens.textPrimary)
                            Spacer()
                            CurrencyAmount(row.contributed, symbolHeight: 13)
                                .font(ThemeTokens.fontSubheadline)
                            Image(systemName: "plus.circle")
                                .foregroundStyle(ThemeTokens.brand)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel(
                        Text(row.member.displayName) +
                        Text(", ") +
                        Text(row.contributed.displayString())
                    )
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("Add a contribution"))
                }
            }

            let suggestions = engine.suggestedRemainingShares(for: goal)
            if !suggestions.isEmpty {
                Section {
                    ForEach(suggestions) { share in
                        HStack {
                            Text(share.participant.displayName)
                                .foregroundStyle(ThemeTokens.textSecondary)
                            Spacer()
                            CurrencyAmount(Money(amountMinor: share.amountMinor, currency: goal.currency),
                                           symbolHeight: 12)
                                .font(ThemeTokens.fontCaption)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                } header: {
                    Text("Suggested to finish")
                } footer: {
                    Text("An even split of what's left — tap a person above to log what they actually put in.")
                }
            }
        }
        .muscatPage()
    }
}

// MARK: - Log one contribution for a member

private struct ContributionEntryView: View {
    @ObservedObject var store: SharingStore
    let goal: JointGoal
    let member: SplitParticipant

    @Environment(\.dismiss) private var dismiss
    @State private var amountText = ""
    @State private var note = ""

    private var amountMoney: Money? {
        try? MoneyEntry.parse(amountText, currency: goal.currency).get()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Amount")
                        Spacer()
                        TextField("0.000", text: $amountText)
                            .moneyEntryAccessibility(amountText, currency: goal.currency)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(goal.currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    MoneyEntryFeedback(text: amountText, currency: goal.currency)
                    TextField("Note (optional)", text: $note)
                } header: {
                    Text(member.displayName)
                }
            }
            .sharingFeedback(store)
            .navigationTitle("Add contribution")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled((amountMoney?.amountMinor ?? 0) <= 0)
                }
            }
            .keyboardDismissToolbar()
        }
    }

    private func save() {
        guard let amount = amountMoney, amount.amountMinor > 0 else { return }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let contribution = JointGoalContribution(
            memberId: member.id,
            amountMinor: amount.amountMinor,
            note: trimmed.isEmpty ? nil : trimmed
        )
        if store.addContribution(contribution, to: goal.id) != nil { dismiss() }
    }
}

#Preview {
    NavigationStack {
        JointGoalsView(store: SharingStore(defaults: UserDefaults(suiteName: "preview.jointGoals")!))
            .environmentObject(AppEnvironment.preview())
    }
}
