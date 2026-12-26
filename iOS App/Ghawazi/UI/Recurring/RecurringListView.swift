// Lists recurring items and upcoming due amounts.
import SwiftUI

/// Display label for each frequency. Kept in the UI layer so `RecurrenceFrequency` stays a pure,
/// Apple-free domain value. English placeholders now; localized with the broader Arabic pass.
extension RecurrenceFrequency {
    var displayName: String {
        switch self {
        case .weekly:    return String(localized: "Weekly")
        case .biweekly:  return String(localized: "Every 2 weeks")
        case .monthly:   return String(localized: "Monthly")
        case .quarterly: return String(localized: "Quarterly")
        case .yearly:    return String(localized: "Yearly")
        }
    }
}

extension RecurringItem {
    var cadenceLabel: String {
        switch hijriRecurrence {
        case .hijriMonthly: return String(localized: "Monthly (Hijri)")
        case .hijriYearly: return String(localized: "Yearly (Hijri)")
        case nil: return frequency.displayName
        }
    }

    var dueDateLabel: String {
        DisplayDate.abbreviated(nextDueDate, preference: FeatureFlags.persistedCalendar())
    }
}

/// Pure, testable recurring math — no SwiftUI, no persistence. "Due" amounts count only outgoing
/// (debit) items grouped **by currency** (no implicit FX, the same rule balances and liabilities
/// follow); recurring income is listed but never counted as something owed.
enum RecurringCalculator {

    static func active(_ items: [RecurringItem]) -> [RecurringItem] {
        items.filter(\.isActive)
    }

    /// Active items whose next occurrence is on or before `now + days` (overdue items included so
    /// they aren't hidden), soonest first then name.
    static func upcoming(
        _ items: [RecurringItem],
        within days: Int,
        from now: Date = Date(),
        // bug-56: anchor the "due soon" window to the report calendar (Asia/Muscat) so a
        // travelling device's timezone can't flip a bill in/out of the window vs Home/Reports.
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [RecurringItem] {
        let horizon = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: now)) ?? now
        return active(items)
            .filter { $0.nextDueDate <= horizon }
            .sorted { ($0.nextDueDate, $0.name) < ($1.nextDueDate, $1.name) }
    }

    /// Per-currency total of the **debit** (outgoing) items among `items` — what's due. Sorted by code.
    static func dueTotals(_ items: [RecurringItem]) -> [Money] {
        var byCode: [String: Money] = [:]
        for item in items where item.direction == .debit {
            let amount = item.amount
            if let running = byCode[amount.currency.code] {
                byCode[amount.currency.code] = Money(
                    amountMinor: running.amountMinor + amount.amountMinor,
                    currency: amount.currency
                )
            } else {
                byCode[amount.currency.code] = amount
            }
        }
        return byCode.values.sorted { $0.currency.code < $1.currency.code }
    }
}

/// "Recurring": every active subscription/bill/installment, with the total due in the coming weeks.
///
/// Two entry points. The legacy `init(items:)` renders an *injected, read-only* set (previews pass
/// `SampleData.recurringItems`) and keeps every existing caller compiling untouched. NF-034 adds a
/// `init(store:)` overload backed by `RecurringStore` so the list can also **add / edit / pause /
/// resume** items and **mark an occurrence paid → roll to next** — persisting through the store. The
/// list shows all active items (so a recorded item is always visible); the header surfaces what's due
/// within `windowDays`.
struct RecurringListView: View {
    /// Look-ahead window for the "due soon" total.
    static let windowDays = 30

    /// When present the list is store-backed: it observes the store for live updates and exposes the
    /// add / edit / pause / pay actions. When `nil` the list is the legacy read-only injected view.
    @ObservedObject private var storeBox: RecurringStoreBox

    private let injectedActiveItems: [RecurringItem]
    private let injectedDueTotals: [Money]
    private let windowDays: Int
    private let now: Date

