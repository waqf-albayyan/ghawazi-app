// Advanced (#108): manage learned merchant→category rules — review, remove, and apply to history (#110).
//
// PROJECT_DESCRIPTION lists rule building as an advanced-mode unlock. `RuleLearner` already learns
// merchant→category rules from repeated corrections; this is the power-user surface to see them, delete
// a wrong one, and (the #110 part) sweep a rule back over already-recorded transactions. Gated behind
// `FeatureFlags.advancedMode` at the call site. Deterministic + offline; no AI.
import SwiftUI

struct RuleManagerView: View {
    @ObservedObject var store: LearnedRuleStore
    /// Live transactions to retro-apply against (#110). Injected so the view stays testable/previewable.
    let repository: any TransactionRepository
    /// The category catalog, for resolving a rule's target category name.
    var categories: [Category] = SampleData.categories

    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var read = LedgerReadState<[BulkRuleApplicator.Change]>()
    @State private var retryRule: Rule?
    @State private var busy = false
    @State private var readFailed: Bool?
    @State private var pendingBulk: BulkPlan?
    @State private var statusNote: String?

    /// A computed, confirmable retro-apply plan: the rule plus the changes it would make.
    private struct BulkPlan: Identifiable {
        let id = UUID()
        let rule: Rule
        let changes: [BulkRuleApplicator.Change]
    }

    var body: some View {
        Form {
            if readFailed == nil {
                ProgressView()
            } else if readFailed == true {
                LedgerReadFailure { readFailed = !store.reload() }
            } else if store.rules.isEmpty {
                Section {
                    Text("No learned rules yet. As you re-categorize the same merchant a few times, the app learns the mapping and lists it here.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(store.rules) { rule in
                        ruleRow(rule)
                    }
                    .onDelete { offsets in offsets.map { store.rules[$0] }.forEach(store.forget) }
                } header: {
                    Text("Learned rules")
                } footer: {
                    Text("Swipe to remove a rule. Tap “Apply to history” to re-categorize transactions you already recorded for that merchant.")
                }
            }

            if busy {
                ProgressView()
            } else if let retryRule, readFailed == false {
                LedgerReadFailure { Task { await preparePlan(for: retryRule) } }
            } else if let statusNote, readFailed == false {
                Section {
                    Text(statusNote)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.semanticCredit)
                }
            }
        }
        .disabled(busy)
        .onAppear { readFailed = !store.reload() }
        .onDisappear { read.invalidate() }
        .navigationTitle("Rules")
        .confirmationDialog(
            bulkTitle,
            isPresented: Binding(get: { pendingBulk != nil }, set: { if !$0 { pendingBulk = nil } }),
            titleVisibility: .visible
        ) {
            if let plan = pendingBulk, !plan.changes.isEmpty {
                Button(applyButtonTitle(plan.changes.count)) { Task { await commit(plan) } }
            }
            Button("Cancel", role: .cancel) { pendingBulk = nil }
        } message: {
            if let plan = pendingBulk {
                Text(plan.changes.isEmpty
                     ? String(localized: "No recorded transactions match this rule.")
                     : String(format: String(localized: "This will re-categorize %d transaction(s)."), plan.changes.count))
            }
        }
    }

    private func ruleRow(_ rule: Rule) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(rule.pattern)
                .font(ThemeTokens.fontBodyMedium)
            HStack {
                Text(categoryName(rule.categoryId))
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(.secondary)
                Spacer()
                if !rule.isUserDefined {
                    Text("learned").font(ThemeTokens.fontCaption).foregroundStyle(.secondary)
                }
            }
            Button("Apply to history") { Task { await preparePlan(for: rule) } }
                .font(ThemeTokens.fontFootnote)
                .buttonStyle(.borderless)
        }
    }

    private func preparePlan(for rule: Rule) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        statusNote = nil
        retryRule = nil
        pendingBulk = await planForCurrentHistory(rule)
    }

    private func planForCurrentHistory(_ rule: Rule) async -> BulkPlan? {
        guard let changes = await read.reload(scope: LedgerReadScope(environment: env), isEmpty: \.isEmpty, read: {
            let all = try await repository.fetchAll()
            return BulkRuleApplicator().changes(for: rule, in: all)
        }) else {
            retryRule = rule
            return nil
        }
        readFailed = !store.reload()
        guard readFailed == false, store.rules.contains(rule) else { return nil }
        return BulkPlan(rule: rule, changes: changes)
    }

    private func commit(_ plan: BulkPlan) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        pendingBulk = nil
        guard let fresh = await planForCurrentHistory(plan.rule) else { return }
        // A changed preview needs new confirmation. Never apply copies from a previous read.
        guard fresh.changes == plan.changes else { pendingBulk = fresh; return }
        var applied = 0
        var failed = 0
        for change in fresh.changes {
            guard read.current != nil else { return }
            do { try await repository.update(change.after); applied += 1 } catch { failed += 1 }
        }
        pendingBulk = nil
        // E-2a: per-row failures were previously swallowed — the note claimed full success even when
        // some rows didn't write. Surface the failure count so the user isn't misled.
        statusNote = failed > 0
            ? String(format: String(localized: "rule.manager.applyResult.partial", defaultValue: "Updated %d, failed %d."), applied, failed)
            : String(format: String(localized: "Updated %d transaction(s)."), applied)
    }

    private func categoryName(_ id: UUID?) -> String {
        guard let id, let category = categories.first(where: { $0.id == id }) else {
            return String(localized: "Uncategorized")
        }
        return category.localizedName()
    }

    private var bulkTitle: String { String(localized: "Apply to history") }
    private func applyButtonTitle(_ count: Int) -> String {
        String(format: String(localized: "Apply to %d transaction(s)"), count)
    }
}

#Preview {
    NavigationStack {
        RuleManagerView(store: LearnedRuleStore(), repository: AppEnvironment.preview().repository)
            .environmentObject(AppEnvironment.preview())
    }
}
