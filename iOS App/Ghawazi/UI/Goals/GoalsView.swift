// Category 2 — Goals, savings & envelopes. The full Goals surface: list with progress, create/edit,
// a detail screen (contribute/withdraw, round-up sweep, auto-fund confirm, milestone moment), and the
// Advanced-gated what-if simulator.
//
// Tracking-first and offline-first: every figure is deterministic (`GoalEngine`), money stays integer
// minor units, and there is no AI anywhere. The free tier gets all goal tracking; only the what-if
// *simulator screen* sits behind the Advanced toggle, matching the app's "deeper tools are Advanced"
// convention. Premium isn't required for goals — they are core tracking.
import SwiftUI

// MARK: - List

struct GoalsView: View {
    @ObservedObject var store: GoalStore
    /// Read-only transaction source for the round-up sweep (#15) and emergency-fund suggestion (#14).
    /// The view loads its own debit history so callers (Settings) need only hand it the repository.
    let repository: any TransactionRepository

    @EnvironmentObject private var featureFlags: FeatureFlags

    @State private var creatingKind: GoalKind?
    @State private var transactions: [Transaction] = []
    @ScaledMetric(relativeTo: .largeTitle) private var emptyStateIconSize: CGFloat = 44

    /// PE-026 — how far back the round-up/auto-fund simulator actually needs to look. The simulator
    /// only consults recent debits, so we bound the read instead of faulting the whole history.
    private static let historyWindowDays = 120
    /// PE-026 — cap the bounded read so a heavy importer can't hand the simulator an unbounded array.
    private static let historyRowLimit = 2_000

    /// PE-002/PE-003 — all derived list data (sections, prioritized order, per-currency totals)
    /// computed **once** per `store.goals` change instead of re-filtering/re-sorting inside `body`.
    private var listData: GoalsListData { GoalsListData(goals: store.goals) }

    var body: some View {
        let data = listData
        NavigationStack {
            List {
                if data.isEmpty {
                    Section { emptyState }
                } else {
                    summarySection(data)
                    ForEach(data.sections) { section in
                        Section(header: Text(section.kind.sectionTitleKey)) {
                            ForEach(section.rows) { rowData in
                                NavigationLink {
                                    GoalDetailView(store: store, goalId: rowData.id, transactions: transactions)
                                } label: {
                                    GoalRow(data: rowData).equatable()
                                }
                            }
                        }
                    }
                }
            }
            .muscatPage()
            .navigationTitle("Goals")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        ForEach(GoalKind.allCases) { kind in
                            Button(kind.newGoalKey) { creatingKind = kind }
                        }
                    } label: {
                        Label("New goal", systemImage: "plus")
                    }
                }
            }
            .sheet(item: $creatingKind) { kind in
                GoalEditView(store: store, kind: kind, transactions: transactions)
            }
            .task { transactions = await loadRecentHistory() }
        }
    }

    /// PE-026 — bounded read: only recent debits feed the round-up/auto-fund simulator, so we pass a
    /// `TransactionQuery(from: cutoff, limit:)` rather than `fetchAll()` (which grows with history).
    /// Falls back to the bounded result of an empty query — never the full table.
    private func loadRecentHistory() async -> [Transaction] {
        let cutoff = Calendar.current.date(
            byAdding: .day, value: -Self.historyWindowDays, to: Date()
        )
        let query = TransactionQuery(from: cutoff, limit: Self.historyRowLimit)
        return (try? await repository.fetch(query: query)) ?? []
    }

    @ViewBuilder private func summarySection(_ data: GoalsListData) -> some View {
        // Combined progress per currency (no implicit FX): one row per currency present.
        // PE-003 — totals are precomputed in `GoalsListData`, not re-scanned per body pass.
        Section {
            ForEach(data.totals) { total in
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    PlanningValueRow(icon: MuscatIcon(systemName: "banknote", tone: .mint)) {
                        Text("Total saved").font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    } value: {
                        CurrencyAmount(total.saved, symbolHeight: 18 * ThemeTokens.amountSymbolScale)
                            .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle3, stepped: ThemeTokens.fontTitle2).weight(.semibold))
                    }
                    ProgressView(value: min(1, max(0, total.fraction)))
                        .tint(ThemeTokens.brand)
                }
                .padding(.vertical, ThemeTokens.spaceXS)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: ThemeTokens.spaceMD) {
            Image(systemName: "target")
                .font(.system(size: emptyStateIconSize, weight: .regular))
                .foregroundStyle(ThemeTokens.brand)
                .accessibilityHidden(true)
            Text("No goals yet").font(ThemeTokens.fontTitle3)
            Text("Set a savings goal, a sinking fund, or an emergency-fund target to start tracking.")
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, ThemeTokens.spaceLG)
    }
}