    @State private var editing: RecurringItem?
    @State private var isCreating = false
    /// ease-3: item pending delete confirmation (nil = no prompt showing).
    @State private var pendingDelete: RecurringItem?

    /// PERF-122/134/136/146 — memoized derivations. `active`/`paused`/`dueTotals` were recomputed (each
    /// running `RecurringCalculator` + a sort) on every body pass; hoist them to state rebuilt only when
    /// the underlying items actually change. `RecurringCalculator` math is untouched.
    @State private var activeItems: [RecurringItem] = []
    @State private var pausedItems: [RecurringItem] = []
    @State private var dueTotals: [Money] = []

    /// Legacy read-only initializer — injected items, no persistence. Unchanged signature so existing
    /// callers and previews keep working.
    init(items: [RecurringItem], within days: Int = RecurringListView.windowDays, from now: Date = Date()) {
        self.storeBox = RecurringStoreBox(store: nil)
        let active = RecurringCalculator.active(items)
            .sorted { ($0.nextDueDate, $0.name) < ($1.nextDueDate, $1.name) }
        let totals = RecurringCalculator.dueTotals(
            RecurringCalculator.upcoming(items, within: days, from: now)
        )
        self.injectedActiveItems = active
        self.injectedDueTotals = totals
        self.windowDays = days
        self.now = now
        // PERF-122/134/136/146 — prime the memoized state so the first body pass renders without a flash.
        _activeItems = State(initialValue: active)
        _pausedItems = State(initialValue: [])
        _dueTotals = State(initialValue: totals)
    }

    /// NF-034 store-backed initializer — add / edit / pause / pay, all persisted through `store`.
    init(store: RecurringStore, within days: Int = RecurringListView.windowDays, from now: Date = Date()) {
        self.storeBox = RecurringStoreBox(store: store)
        self.injectedActiveItems = []
        self.injectedDueTotals = []
        self.windowDays = days
        self.now = now
        // PERF-122/134/136/146 — prime from the store's current items; `.onChange(of: allItems)` keeps it fresh.
        let items = store.items
        _activeItems = State(initialValue: RecurringCalculator.active(items)
            .sorted { ($0.nextDueDate, $0.name) < ($1.nextDueDate, $1.name) })
        _pausedItems = State(initialValue: items.filter { !$0.isActive }
            .sorted { ($0.nextDueDate, $0.name) < ($1.nextDueDate, $1.name) })
        _dueTotals = State(initialValue: RecurringCalculator.dueTotals(
            RecurringCalculator.upcoming(items, within: days, from: now)
        ))
    }

    private var isStoreBacked: Bool { storeBox.store != nil }

    /// All items currently in scope (store list when store-backed, else the injected snapshot).
    private var allItems: [RecurringItem] {
        if let store = storeBox.store { return store.items }
        return injectedActiveItems
    }

