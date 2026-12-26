// F14 — the budgeting screen. Lists the user's budgets (per-category caps or an overall cap) with this
// period's spend, remaining, and a calm progress bar, and lets them add/edit/delete budgets. Progress is
// computed deterministically by `BudgetEngine` against the loaded transactions for the budget's period
// (calendar month or pay cycle). Offline-first, integer-minor money — no FX, no AI.
import SwiftUI

@MainActor
final class BudgetListViewModel: ObservableObject {
    @Published private(set) var transactions: [Transaction] = []
    @Published private(set) var failed = false
    @Published private(set) var loaded = false
    private let fetch: () async throws -> [Transaction]

    init(fetch: @escaping () async throws -> [Transaction]) { self.fetch = fetch }

    convenience init(repository: any TransactionRepository) {
        self.init(fetch: { try await repository.fetchAll() })
    }

    func load() async {
        do {
            transactions = try await fetch()
            failed = false
            loaded = true
        } catch {
            failed = true
        }
    }
}

struct BudgetListView: View {
    @ObservedObject var store: BudgetStore
    @StateObject private var viewModel: BudgetListViewModel
    private let categories: [Category]
    private let payday: Int
    @State private var sheet: BudgetSheet?
    /// ease-3: budget pending delete confirmation (nil = no prompt showing).
    @State private var pendingDelete: Budget?
    /// PERF-122/134/136/146 — memoized per-budget progress so a body pass indexes a prebuilt map instead
    /// of re-scanning the ledger (and rebuilding `transferCategoryIds`) once per row. Rebuilt only when the
    /// loaded transactions or the active budgets actually change; the math (`BudgetEngine`) is untouched.
    @State private var progressCache: [UUID: PayCycleBudgetProgress] = [:]
    private let engine: BudgetEngine

    init(store: BudgetStore, repository: any TransactionRepository, categories: [Category] = [], payday: Int? = nil) {
        self.store = store
        _viewModel = StateObject(wrappedValue: BudgetListViewModel(repository: repository))
        self.categories = categories
        self.payday = payday ?? BudgetEngine.defaultPayday
        self.engine = BudgetEngine(transferCategoryIds: Set(categories.filter { $0.direction == .transfer }.map(\.id)))
    }