// MARK: - List view-model (PE-002 / PE-003 / PE-004)

/// PE-004 — precomputed, value-typed data for one list row. The expensive derivations
/// (`progress`/`saved`/`target`, each of which scans `Goal.entries`, plus the percent text) happen
/// **once** when goals change, not per visible row per scroll. `Equatable` (PE-004 / PE-007 pattern)
/// lets `GoalRow` skip body re-evaluation for cells whose data is unchanged.
struct GoalRowData: Identifiable, Equatable {
    let id: UUID
    let name: String
    let isComplete: Bool
    let progress: Double
    let percentText: String
    let saved: Money
    let target: Money

    init(goal: Goal) {
        self.id = goal.id
        self.name = goal.name
        self.isComplete = goal.isComplete
        self.progress = goal.progress
        self.percentText = "\(Int((goal.progress * 100).rounded(.down)))%"
        self.saved = goal.saved
        self.target = goal.target
    }
}

/// One list section: a `GoalKind` plus its rows already in deterministic prioritized order (PE-002).
struct GoalSectionData: Identifiable {
    let kind: GoalKind
    let rows: [GoalRowData]
    var id: GoalKind { kind }
}

/// PE-003 — a precomputed per-currency total (one row in the summary section).
struct GoalCurrencyTotal: Identifiable {
    let currency: Currency
    let saved: Money
    let fraction: Double
    var id: String { currency.code }
}

/// PE-002 / PE-003 — derives the whole Goals list (sections, prioritized order, per-currency totals)
/// in a single pass over `store.goals`, replacing the per-kind `filter` + per-currency `totalProgress`
/// scans that previously ran inside `body` on every `GoalStore` change.
struct GoalsListData {
    let sections: [GoalSectionData]
    let totals: [GoalCurrencyTotal]
    var isEmpty: Bool { sections.isEmpty }

    init(goals: [Goal]) {
        let engine = GoalEngine()
        let active = goals.filter { !$0.isArchived }

        // Group once: O(n) bucketing instead of O(kinds × goals) re-filtering.
        var buckets: [GoalKind: [Goal]] = [:]
        for goal in active { buckets[goal.kind, default: []].append(goal) }

        self.sections = GoalKind.allCases.compactMap { kind in
            guard let bucket = buckets[kind], !bucket.isEmpty else { return nil }
            let rows = engine.prioritized(bucket).map(GoalRowData.init)
            return GoalSectionData(kind: kind, rows: rows)
        }

        // PE-003 — per-currency totals computed once. `engine.totalProgress` already excludes archived
        // and filters by currency, so feeding it the full `active` set per present currency is correct.
        let currencies = Set(active.map(\.currency)).sorted { $0.code < $1.code }
        self.totals = currencies.map { currency in
            let total = engine.totalProgress(goals: active, currency: currency)
            return GoalCurrencyTotal(currency: currency, saved: total.saved, fraction: total.fraction)
        }
    }
}

// MARK: - Row

/// PE-004 / PE-007 — `Equatable` row keyed on precomputed `GoalRowData`, so SwiftUI skips re-evaluating
/// the row body when a parent re-eval (a sibling goal changing, a scope toggle) leaves this row's data
/// untouched. No per-row `GoalEngine` and no in-body derivation of progress/saved/target.
private struct GoalRow: View, Equatable {
    let data: GoalRowData