    /// PERF-122/134/136/146 — rebuild the memoized derivations from the current item set. Runs on first
    /// appearance and whenever `allItems` changes, not once per body pass.
    private func rebuildDerived() {
        let items = allItems
        activeItems = RecurringCalculator.active(items)
            .sorted { ($0.nextDueDate, $0.name) < ($1.nextDueDate, $1.name) }
        // Paused items, shown in their own section only when store-backed (the legacy view has none).
        pausedItems = items.filter { !$0.isActive }
            .sorted { ($0.nextDueDate, $0.name) < ($1.nextDueDate, $1.name) }
        if storeBox.store != nil {
            dueTotals = RecurringCalculator.dueTotals(
                RecurringCalculator.upcoming(items, within: windowDays, from: now)
            )
        } else {
            dueTotals = injectedDueTotals
        }
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Recurring")
                .toolbar {
                    if isStoreBacked {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                isCreating = true
                            } label: {
                                Label(String(localized: "Add recurring item"), systemImage: "plus")
                            }
                        }
                    }
                }
                .sheet(isPresented: $isCreating) {
                    if let store = storeBox.store {
                        RecurringEditView(store: store, item: nil)
                    }
                }
                .sheet(item: $editing) { item in
                    if let store = storeBox.store {
                        RecurringEditView(store: store, item: item)
                    }
                }
                // ease-3: confirm before an irreversible delete.
                .confirmationDialog(
                    String(localized: "Delete this recurring item?"),
                    isPresented: Binding(
                        get: { pendingDelete != nil },
                        set: { if !$0 { pendingDelete = nil } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button(String(localized: "Delete"), role: .destructive) {
                        if let item = pendingDelete, let store = storeBox.store {
                            store.remove(item)
                        }
                        pendingDelete = nil
                    }
                    Button(String(localized: "Cancel"), role: .cancel) { pendingDelete = nil }
                }
                // PERF-122/134/136/146 — prime the memoized derivations and keep them in sync with the
                // underlying items (store-backed changes flow through `allItems`).
                .onAppear { rebuildDerived() }
                .onChange(of: allItems) { rebuildDerived() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if activeItems.isEmpty && pausedItems.isEmpty {
            ContentUnavailableView {
                Label("No recurring items", systemImage: "arrow.triangle.2.circlepath")
            } description: {
                Text("Subscriptions, bills, and installments you track will appear here.")
            } actions: {
                if isStoreBacked {
                    Button(String(localized: "Add recurring item")) { isCreating = true }
                }
            }
        } else {
            List {
                Section {
                    DueSoonCard(totals: dueTotals, windowDays: windowDays)
                }
                if !activeItems.isEmpty {
                    Section("Active") {
                        ForEach(activeItems) { item in
                            row(for: item)
                        }
                    }
                }
                if !pausedItems.isEmpty {
                    Section("Paused") {
                        ForEach(pausedItems) { item in
                            row(for: item)
                        }
                    }
                }
            }
            .muscatPage()
            .listStyle(.insetGrouped)
        }
    }

    /// A row. Store-backed rows are tappable (edit) and carry swipe actions for pay / pause / delete;
    /// the legacy injected row is a plain display row.
    @ViewBuilder
    private func row(for item: RecurringItem) -> some View {
        if let store = storeBox.store {
            RecurringRowView(item: item)
                .contentShape(Rectangle())
                .onTapGesture { editing = item }
                // A11Y: `.onTapGesture` (unlike Button/NavigationLink) does not by itself tell VoiceOver
                // this row is actionable -- add the trait explicitly so "double-tap to edit" is announced.
                .accessibilityAddTraits(.isButton)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        pendingDelete = item
                    } label: {
                        Label(String(localized: "Delete"), systemImage: "trash")
                    }
                    Button {
                        store.toggleActive(id: item.id)
                    } label: {
                        item.isActive
                            ? Label(String(localized: "Pause"), systemImage: "pause.circle")
                            : Label(String(localized: "Resume"), systemImage: "play.circle")
                    }
                    .tint(ThemeTokens.semanticWarning)
                }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if item.isActive {
                        Button {
                            guard store.markOccurrencePaid(id: item.id) != nil else { return }
                            HapticFeedback.play(.success)
                        } label: {
                            Label(String(localized: "Mark paid"), systemImage: "checkmark.circle")
                        }
                        .tint(ThemeTokens.semanticCredit)
                    }
                }
        } else {
            RecurringRowView(item: item)
        }
    }
}

/// Boxes the optional `RecurringStore` so `RecurringListView` can hold it via `@ObservedObject` and
/// re-render on changes when store-backed, while the legacy `init(items:)` path stays observer-free.
@MainActor
final class RecurringStoreBox: ObservableObject {
    let store: RecurringStore?
    private var forwarder: Task<Void, Never>?

    init(store: RecurringStore?) {
        self.store = store
        // Re-publish the box whenever the underlying store publishes, so list rows update live.
        if let store {
            forwarder = Task { [weak self] in
                for await _ in store.$items.values {
                    self?.objectWillChange.send()
                }
            }
        }
    }

    deinit { forwarder?.cancel() }
}