    var body: some View {
        content
        .navigationTitle("Budgets")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { sheet = .add } label: { Label("Add", systemImage: "plus") }
            }
        }
        .sheet(item: $sheet) { which in
            switch which {
            case .add:               BudgetEditView(store: store, categories: categories)
            case .edit(let budget):  BudgetEditView(store: store, categories: categories, budget: budget)
            }
        }
        .task { await viewModel.load() }
        .refreshable { await viewModel.load() }
        // PERF-122/134/136/146 — keep the memoized progress map in sync with its inputs.
        .onChange(of: viewModel.transactions) { rebuildProgressCache() }
        .onChange(of: store.active) { rebuildProgressCache() }
    }

    /// Rebuild the per-budget progress map. Scoping + `BudgetEngine.progress` run once per active budget
    /// here (transfer ids computed a single time) rather than once per row on every body pass.
    private func rebuildProgressCache() {
        let transferIds = transferCategoryIds
        var cache: [UUID: PayCycleBudgetProgress] = [:]
        cache.reserveCapacity(store.active.count)
        for budget in store.active {
            cache[budget.id] = progress(for: budget, transferIds: transferIds)
        }
        progressCache = cache
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.failed {
            LedgerReadFailure { Task { await viewModel.load() } }
        } else if !viewModel.loaded {
            ProgressView()
        } else if store.active.isEmpty {
            ContentUnavailableView {
                Label("No budgets yet", systemImage: "chart.bar.doc.horizontal")
            } description: {
                Text("Set a monthly cap — overall or per category — and track how much is left before payday.")
            } actions: {
                Button("Add a budget") { sheet = .add }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            List {
                // Omit the runway when there is no aggregate budget to show.
                if let runway = runwayModel {
                    Section {
                        BudgetRunwayView(model: runway)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                ForEach(store.active) { budget in
                    Button { sheet = .edit(budget) } label: {
                        // PERF-122/134/136/146 — index the memoized map; fall back to a direct compute for
                        // the first render before the cache is primed (correctness preserved either way).
                        BudgetRowView(progress: progressCache[budget.id] ?? progress(for: budget),
                                      name: budget.name,
                                      category: categories.first { $0.id == budget.categoryId })
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { pendingDelete = budget } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .muscatPage()
            .listStyle(.insetGrouped)
            // ease-3: confirm before an irreversible delete.
            .confirmationDialog(
                String(localized: "Delete this budget?"),
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(String(localized: "Delete"), role: .destructive) {
                    if let budget = pendingDelete { store.remove(budget) }
                    pendingDelete = nil
                }
                Button(String(localized: "Cancel"), role: .cancel) { pendingDelete = nil }
            }
        }
    }

    /// Transfer-category ids (F4) so an overall budget never counts ATM/CDM/account moves as spending.
    private var transferCategoryIds: Set<UUID> {
        Set(categories.filter { $0.direction == .transfer }.map(\.id))
    }

    // MARK: - Feature #6 — aggregate Budget Runway

    /// The overall Budget Runway for the top of the list. Aggregate (not per-budget): the cap is the SUM of
    /// active budgets' `effectiveCapMinor` and spent-to-date is the SUM of their period spend, over a single
    /// shared period window (from `BudgetEngine.periodWindow`), all in ONE currency. Budgets in a different
    /// currency are dropped rather than summed across currencies (no implicit FX): when budgets use mixed
    /// currencies the DOMINANT (most common) one is charted and the rest skipped. `nil` when there are no
    /// active budgets, so the caller draws no empty card. Math stays integer minor units via `BudgetEngine`.
    private var runwayModel: RunwayModel? {
        let budgets = store.active
        guard !budgets.isEmpty else { return nil }

        let currency = dominantCurrency(of: budgets)
        let scopedBudgets = budgets.filter { $0.currency == currency }
        guard !scopedBudgets.isEmpty else { return nil }

        // One shared window for the whole aggregate: use the most common reset among the charted budgets
        // (calendar month wins ties — the enum default), so the ideal line and spend share one period.
        let reset = dominantReset(of: scopedBudgets)
        let now = Date()
        let window = engine.periodWindow(containing: now, reset: reset, payday: payday)

        let transferIds = transferCategoryIds
        let capMinor = scopedBudgets.reduce(Int64(0)) { total, budget in
            let cap = engine.cap(for: budget, in: window, transactions: viewModel.transactions)
            return ReportingService.saturatingAdd(total, cap.amountMinor)
        }
        let spentMinor = scopedBudgets.reduce(Int64(0)) { $0 + spent(for: $1, in: window, transferIds: transferIds) }

        return BudgetRunwayService().runway(
            effectiveCapMinor: capMinor,
            spentToDateMinor: spentMinor,
            periodStart: window.lowerBound,
            periodEnd: window.upperBound,
            now: now,
            currency: currency
        )
    }

    /// One budget's spend inside the shared `window`, in minor units, scoped exactly like `progress(for:)`:
    /// a category budget counts only its category; an overall budget counts all non-transfer spend.
    private func spent(for budget: Budget, in window: ClosedRange<Date>, transferIds: Set<UUID>) -> Int64 {
        if let categoryId = budget.categoryId {
            return engine.spent(in: window, currency: budget.currency,
                                transactions: viewModel.transactions, categoryId: categoryId).amountMinor
        }
        let scoped = viewModel.transactions.filter { !ReportingService.isTransfer($0, transferIds) }
        return engine.spent(in: window, currency: budget.currency, transactions: scoped).amountMinor
    }

    /// The most common currency among `budgets` (deterministic tie-break by currency code).
    private func dominantCurrency(of budgets: [Budget]) -> Currency {
        var counts: [Currency: Int] = [:]
        for b in budgets { counts[b.currency, default: 0] += 1 }
        return counts.max {
            $0.value != $1.value ? $0.value < $1.value : $0.key.code > $1.key.code
        }!.key
    }

    /// The most common reset among `budgets`; calendar month wins ties (the enum default).
    private func dominantReset(of budgets: [Budget]) -> BudgetPeriodReset {
        var counts: [BudgetPeriodReset: Int] = [:]
        for b in budgets { counts[b.reset, default: 0] += 1 }
        return counts.max {
            $0.value != $1.value ? $0.value < $1.value : $0.key == .payCycle
        }?.key ?? .calendarMonth
    }

    /// Compute this period's progress for a budget, scoping the spend to its category (or all non-transfer
    /// categories for an overall budget). Uses `effectiveCap` so any carried rollover balance is reflected.
    private func progress(for budget: Budget) -> PayCycleBudgetProgress {
        progress(for: budget, transferIds: transferCategoryIds)
    }

    /// Same computation with a caller-supplied transfer-id set so the memoized rebuild computes it once
    /// for the whole batch instead of per budget.
    private func progress(for budget: Budget, transferIds: Set<UUID>) -> PayCycleBudgetProgress {
        let scoped: [Transaction]
        if let categoryId = budget.categoryId {
            scoped = viewModel.transactions.filter { $0.categoryId == categoryId }
        } else {
            // Overall budget: exclude transfers so it tracks real spending, consistent with reports.
            scoped = viewModel.transactions.filter { !ReportingService.isTransfer($0, transferIds) }
        }
        let now = Date()
        let window = engine.periodWindow(containing: now, reset: budget.reset, payday: payday)
        return engine.progress(
            target: engine.cap(for: budget, in: window, transactions: viewModel.transactions),
            reset: budget.reset,
            transactions: scoped,
            payday: payday, reference: now
        )
    }
}

/// Identifies which budget sheet to present (add vs. edit).
private enum BudgetSheet: Identifiable {
    case add
    case edit(Budget)
    var id: String {
        switch self {
        case .add:            return "add"
        case .edit(let b):    return b.id.uuidString
        }
    }
}

/// One budget row: name, scope, this-period spend vs cap, remaining, and a progress bar that turns to the
/// debit color when over budget.
private struct BudgetRowView: View {
    let progress: PayCycleBudgetProgress
    let name: String
    let category: Category?

    private var icon: MuscatIcon {
        if let category { return MuscatIcon(category: category) }
        return MuscatIcon(systemName: "chart.pie", tone: .mint)
    }

    private var fraction: Double { Double(min(10_000, progress.progressBasisPoints)) / 10_000 }
    private var barColor: Color { progress.isOverBudget ? ThemeTokens.selectedDebit : ThemeTokens.brand }

    /// True spend-vs-cap percentage, uncapped, so severe overruns are distinguishable even though the bar
    /// itself is clamped to 100%. Guards a zero cap (engine reports 0% then). UI2-15.
    private var truePercent: Int {
        let cap = progress.target.amountMinor
        guard cap > 0 else { return 0 }
        return Int((progress.spent.amountMinor * 100) / cap)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            PlanningValueRow(icon: icon) {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    Text(name).font(ThemeTokens.fontBodyMedium).foregroundStyle(ThemeTokens.textPrimary)
                    Text(category?.localizedName() ?? String(localized: "Overall"))
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            } value: {
                VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                    // ACC-08 + UX#12: locale digits + LTR-pinned amount.
                    CurrencyAmount(progress.spent, symbolHeight: 15 * ThemeTokens.amountSymbolScale)
                        .font(ThemeTokens.amountFont(base: ThemeTokens.fontBodyMedium, stepped: ThemeTokens.fontTitle3).weight(.semibold))
                        .foregroundStyle(ThemeTokens.textPrimary)
                    HStack(spacing: ThemeTokens.spaceXS) {
                        Text("of").fixedSize()
                        CurrencyAmount(progress.target, symbolHeight: 12)
                    }
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .accessibilityElement(children: .combine)
                }
            }
            ProgressView(value: fraction)
                .tint(barColor)
                // UI2-15: the bar clamps at 100%, so a 101%-over and a 300%-over budget look identical.
                // Surface the true (uncapped) percentage to assistive tech so severity isn't lost.
                .accessibilityValue(Text(verbatim: "\(truePercent)%"))
            PlanningValueRow {
                Text(progress.isOverBudget ? String(localized: "Over by") : String(localized: "Remaining"))
            } value: {
                CurrencyAmount(progress.isOverBudget ? overspend : progress.remaining, symbolHeight: 11)
            }
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(progress.isOverBudget ? ThemeTokens.selectedDebit : ThemeTokens.textSecondary)
            .accessibilityElement(children: .combine)
        }
        // S7 — honor the user's list density.
        .listRowDensity()
    }

    /// Positive amount over the cap (remaining is negative when over budget).
    private var overspend: Money {
        Money(amountMinor: abs(progress.remaining.amountMinor), currency: progress.remaining.currency)
    }
}

// MARK: - Edit

/// Create or edit a budget: name, scope (overall or a single expense category), the per-period cap, the
/// reset cadence (calendar month or pay cycle), and the rollover policy. Saving upserts into the store.
struct BudgetEditView: View {
    private enum Field: Hashable { case name, cap, percent }
    @FocusState private var focusedField: Field?
    @ObservedObject var store: BudgetStore
    @Environment(\.dismiss) private var dismiss

    private let categories: [Category]
    private let existing: Budget?

    @State private var name: String
    @State private var categoryId: UUID?
    @State private var currency: Currency
    @State private var capText: String
    @State private var linkedToIncome: Bool
    @State private var percentText: String
    @State private var reset: BudgetPeriodReset
    @State private var rollover: BudgetRolloverPolicy
    @State private var errorMessage: String?

    init(store: BudgetStore, categories: [Category] = [], budget: Budget? = nil) {
        self.store = store
        self.categories = categories
        self.existing = budget
        _name = State(initialValue: budget?.name ?? "")
        _categoryId = State(initialValue: budget?.categoryId)
        _currency = State(initialValue: budget?.currency ?? .omr)
        _capText = State(initialValue: budget.map { Self.majorString($0.cap) } ?? "")
        _linkedToIncome = State(initialValue: budget?.incomePercent != nil)
        _percentText = State(initialValue: budget?.incomePercent.map(String.init) ?? "")
        _reset = State(initialValue: budget?.reset ?? .calendarMonth)
        _rollover = State(initialValue: budget?.rolloverPolicy ?? .none)
    }

    /// Expense categories are the only sensible budget scopes (you don't cap income/transfers).
    private var expenseCategories: [Category] {
        categories.filter { $0.direction == .expense }.sorted { $0.localizedName() < $1.localizedName() }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("e.g. Eating out", text: $name)
                        .focused($focusedField, equals: .name)
                }
                Section("Scope") {
                    Picker("Category", selection: $categoryId) {
                        Text("Overall (all spending)").tag(UUID?.none)
                        ForEach(expenseCategories) { category in
                            Text(category.localizedName()).tag(UUID?.some(category.id))
                        }
                    }
                }
                Section {
                    Toggle("Link cap to income", isOn: $linkedToIncome)
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        if linkedToIncome {
                            Text("Income percentage (1–100)")
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(ThemeTokens.textSecondary)
                                .accessibilityHidden(true)
                        }
                        TransactionAmountLine {
                            if linkedToIncome {
                                TextField("Percent", text: $percentText)
                                    .focused($focusedField, equals: .percent)
                                    .keyboardType(.numberPad)
                                    .numericFieldAlignment()
                                    .accessibilityLabel(Text("Income percentage (1–100)"))
                            } else {
                                TextField(currency.code, text: $capText)
                                    .focused($focusedField, equals: .cap)
                                    .keyboardType(.decimalPad)
                                    .numericFieldAlignment()
                            }
                            Picker("Currency", selection: $currency) {
                                ForEach(Currency.selectable, id: \.code) { c in Text(c.code).tag(c) }
                            }
                            .pickerStyle(.menu).labelsHidden().fixedSize()
                        }
                        .monospacedDigit()
                    }
                } header: {
                    Text("Cap per period")
                }
                Section("Resets") {
                    Picker("Period", selection: $reset) {
                        ForEach(BudgetPeriodReset.allCases) { r in
                            Text(r.displayName()).tag(r)
                        }
                    }
                }
                Section {
                    Picker("Rollover", selection: $rollover) {
                        ForEach(BudgetRolloverPolicy.allCases) { p in
                            Text(p.displayName()).tag(p)
                        }
                    }
                } header: {
                    Text("Leftover")
                } footer: {
                    Text("Choose whether unspent budget carries into the next period.")
                        .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
                }
                if let errorMessage {
                    Text(errorMessage).font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.semanticDebit)
                }
            }
            .navigationTitle(existing == nil ? "New budget" : "Edit budget")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(!isValid) }
            }
            .transactionKeyboardDone($focusedField)
        }
    }

    private var isValid: Bool { build() != nil }

    private func save() {
        guard let budget = build() else {
            errorMessage = String(localized: "Enter a name and a cap greater than zero.")
            return
        }
        guard store.upsert(budget) else { return }
        dismiss()
    }

    private func build() -> Budget? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let capMinor: Int64
        var percent: Int?
        if linkedToIncome {
            let digits = percentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard digits.allSatisfy({ $0.wholeNumberValue != nil }),
                  let value = Int(digits.compactMap(\.wholeNumberValue).map(String.init).joined()),
                  (1...100).contains(value) else { return nil }
            percent = value
            capMinor = 0
        } else {
            guard let cap = try? Money.parse(capText, currency: currency).money, cap.amountMinor > 0 else { return nil }
            capMinor = cap.amountMinor
        }
        return Budget(
            id: existing?.id ?? UUID(),
            name: trimmed,
            currency: currency,
            categoryId: categoryId,
            capMinor: capMinor,
            incomePercent: percent,
            reset: reset,
            rolloverPolicy: rollover,
            rolloverEntries: existing?.rolloverEntries ?? [],
            isArchived: existing?.isArchived ?? false,
            createdAt: existing?.createdAt ?? Date()
        )
    }

    private static func majorString(_ money: Money) -> String {
        // Reuse Money.decimalString — the canonical round-trip form that Money(decimalString:currency:)
        // parses back. It handles per-currency scale, zero-scale currencies, and the whole-part sign for
        // values in (−1,0) (e.g. -5 minor OMR → "-0.005", which the hand-rolled helper mis-rendered).
        money.decimalString
    }
}