    static func == (lhs: GoalRow, rhs: GoalRow) -> Bool { lhs.data == rhs.data }

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            PlanningValueRow(icon: MuscatIcon(systemName: "target", tone: data.isComplete ? .mint : .iris)) {
                Text(data.name).font(ThemeTokens.fontBodyMedium)
            } value: {
                if data.isComplete {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(ThemeTokens.brand)
                        .accessibilityLabel(Text("Goal reached!"))
                } else {
                    Text(data.percentText)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .monospacedDigit()
                        .environment(\.layoutDirection, .leftToRight)
                }
            }
            ProgressView(value: min(1, max(0, data.progress))).tint(ThemeTokens.brand)
            PlanningValueRow {
                CurrencyAmount(data.saved, symbolHeight: 14)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
            } value: {
                HStack(spacing: ThemeTokens.spaceXS) {
                    Text("of").fixedSize()
                    CurrencyAmount(data.target, symbolHeight: 13)
                }
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
                .accessibilityElement(children: .combine)
            }
        }
        // S7 — honor the user's list density.
        .listRowDensity()
    }
}

// MARK: - Detail

struct GoalDetailView: View {
    @ObservedObject var store: GoalStore
    let goalId: UUID
    let transactions: [Transaction]

    @EnvironmentObject private var featureFlags: FeatureFlags
    private let engine = GoalEngine()

    @State private var contributionText = ""
    @State private var isWithdrawal = false
    @State private var showWhatIf = false
    @State private var celebratingMilestone: Int?
    // perf-5 — the round-up sweep replays `transactions` through `GoalEngine`; bake it once (keyed on the
    // goal's currency) instead of recomputing it inside `roundUpSection` on every `body` pass.
    @State private var roundUpSweepMinor: Int64 = 0
    @ScaledMetric(relativeTo: .largeTitle) private var milestoneIconSize: CGFloat = 48

    private var goal: Goal? { store.goals.first { $0.id == goalId } }

    var body: some View {
        Group {
            if let goal {
                Form {
                    progressSection(goal)
                    contributeSection(goal)
                    roundUpSection(goal)
                    autoFundSection(goal)
                    if featureFlags.advancedMode { whatIfSection }
                }
                .navigationTitle(goal.name)
                .navigationBarTitleDisplayMode(.inline)
                .keyboardDismissToolbar()
                // UI2-18 — gate the sheet itself, not just its trigger button. If Advanced mode is
                // toggled off while `showWhatIf` is still true, the derived binding reports `false`
                // so the gated feature never (re-)presents.
                .sheet(isPresented: Binding(
                    get: { showWhatIf && featureFlags.advancedMode },
                    set: { showWhatIf = $0 }
                )) { WhatIfSimulatorView(goal: goal) }
                .overlay { if let m = celebratingMilestone { milestoneMoment(goal, milestone: m) } }
                .task(id: goal.savedMinor) { evaluateMilestone(goal) }
                .task(id: goal.currency.code) { refreshRoundUps(goal) }
                .onChange(of: transactions) { refreshRoundUps(goal) }
                .onChange(of: store.goals) { refreshRoundUps(goal) }
            } else {
                ContentUnavailableView("Goal not found", systemImage: "questionmark.circle")
            }
        }
    }