/// Add / edit a recurring item. Deterministic, offline-first: amount parsed locally (OMR 3-decimal),
/// no AI. Persists through `RecurringStore.upsert`. Reuses the project's Form + ThemeTokens style.
struct RecurringEditView: View {
    private enum Field: Hashable { case name, amount }
    @FocusState private var focusedField: Field?
    @ObservedObject var store: RecurringStore
    /// `nil` = creating a brand-new item; otherwise the item being edited (id preserved).
    let item: RecurringItem?

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var amountText: String
    @State private var frequency: RecurrenceFrequency
    @State private var useHijri: Bool
    @State private var direction: TransactionDirection
    @State private var nextDueDate: Date
    @State private var isActive: Bool

    private let currency: Currency

    init(store: RecurringStore, item: RecurringItem?) {
        self.store = store
        self.item = item
        _name = State(initialValue: item?.name ?? "")
        _amountText = State(initialValue: item.map { $0.amount.decimalString } ?? "")
        let cadence = item?.hijriRecurrence
        _useHijri = State(initialValue: cadence != nil)
        _frequency = State(initialValue: cadence == .hijriYearly ? .yearly :
                           cadence == .hijriMonthly ? .monthly : (item?.frequency ?? .monthly))
        _direction = State(initialValue: item?.direction ?? .debit)
        _nextDueDate = State(initialValue: item?.nextDueDate ?? Date())
        _isActive = State(initialValue: item?.isActive ?? true)
        self.currency = item?.amount.currency ?? .omr
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(String(localized: "Name"), text: $name)
                        .focused($focusedField, equals: .name)
                }
                Section(String(localized: "Amount")) {
                    TransactionAmountLine {
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                        TextField(String(localized: "Amount"), text: $amountText)
                            .focused($focusedField, equals: .amount)
                            .keyboardType(.decimalPad)
                            .numericFieldAlignment()
                            .monospacedDigit()
                    }
                    // UI1-20: the adaptive picker keeps all three directions, including Transfer.
                    TransactionTypePicker(direction: $direction, title: "Direction")
                }
                Section(String(localized: "Schedule")) {
                    Picker(String(localized: "Frequency"), selection: $frequency) {
                        ForEach(RecurrenceFrequency.allCases, id: \.self) { freq in
                            Text(freq.displayName).tag(freq)
                        }
                    }
                    if frequency == .monthly || frequency == .yearly {
                        Toggle("Repeat by Hijri calendar", isOn: $useHijri)
                    }
                    DatePicker(
                        String(localized: "Next due"),
                        selection: $nextDueDate,
                        displayedComponents: .date
                    )
                    .environment(\.calendar, useHijri && (frequency == .monthly || frequency == .yearly)
                                 ? HawlClock.hijriCalendar : ReportingService.reportCalendar)
                    .environment(\.timeZone, ReportingService.reportCalendar.timeZone)
                }
                if item != nil {
                    Section {
                        Toggle(String(localized: "Active"), isOn: $isActive)
                    }
                }
            }
            .navigationTitle(item == nil
                ? String(localized: "New recurring item")
                : String(localized: "Edit recurring item"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Save")) { save() }.disabled(!canSave)
                }
            }
            .transactionKeyboardDone($focusedField)
        }
    }

    private var parsedAmount: Money? {
        let trimmed = amountText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? Money(decimalString: trimmed, currency: currency)
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && (parsedAmount?.amountMinor ?? 0) > 0
    }

    private func save() {
        guard let amount = parsedAmount else { return }
        let updated = RecurringItem(
            id: item?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            amount: amount,
            frequency: frequency,
            direction: direction,
            accountId: item?.accountId,
            categoryId: item?.categoryId,
            nextDueDate: nextDueDate,
            trialEndDate: item?.trialEndDate,
            hijriRecurrence: useHijri ? (frequency == .monthly ? .hijriMonthly :
                                         frequency == .yearly ? .hijriYearly : nil) : nil,
            isActive: item == nil ? true : isActive,
            createdAt: item?.createdAt ?? Date()
        )
        guard store.upsert(updated) else { return }
        dismiss()
    }
}