    // #12/#13/#14 — progress
    private func progressSection(_ goal: Goal) -> some View {
        Section {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                PlanningValueRow {
                    CurrencyAmount(goal.saved, symbolHeight: 18 * ThemeTokens.amountSymbolScale)
                        .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle3, stepped: ThemeTokens.fontTitle2))
                } value: {
                    HStack(spacing: ThemeTokens.spaceXS) {
                        Text("of").fixedSize()
                        CurrencyAmount(goal.target, symbolHeight: 16)
                    }
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .accessibilityElement(children: .combine)
                }
                ProgressView(value: min(1, max(0, goal.progress))).tint(ThemeTokens.brand)
                PlanningValueRow {
                    Text("Remaining").font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } value: {
                    CurrencyAmount(goal.remaining, symbolHeight: 12).font(ThemeTokens.fontFootnote)
                }
            }
            .padding(.vertical, ThemeTokens.spaceXS)
        }
    }

    // #12/#13 — contribute or (for envelopes) withdraw
    private func contributeSection(_ goal: Goal) -> some View {
        Section {
            Picker("", selection: $isWithdrawal) {
                Text("Add").tag(false)
                Text("Spend").tag(true)
            }
            .pickerStyle(.segmented)
            TransactionAmountLine {
                Text(goal.currency.code).foregroundStyle(ThemeTokens.textSecondary)
                TextField("Amount", text: $contributionText)
                    .keyboardType(.decimalPad)
                    .numericFieldAlignment()
                    .monospacedDigit()
            }
            Button(isWithdrawal ? "Record spend" : "Add to goal") {
                addContribution(goal)
            }
            .disabled(parsedContribution(goal) == nil)
        } header: {
            Text(goal.kind == .sinkingFund ? "Fund or spend" : "Contribute")
        }
    }

    private func refreshRoundUps(_ goal: Goal) {
        roundUpSweepMinor = store.pendingRoundUps(for: goal.currency, transactions: transactions)
            .reduce(0) { ReportingService.saturatingAdd($0, $1.amountMinor) }
    }

    // #15 — round-up tracking
    @ViewBuilder private func roundUpSection(_ goal: Goal) -> some View {
        // perf-5 — read the baked value; the heavy replay runs once in `.task`, not per `body`.
        let sweepMinor = roundUpSweepMinor
        Section {
            PlanningValueRow {
                Text("Round-ups saved").font(ThemeTokens.fontSubheadline)
            } value: {
                CurrencyAmount(goal.roundUpTotal, symbolHeight: 13)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            .accessibilityElement(children: .combine)
            if sweepMinor > 0 {
                Button {
                    if let updated = store.sweepRoundUps(for: goal.id, transactions: transactions) {
                        evaluateMilestone(updated)
                    }
                } label: {
                    PlanningValueRow {
                        Text("Sweep round-ups")
                    } value: {
                        CurrencyAmount(Money(amountMinor: sweepMinor, currency: goal.currency), symbolHeight: 12)
                    }
                    .accessibilityLabel(
                        Text("Sweep round-ups") + Text(", ") +
                        Text(Money(amountMinor: sweepMinor, currency: goal.currency).displayString())
                    )
                }
            }
        } header: {
            Text("Round-up tracking")
        } footer: {
            Text("Rounds each purchase up to the next whole \(goal.currency.code) and saves the difference.")
        }
    }

    // #16 — deterministic auto-fund rule
    @ViewBuilder private func autoFundSection(_ goal: Goal) -> some View {
        Section {
            if let rule = goal.autoFund {
                LabeledContent(rule.cadence.labelKey) {
                    CurrencyAmount(Money(amountMinor: rule.amountMinor, currency: goal.currency), symbolHeight: 12)
                }
                if engine.isAutoFundDue(for: rule, now: Date()) {
                    Button("Confirm auto-fund") {
                        guard store.confirmAutoFund(goalId: goal.id) else { return }
                        if let fresh = store.goals.first(where: { $0.id == goal.id }) {
                            evaluateMilestone(fresh)
                        }
                    }
                } else {
                    Text("Up to date").font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                Button("Remove rule", role: .destructive) {
                    var g = goal; g.autoFund = nil; store.upsert(g)
                }
            } else {
                AutoFundEditor(goal: goal, store: store)
            }
        } header: {
            Text("Auto-fund")
        } footer: {
            Text("Proposes a fixed contribution each period. Nothing moves until you confirm.")
        }
    }

    // #19 — what-if simulator (Advanced)
    private var whatIfSection: some View {
        Section {
            Button("What if I saved…") { showWhatIf = true }
        } footer: {
            Text("Project how long a fixed weekly or monthly amount takes to reach this goal.")
        }
    }

    // #18 — milestone moment overlay
    private func milestoneMoment(_ goal: Goal, milestone: Int) -> some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: ThemeTokens.spaceMD) {
                Image(systemName: milestone >= 100 ? "checkmark.seal.fill" : "flag.checkered")
                    .font(.system(size: milestoneIconSize, weight: .semibold))
                    .foregroundStyle(ThemeTokens.brand)
                    .accessibilityHidden(true)
                Text(milestone >= 100 ? "Goal reached!" : "\(milestone)% there")
                    .font(ThemeTokens.fontTitle3)
                Text(goal.name).font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
                Button("Nice") {
                    store.markMilestoneCelebrated(goalId: goal.id, milestone: milestone)
                    celebratingMilestone = nil
                }
                .buttonStyle(.borderedProminent)
                .tint(ThemeTokens.brand)
            }
            .padding(ThemeTokens.spaceXL)
            .muscatCard()
        }
    }

    // MARK: - Actions

    private func parsedContribution(_ goal: Goal) -> Money? {
        let trimmed = contributionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? Money(decimalString: trimmed, currency: goal.currency)
    }

    private func addContribution(_ goal: Goal) {
        guard let money = parsedContribution(goal) else { return }
        let signed = isWithdrawal ? -money.amountMinor : money.amountMinor
        let entry = GoalEntry(amountMinor: signed)
        if let updated = store.addEntry(entry, to: goal.id) {
            contributionText = ""
            evaluateMilestone(updated)
        }
    }

    private func evaluateMilestone(_ goal: Goal) {
        if let pending = engine.pendingMilestone(goal) {
            celebratingMilestone = pending
        }
    }
}

// MARK: - Auto-fund editor (#16)

private struct AutoFundEditor: View {
    let goal: Goal
    @ObservedObject var store: GoalStore
    @State private var amountText = ""
    @State private var cadence: GoalAutoFundRule.Cadence = .monthly

    var body: some View {
        Group {
            Picker("Every", selection: $cadence) {
                ForEach(GoalAutoFundRule.Cadence.allCases) { c in Text(c.labelKey).tag(c) }
            }
            TransactionAmountLine {
                Text(goal.currency.code).foregroundStyle(ThemeTokens.textSecondary)
                TextField("Amount per period", text: $amountText)
                    .keyboardType(.decimalPad)
                    .numericFieldAlignment()
                    .monospacedDigit()
            }
            Button("Set auto-fund rule") {
                guard let money = try? Money(decimalString: amountText.trimmingCharacters(in: .whitespaces),
                                            currency: goal.currency), money.amountMinor > 0 else { return }
                var g = goal
                g.autoFund = GoalAutoFundRule(amountMinor: money.amountMinor, cadence: cadence)
                guard store.upsert(g) else { return }
            }
            .disabled(((try? Money(decimalString: amountText.trimmingCharacters(in: .whitespaces), currency: goal.currency))?.amountMinor ?? 0) <= 0)
        }
    }
}

// MARK: - Create / edit (#12/#13/#14)

struct GoalEditView: View {
    @ObservedObject var store: GoalStore
    let kind: GoalKind
    let transactions: [Transaction]

    @Environment(\.dismiss) private var dismiss
    private let engine = GoalEngine()

    @State private var name = ""
    @State private var targetText = ""
    @State private var hasDeadline = false
    @State private var deadline = Date()
    // #14 emergency-fund: months-of-expenses helper
    @State private var emergencyMonths = 3
    // bug-14 — non-OMR MENA/global users must be able to create a goal in their own currency. Seed from
    // the user's home currency (the store default) instead of hardcoding OMR, and let them pick.
    @State private var currency: Currency = HomeCurrency.current()

    private var suggestedEmergencyTarget: Money {
        engine.emergencyFundTarget(months: emergencyMonths, currency: currency, transactions: transactions)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(kind.namePlaceholderKey, text: $name)
                }
                if kind == .emergencyFund {
                    Section {
                        Stepper("Months of expenses: \(emergencyMonths)", value: $emergencyMonths, in: 1...12)
                        PlanningValueRow {
                            Text("Suggested target").font(ThemeTokens.fontSubheadline)
                        } value: {
                            CurrencyAmount(suggestedEmergencyTarget, symbolHeight: 13)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                        Button("Use suggested target") {
                            targetText = suggestedEmergencyTarget.decimalString
                        }
                        .disabled(suggestedEmergencyTarget.amountMinor == 0)
                    } footer: {
                        Text("Based on your average monthly spending. You can also enter a target manually.")
                    }
                }
                Section {
                    Picker("Currency", selection: $currency) {
                        ForEach(Currency.selectable, id: \.code) { c in
                            Text(verbatim: Locale.current.localizedString(forCurrencyCode: c.code)
                                .map { "\($0) · \(c.code)" } ?? c.code)
                                .tag(c)
                        }
                    }
                    TransactionAmountLine {
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                        TextField("Target amount", text: $targetText)
                            .keyboardType(.decimalPad)
                            .numericFieldAlignment()
                            .monospacedDigit()
                    }
                } header: {
                    Text("Target")
                }
                Section {
                    Toggle("Has a deadline", isOn: $hasDeadline)
                    if hasDeadline {
                        DatePicker("Target date", selection: $deadline, displayedComponents: .date)
                    }
                }
            }
            .navigationTitle(kind.newGoalKey)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(!canSave)
                }
            }
            .keyboardDismissToolbar()
        }
    }

    private var parsedTarget: Money? {
        let trimmed = targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? Money(decimalString: trimmed, currency: currency)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && (parsedTarget?.amountMinor ?? 0) > 0
    }

    private func save() {
        guard let target = parsedTarget else { return }
        let goal = Goal(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: kind,
            currency: currency,
            targetMinor: target.amountMinor,
            targetDate: hasDeadline ? deadline : nil
        )
        guard store.upsert(goal) else { return }
        dismiss()
    }
}