/// Headline of what's due within the look-ahead window — one line per currency (no FX blend).
struct DueSoonCard: View {
    let totals: [Money]
    let windowDays: Int

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            HStack(spacing: ThemeTokens.spaceSM) {
                MuscatIcon(systemName: "calendar", tone: .mint).accessibilityHidden(true)
                Text("Due in the next \(windowDays) days")
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
            }

            if totals.isEmpty {
                Text("Nothing due soon")
                    .font(ThemeTokens.fontTitle3)
                    .foregroundStyle(ThemeTokens.textSecondary)
            } else {
                ForEach(totals, id: \.currency.code) { amount in
                    // ACC-08 + UX#12: locale-aware digits and an LTR-pinned amount block via CurrencyAmount.
                    CurrencyAmount(amount, symbolHeight: 22 * ThemeTokens.amountSymbolScale)
                        .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle1, stepped: ThemeTokens.fontLargeTitle))
                        .foregroundStyle(ThemeTokens.selectedDebit)
                        .monospacedDigit()
                }
            }
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }
}

/// A single recurring item: name, frequency · when it's due, signed amount trailing.
struct RecurringRowView: View {
    let item: RecurringItem

    var body: some View {
        let icon = item.isActive
            ? MuscatIcon(systemName: "repeat", tone: .sky)
            : MuscatIcon(systemName: "pause", tone: .neutral)
        PlanningValueRow(icon: icon) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(item.name)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                if item.direction == .transfer {
                    Text("Transfer")
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                Text("\(item.cadenceLabel) · \(dueDescription)")
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(isOverdue ? ThemeTokens.warningText : ThemeTokens.textSecondary)
                Text(item.dueDateLabel).font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
            }
        } value: {
            let direction = MoneyDirectionStatus(direction: item.direction)
            CurrencyAmount(item.amount, prefix: direction == .neutral ? "" : (direction == .gain ? "+" : "−"),
                           symbolHeight: 15 * ThemeTokens.amountSymbolScale)
                .font(ThemeTokens.amountFont(base: ThemeTokens.fontBodyMedium, stepped: ThemeTokens.fontTitle3).weight(.semibold))
                .foregroundStyle(direction.tint)
        }
        // S7 — honor the user's list density.
        .listRowDensity()
        // Keep one VoiceOver stop with the direction spoken in words.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabelText)
    }

    private var accessibilityLabelText: String {
        let amount = item.amount.displayString(showCode: true)
        let directional: String
        switch item.direction {
        case .transfer: directional = String(localized: "Transfer") + " " + amount
        case .credit: directional = String(localized: "recurring.row.a11y.income", defaultValue: "\(amount) income")
        case .debit: directional = String(localized: "recurring.row.a11y.expense", defaultValue: "\(amount) expense")
        }
        return "\(item.name), \(item.cadenceLabel), \(item.dueDateLabel), \(dueDescription), \(directional)"
    }

    // UI1-19: anchor "overdue"/"due" to the report calendar (Asia/Muscat), matching Home/Reports and
    // the due-soon window, so a travelling device's timezone can't flip a bill's status at the wrong midnight.
    private var isOverdue: Bool { item.daysUntilDue(calendar: ReportingService.reportCalendar) < 0 }

    /// "Due today" / "Due tomorrow" / "Due in N days" / "Overdue".
    private var dueDescription: String {
        let days = item.daysUntilDue(calendar: ReportingService.reportCalendar)
        switch days {
        case ..<0:  return String(localized: "Overdue")
        case 0:     return String(localized: "Due today")
        case 1:     return String(localized: "Due tomorrow")
        default:    return String(localized: "Due in \(days) days")
        }
    }
}

// MARK: - Previews

#Preview("Light") {
    RecurringListView(items: SampleData.recurringItems)
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    RecurringListView(items: SampleData.recurringItems)
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    RecurringListView(items: [])
}