// MARK: - What-if simulator (#19, Advanced)

struct WhatIfSimulatorView: View {
    let goal: Goal
    @Environment(\.dismiss) private var dismiss
    private let engine = GoalEngine()

    @State private var perPeriodText = ""
    @State private var cadence: GoalAutoFundRule.Cadence = .monthly

    private var perPeriod: Money? {
        let trimmed = perPeriodText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? Money(decimalString: trimmed, currency: goal.currency)
    }

    private var projection: GoalEngine.SavingProjection? {
        guard let perPeriod else { return nil }
        return engine.project(goal: goal, savingPerPeriodMinor: perPeriod.amountMinor, cadence: cadence)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Every", selection: $cadence) {
                        ForEach(GoalAutoFundRule.Cadence.allCases) { c in Text(c.labelKey).tag(c) }
                    }
                    TransactionAmountLine {
                        Text(goal.currency.code).foregroundStyle(ThemeTokens.textSecondary)
                        TextField("Amount per period", text: $perPeriodText)
                            .keyboardType(.decimalPad)
                            .numericFieldAlignment()
                            .monospacedDigit()
                    }
                } header: {
                    Text("If I saved…")
                }
                if let projection {
                    Section {
                        if let periods = projection.periodsToTarget {
                            if periods == 0 {
                                Text("Already reached.").foregroundStyle(ThemeTokens.brand)
                            } else {
                                LabeledContent(cadence.periodsLabelKey, value: "\(periods)")
                                if let date = projection.projectedDate {
                                    LabeledContent("Reached by", value: date.formatted(date: .abbreviated, time: .omitted))
                                }
                            }
                        } else {
                            Text("That amount won't reach the goal.")
                                .foregroundStyle(ThemeTokens.warningText)
                        }
                    } header: {
                        Text("Projection")
                    }
                }
            }
            .navigationTitle("What if I saved…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .keyboardDismissToolbar()
        }
    }
}

// MARK: - Localized labels

private extension GoalKind {
    var sectionTitleKey: LocalizedStringKey {
        switch self {
        case .savings:       return "Savings goals"
        case .sinkingFund:   return "Sinking funds"
        case .emergencyFund: return "Emergency fund"
        }
    }
    var newGoalKey: LocalizedStringKey {
        switch self {
        case .savings:       return "New savings goal"
        case .sinkingFund:   return "New sinking fund"
        case .emergencyFund: return "New emergency fund"
        }
    }
    var namePlaceholderKey: LocalizedStringKey {
        switch self {
        case .savings:       return "Goal name"
        case .sinkingFund:   return "Fund name"
        case .emergencyFund: return "Fund name"
        }
    }
}

private extension GoalAutoFundRule.Cadence {
    var labelKey: LocalizedStringKey { self == .weekly ? "Weekly" : "Monthly" }
    var periodsLabelKey: LocalizedStringKey { self == .weekly ? "Weeks needed" : "Months needed" }
}

#Preview {
    let env = AppEnvironment.preview()
    GoalsView(store: GoalStore(defaults: UserDefaults(suiteName: "preview.goals")!), repository: env.repository)
        .environmentObject(env.featureFlags)
}
