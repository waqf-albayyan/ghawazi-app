// Lists liabilities (credit outstanding, installments) and the total owed.
import SwiftUI

/// Display metadata for each liability type. Kept in the UI layer so `LiabilityType` stays a pure,
/// Apple-free domain value.
extension LiabilityType {
    var displayName: String {
        switch self {
        case .creditCard:  return String(localized: "Credit Cards")
        case .installment: return String(localized: "Installments")
        case .loan:        return String(localized: "Loans")
        case .other:       return String(localized: "Other")
        }
    }

    var systemImage: String {
        switch self {
        case .creditCard:  return "creditcard"
        case .installment: return "calendar"
        case .loan:        return "building.columns"
        case .other:       return "doc.text"
        }
    }

    @MainActor fileprivate var icon: MuscatIcon {
        let tone: MuscatTone = switch self {
        case .creditCard: .iris
        case .installment: .sky
        case .loan: .honey
        case .other: .neutral
        }
        return MuscatIcon(systemName: systemImage, tone: tone)
    }
}

/// One liability type's group within the list, with its own per-currency subtotal.
struct LiabilitySection: Identifiable, Hashable, Sendable {
    let type: LiabilityType
    let liabilities: [Liability]
    let subtotals: [Money]   // one per currency present in this group
    var id: String { type.rawValue }
}

/// Pure, testable liability math — no SwiftUI, no persistence, reusable on Android and by the
/// dashboard's "what do I owe" later.
///
/// Only **unsettled** liabilities count toward what's owed now; settled ones are kept elsewhere as
/// history. Totals are grouped **by currency** and never converted (no implicit FX), the same rule
/// `BalanceResult` follows — a person owing OMR and USD owes two distinct amounts, not one blended one.
enum LiabilityCalculator {

    /// Liabilities still owed (not settled). A zero remaining that isn't flagged settled is treated
    /// as still active so the user sees and can settle it.
    static func unsettled(_ liabilities: [Liability]) -> [Liability] {
        liabilities.filter { !$0.isSettled }
    }

    /// Total still owed across all unsettled liabilities, one `Money` per currency (sorted by code).
    static func owedTotals(_ liabilities: [Liability]) -> [Money] {
        var byCode: [String: Money] = [:]
        for liability in unsettled(liabilities) {
            let amount = liability.remainingAmount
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

    /// Unsettled liabilities grouped by type in a stable display order (credit cards first, since the
    /// done-when pairs "credit outstanding + installments"), each with its per-currency subtotal.
    /// Empty groups are omitted; within a group, soonest due first (undated last), then name.
    static func sections(_ liabilities: [Liability]) -> [LiabilitySection] {
        let order: [LiabilityType] = [.creditCard, .installment, .loan, .other]
        let active = unsettled(liabilities)
        return order.compactMap { type in
            let items = active
                .filter { $0.type == type }
                .sorted { ($0.dueDate ?? .distantFuture, $0.name) < ($1.dueDate ?? .distantFuture, $1.name) }
            guard !items.isEmpty else { return nil }
            return LiabilitySection(type: type, liabilities: items, subtotals: owedTotals(items))
        }
    }
}

/// The headline owed figure(s). One line per currency, since owed amounts are never blended via FX.
struct OwedTotalCard: View {
    let totals: [Money]

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            HStack(spacing: ThemeTokens.spaceSM) {
                MuscatIcon(systemName: "creditcard", tone: .iris).accessibilityHidden(true)
                Text("Total owed")
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
            }

            ForEach(totals.isEmpty ? [Money.zero(in: .omr)] : totals, id: \.currency.code) { amount in
                CurrencyAmount(amount, symbolHeight: 22 * ThemeTokens.amountSymbolScale)
                    .font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle1, stepped: ThemeTokens.fontLargeTitle))
                    .foregroundStyle(totals.isEmpty ? ThemeTokens.textPrimary : ThemeTokens.selectedDebit)
            }
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }
}

/// A single liability: name + due date, remaining amount trailing (with "of total" when part-paid).
struct LiabilityRowView: View {
    let liability: Liability

    var body: some View {
        PlanningValueRow(icon: liability.type.icon) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(liability.name)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
        } value: {
            VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                // ACC-08 + UX#12: locale digits + LTR-pinned amount.
                CurrencyAmount(liability.remainingAmount, symbolHeight: 15)
                    .font(ThemeTokens.fontBodyMedium.weight(.semibold))
                    .foregroundStyle(ThemeTokens.selectedDebit)
                    .monospacedDigit()
                if isPartlyPaid {
                    HStack(spacing: ThemeTokens.spaceXS) {
                        Text("of")
                        CurrencyAmount(liability.totalAmount, symbolHeight: 12)
                    }
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.amountSecondary)
                }
            }
        }
        // S7 — honor the user's list density.
        .listRowDensity()
        // A11Y: this row is a Button's label, and `CurrencyAmount` composes the digits/symbol as several
        // Text fragments for LTR-pinned locale-digit layout (ACC-08/UX#12) -- fine sighted, but VoiceOver's
        // default fragment-by-fragment reading can read out of spoken order. State one clean sentence,
        // routed through `Money.displayString` rather than hand-formatting the amount again.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabelText)
    }

    /// "Due 3 Jul 2026", or nil when the liability has no due date. S14-4: rendered in the user's chosen
    /// display calendar.
    private var subtitle: String? {
        guard let dueDate = liability.dueDate else { return nil }
        let date = DisplayDate.abbreviated(dueDate, preference: FeatureFlags.persistedCalendar())
        return String(localized: "Due \(date)")
    }

    /// True when some has been paid down — only meaningful within one currency.
    private var isPartlyPaid: Bool {
        liability.totalAmount.currency == liability.remainingAmount.currency
            && liability.totalAmount.amountMinor > liability.remainingAmount.amountMinor
    }

    /// A11Y: one spoken sentence for the whole row, built from `Money.displayString` rather than the
    /// visually-fragmented `CurrencyAmount` composition.
    private var accessibilityLabelText: String {
        var parts = [liability.name]
        if let subtitle { parts.append(subtitle) }
        if isPartlyPaid {
            parts.append(String(
                localized: "liability.row.a11y.remainingOfTotal",
                defaultValue: "\(liability.remainingAmount.displayString(showCode: true)) remaining of \(liability.totalAmount.displayString(showCode: true))",
                comment: "Accessibility label for a part-paid liability row: remaining amount out of the total owed"
            ))
        } else {
            parts.append(String(
                localized: "liability.row.a11y.remaining",
                defaultValue: "\(liability.remainingAmount.displayString(showCode: true)) remaining",
                comment: "Accessibility label for a liability row's remaining amount"
            ))
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - NF-035 Store-backed list (persistence + log-a-payment lifecycle)

/// Live "What I Owe" backed by `LiabilityStore`: same grouped layout the now-removed pure, value-based
/// `LiabilityListView` used, but reads from the persisted store and adds a swipe-to-"Log payment"
/// affordance (plus a drill-down into `InstallmentScheduleView`) per row. Logging a payment decrements
/// `remainingAmount` and auto-settles the liability at zero (NF-035's engine), so a fully-paid item drops
/// out of the unsettled set on the next render. This is the only "What I Owe" list left — the value-based
/// one was deleted (superseded, always constructed with a fixed list, no store).
struct LiabilityStoreListView: View {
    @ObservedObject var store: LiabilityStore
    /// OPT-006 — repository + accounts + categories so a logged payment also posts a real `.debit`
    /// Transaction (making debt paydown visible in reports/budgets). Optional/empty for the preview seam.
    var repository: (any TransactionRepository)?
    var accounts: [Account] = []
    var categories: [Category] = []
    @State private var paying: Liability?
    private enum LoadState { case checking, ready, failed }
    @State private var loadState: LoadState = .checking
    @State private var recovered = false
    @State private var reloadID = UUID()
    /// F18: which liability sheet to present — add a new one, or edit an existing one.
    @State private var sheet: LiabilitySheet?
    /// UI-N: which liability's amortization schedule to drill into (`InstallmentScheduleView`), reached
    /// via a leading swipe action so it doesn't fight the row's existing tap-to-edit affordance.
    @State private var scheduleFor: Liability?

    var body: some View {
        NavigationStack {
            Group {
                switch loadState {
                case .checking:
                    ProgressView().accessibilityLabel(Text("What I Owe"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed:
                    ContentUnavailableView {
                        Label("liability.load.failed", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("liability.recovery.required")
                    } actions: {
                        Button("Try again", action: reload)
                    }
                case .ready:
                    content
                }
            }
                .background(ThemeTokens.backgroundPrimary.ignoresSafeArea())
                .task(id: reloadID) { await load() }
                .alert("liability.payment.recovered", isPresented: $recovered) {
                    Button("OK", role: .cancel) {}
                }
                .navigationTitle("What I Owe")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { sheet = .add } label: { Label("Add", systemImage: "plus") }
                            .disabled(loadState != .ready)
                    }
                }
                .sheet(item: $paying, onDismiss: reload) { liability in
                    LogPaymentSheet(liability: liability, store: store,
                                    repository: repository, accounts: accounts, categories: categories)
                }
                .sheet(item: $sheet, onDismiss: reload) { which in
                    switch which {
                    case .add:                 LiabilityEditView(store: store)
                    case .edit(let liability): LiabilityEditView(store: store, liability: liability)
                    }
                }
                .navigationDestination(item: $scheduleFor) { liability in
                    InstallmentScheduleView(liability: liability)
                }
        }
    }

    private func reload() {
        loadState = .checking
        reloadID = UUID()
    }

    private func load() async {
        guard store.retryLoad() else {
            loadState = .failed
            return
        }
        do {
            if store.hasPendingPayment {
                guard let repository else { throw TransactionStoreError.stalePosting }
                recovered = try await store.recoverPendingPayment(using: repository)
            }
            loadState = .ready
        } catch {
            loadState = .failed
        }
    }

    @ViewBuilder
    private var content: some View {
        let sections = LiabilityCalculator.sections(store.liabilities)
        if sections.isEmpty {
            ContentUnavailableView {
                Label("Nothing owed", systemImage: "checkmark.seal")
            } description: {
                Text("Track a loan, credit card, or installment so you can see what you owe and plan a payoff.")
            } actions: {
                Button("Add what you owe") { sheet = .add }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            List {
                Section {
                    OwedTotalCard(totals: LiabilityCalculator.owedTotals(store.liabilities))
                        .listRowBackground(ThemeTokens.surface)
                }
                ForEach(sections) { section in
                    Section {
                        ForEach(section.liabilities) { liability in
                            Button { sheet = .edit(liability) } label: {
                                LiabilityRowView(liability: liability)
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(ThemeTokens.surface)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button {
                                    paying = liability
                                } label: {
                                    Label(String(localized: "Log payment"), systemImage: "minus.circle")
                                }
                                .tint(ThemeTokens.semanticCredit)
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                // UI-N: drill down to the amortization schedule (InstallmentScheduleView)
                                // without disturbing the row's existing tap-to-edit behavior.
                                Button {
                                    scheduleFor = liability
                                } label: {
                                    // Reuses the existing "Schedule" string (RecurringListView's section
                                    // header) — no new localization key needed.
                                    Label(String(localized: "Schedule"), systemImage: "calendar")
                                }
                                .tint(ThemeTokens.brand)
                            }
                        }
                    } header: {
                        PlanningValueRow {
                            Text(section.type.displayName)
                        } value: {
                            VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                                ForEach(section.subtotals, id: \.currency.code) { subtotal in
                                    CurrencyAmount(subtotal, symbolHeight: 12)
                                }
                            }
                        }
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.amountSecondary)
                    }
                }
            }
            .muscatPage()
            .listStyle(.insetGrouped)
        }
    }
}

/// Identifies which liability sheet to present (add vs. edit a specific liability).
private enum LiabilitySheet: Identifiable {
    case add
    case edit(Liability)

    var id: String {
        switch self {
        case .add:             return "add"
        case .edit(let l):     return l.id.uuidString
        }
    }
}

/// A minimal "log a payment" form: enter an amount in the liability's currency and apply it. Overpayment
/// is clamped by the store (never pushes the balance negative), and reaching zero auto-settles. Deterministic,
/// offline-first, integer-minor — no AI, no FX.
struct LogPaymentSheet: View {
    private enum Field: Hashable { case payment }
    @FocusState private var focusedField: Field?
    let liability: Liability
    @ObservedObject var store: LiabilityStore
    /// OPT-006 — used to post the paydown as a real `.debit` Transaction from a chosen account.
    var repository: (any TransactionRepository)?
    var accounts: [Account] = []
    var categories: [Category] = []
    @Environment(\.dismiss) private var dismiss

    @State private var amountText: String = ""
    @State private var errorMessage: String?
    /// OPT-006 — the asset account the payment is drawn FROM. Seeded in `.onAppear` to the liability's
    /// linked account when present, otherwise the first account. `nil` only when the user has no accounts.
    @State private var fromAccountId: UUID?

    private var currency: Currency { liability.remainingAmount.currency }

    @State private var isApplying = false
    @State private var needsRecovery = false

    // A debt payment has no FX confirmation step. Never post it to a different currency.
    private var payableAccounts: [Account] {
        accounts.filter { $0.type != .credit && !$0.isArchived && $0.currency == currency }
    }

    /// Live validity: Apply is enabled only when the field parses to a positive amount,
    /// matching the liability/budget editors that disable Save until the draft is valid.
    private var parsedAmount: Money? {
        (try? Money.parse(amountText, currency: currency).money).flatMap { $0.amountMinor > 0 ? $0 : nil }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PlanningValueRow(icon: liability.type.icon) {
                        Text("Liability")
                    } value: {
                        Text(verbatim: liability.name).font(ThemeTokens.fontBodyMedium)
                    }
                    .accessibilityElement(children: .combine)
                    PlanningValueRow {
                        Text("Remaining")
                    } value: {
                        CurrencyAmount(liability.remainingAmount, symbolHeight: 15)
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.selectedDebit)
                    }
                    .accessibilityElement(children: .combine)
                }
                .listRowBackground(ThemeTokens.surface)
                Section {
                    TransactionAmountLine {
                        TextField(Money.zero(in: currency).decimalString, text: $amountText)
                            .focused($focusedField, equals: .payment)
                            .keyboardType(.decimalPad)
                            .numericFieldAlignment()
                            .transactionAmountStyle()
                            .accessibilityLabel(Text("Payment amount"))
                            .accessibilityValue(parsedAmount?.displayString() ?? amountText)
                        Text(verbatim: currency.code)
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.textSecondary)
                            .fixedSize()
                    }
                    Button(String(localized: "Pay full remaining")) {
                        amountText = liability.remainingAmount.decimalString
                    }
                    .font(ThemeTokens.fontBodyMedium)
                    .frame(minHeight: 44)
                } header: {
                    Text("Payment amount")
                } footer: {
                    if let errorMessage {
                        Text(errorMessage).foregroundStyle(ThemeTokens.semanticDebit)
                    }
                }
                .listRowBackground(ThemeTokens.surface)
                // OPT-006 — choose the account the payment is drawn from, so the paydown posts as a real
                // debit and shows up in reports/budgets. Only shown when the user has payable accounts.
                if payableAccounts.isEmpty {
                    Text("Add an active account in the debt currency to log a payment.")
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .listRowBackground(ThemeTokens.surface)
                } else {
                    Section {
                        TransactionAccountPicker(accounts: payableAccounts,
                                                 selected: payableAccounts.first { $0.id == fromAccountId },
                                                 title: "Paid from") { account in
                            fromAccountId = account.id
                        }
                    } footer: {
                        Text(String(localized: "This records a matching expense from that account. If your bank message for the same payment is later imported, you may see both — delete one to avoid double-counting."))
                    }
                    .listRowBackground(ThemeTokens.surface)
                }
            }
            .navigationTitle(String(localized: "Log payment"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: apply) {
                        if isApplying { ProgressView().accessibilityLabel(Text("Apply")) }
                        else { Text("Apply") }
                    }
                        .disabled(parsedAmount == nil || isApplying || needsRecovery || fromAccountId == nil || repository == nil)
                }
            }
            .disabled(isApplying)
            .interactiveDismissDisabled(isApplying)
            .transactionKeyboardDone($focusedField)
            .onAppear {
                // OPT-006 — default the "paid from" account to the liability's linked account when it is a
                // payable (asset) account, otherwise the first payable account.
                if fromAccountId == nil {
                    if let linked = liability.accountId, payableAccounts.contains(where: { $0.id == linked }) {
                        fromAccountId = linked
                    } else {
                        fromAccountId = payableAccounts.first?.id
                    }
                }
            }
        }
    }

    private func apply() {
        guard !isApplying, !needsRecovery, let parsed = parsedAmount else { return }
        isApplying = true
        let account = payableAccounts.first { $0.id == fromAccountId }
        Task {
            defer { isApplying = false }
            do {
                try await Self.record(parsed, on: liability, store: store, repository: repository,
                                      account: account, categories: categories)
                dismiss()
            } catch LiabilityStore.PaymentError.alreadySettled {
                errorMessage = String(localized: "This liability is already settled.")
            } catch {
                needsRecovery = store.hasPendingPayment
                errorMessage = needsRecovery ? String(localized: "liability.payment.pending")
                                             : String(localized: "Could not log payment.")
            }
        }
    }

    /// Commit the actual clamped debit before changing the outstanding debt. The same
    /// account snapshot check used by manual entry rejects an archived or stale account.
    @MainActor
    static func record(_ amount: Money, on liability: Liability, store: LiabilityStore,
                       repository: (any TransactionRepository)?, account: Account?,
                       categories: [Category]) async throws {
        guard let repository, let account, !account.isArchived, account.type != .credit,
              account.currency == amount.currency else { throw TransactionStoreError.stalePosting }
        try await store.postPayment(of: amount, on: liability, from: account, using: repository) { applied in
            debitTransaction(for: liability, applied: applied, accountId: account.id, categories: categories)
        }
    }

    /// OPT-006 — build the debit Transaction that mirrors a liability payment. Pure & testable. Uses the
    /// applied amount (post-clamp), the chosen account, `.debit`, and — when a "Loans" category exists —
    /// files it there; otherwise leaves it uncategorized (still counts in reports). NOT excluded from
    /// reports (the whole point is that debt paydown is visible). Carries a note so a user can recognize
    /// it against a possibly-imported bank message (v1 has no automatic dedup).
    static func debitTransaction(for liability: Liability, applied: Money, accountId: UUID,
                                 categories: [Category]) -> Transaction {
        let loansCategory = categories.first {
            $0.direction == .expense && ($0.nameEn.caseInsensitiveCompare("Loans") == .orderedSame
                || $0.nameEn.caseInsensitiveCompare("Loan") == .orderedSame)
        }
        return Transaction(
            accountId: accountId,
            amount: applied,
            direction: .debit,
            date: Date(),
            merchantName: liability.name,
            categoryId: loansCategory?.id,
            note: String(localized: "Debt payment"),
            excludedFromReports: false
        )
    }
}

/// S15 — why a liability form can't be saved yet, surfaced inline under the form so the user understands
/// what to fix instead of facing a silently-disabled Save.
enum LiabilityFormError: Error, Equatable {
    case missingName
    case invalidTotal
    case nonPositiveTotal
    case invalidRemaining
    case remainingExceedsTotal
    case invalidTerm

    var userMessage: String {
        switch self {
        case .invalidTerm:           return String(localized: "Enter a term from 1 to 600 months.")
        case .missingName:           return String(localized: "Give this debt a name.")
        case .invalidTotal:          return String(localized: "Enter a valid total amount.")
        case .nonPositiveTotal:      return String(localized: "Total owed must be greater than zero.")
        case .invalidRemaining:      return String(localized: "Enter a valid \"still owed\" amount.")
        case .remainingExceedsTotal: return String(localized: "\"Still owed\" can't be more than the total.")
        }
    }
}

/// S15 — SwiftUI-free liability form state so build/validation is pure and unit-testable (mirrors
/// `ManualEntryDraft`). `makeLiability()` is the single place input becomes a domain `Liability`.
/// Deterministic, integer-minor money, no FX, no AI.
struct LiabilityDraft {
    var existing: Liability?
    var name: String = ""
    var type: LiabilityType = .loan
    var currency: Currency = .omr
    var totalText: String = ""
    var remainingText: String = ""
    var hasDueDate: Bool = false
    var dueDate: Date = Date()
    var aprText: String = ""
    var minPaymentText: String = ""
    var termText: String = ""
    var statementDayText: String = ""
    var dueDayText: String = ""

    /// Normalize a user-entered amount before the strict `Money` reader sees it: map Eastern Arabic-Indic
    /// digits (٠–٩) to ASCII, the Arabic decimal mark (٫) to ".", and strip grouping separators (comma,
    /// space, apostrophe, Arabic thousands mark). So "5,000", "5 000" and "٥٠٠٠" all parse — the actual
    /// S15 blocker, since `Money(decimalString:)` rejects any separator.
    static func normalizedAmount(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            switch scalar.value {
            case 0x0660...0x0669:               // Eastern Arabic-Indic digit → ASCII
                out.unicodeScalars.append(UnicodeScalar(scalar.value - 0x0660 + 48)!)
            case 0x06F0...0x06F9:               // Extended (Persian) Arabic-Indic digit → ASCII
                out.unicodeScalars.append(UnicodeScalar(scalar.value - 0x06F0 + 48)!)
            case 0x066B:                        // Arabic decimal separator → "."
                out.append(".")
            case 0x002C, 0x0020, 0x0027, 0x066C, 0x00A0, 0x2009:   // grouping separators → drop
                continue
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Build a `Liability` from the form, or the reason it can't be built (S15: replaces the old
    /// `Liability?`-returning `build()` so the view can show *why* Save is disabled).
    func makeLiability() -> Result<Liability, LiabilityFormError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.missingName) }
        guard let total = try? Money(decimalString: Self.normalizedAmount(totalText), currency: currency) else {
            return .failure(.invalidTotal)
        }
        guard total.amountMinor > 0 else { return .failure(.nonPositiveTotal) }

        // Default remaining to the full total when the user leaves it blank (a brand-new debt).
        let remaining: Money
        if remainingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            remaining = total
        } else if let parsed = try? Money(decimalString: Self.normalizedAmount(remainingText), currency: currency) {
            remaining = parsed
        } else {
            return .failure(.invalidRemaining)
        }
        guard remaining.amountMinor >= 0 else { return .failure(.invalidRemaining) }
        guard remaining.amountMinor <= total.amountMinor else { return .failure(.remainingExceedsTotal) }

        let rawTerm = termText.trimmingCharacters(in: .whitespacesAndNewlines)
        var term: Int?
        if (type == .installment || type == .loan) && !rawTerm.isEmpty {
            guard rawTerm.allSatisfy({ $0.isNumber }), let months = Int(Self.normalizedAmount(rawTerm)),
                  (1...AmortizationCalculator.maxMonths).contains(months) else { return .failure(.invalidTerm) }
            term = months
        }

        // UI2-22: parse the APR as a DECIMAL percent, not an Int — `Int("18.5")` is nil (rate silently
        // dropped) and `Int("18")` loses any fraction. Convert to basis points with rounding; reject negatives.
        let apr = Double(Self.normalizedAmount(aprText))
            .flatMap { $0 >= 0 ? Int(exactly: ($0 * 100).rounded()) : nil }   // % → basis points
        let minPayment = (try? Money(decimalString: Self.normalizedAmount(minPaymentText), currency: currency)).flatMap { $0.amountMinor > 0 ? $0 : nil }
        let statementDay = type == .creditCard ? Int(statementDayText).map { min(28, max(1, $0)) } : nil
        let dueDay = type == .creditCard ? Int(dueDayText).map { min(28, max(1, $0)) } : nil

        return .success(Liability(
            id: existing?.id ?? UUID(),
            accountId: existing?.accountId,
            name: trimmedName,
            type: type,
            totalAmount: total,
            remainingAmount: remaining,
            dueDate: hasDueDate ? dueDate : nil,
            isSettled: existing?.isSettled ?? false,
            createdAt: existing?.createdAt ?? Date(),
            aprBps: apr,
            minimumPayment: minPayment,
            termMonths: term,
            totalRepayable: existing?.totalRepayable.flatMap { $0.currency == currency ? $0 : nil },
            statementDay: statementDay,
            dueDay: dueDay
        ))
    }

    /// The first reason the form can't be saved (nil when valid) — drives the inline hint.
    var validationError: LiabilityFormError? {
        if case .failure(let error) = makeLiability() { return error }
        return nil
    }

    var isValid: Bool {
        if case .success = makeLiability() { return true }
        return false
    }
}

/// F18 — create or edit a liability the user owes. Minimal, premium form: name, kind, currency, the total
/// owed and how much is left, an optional due date, and (for finance intelligence) optional APR / minimum
/// payment, plus statement & due day for credit cards. Saving upserts into the `LiabilityStore`.
/// Deterministic, offline-first, integer-minor money — no FX, no AI.
struct LiabilityEditView: View {
    @FocusState private var focusedField: WritableKeyPath<LiabilityDraft, String>?
    @ObservedObject var store: LiabilityStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let existing: Liability?
    @State private var draft: LiabilityDraft
    @State private var saveFailed = false

    init(store: LiabilityStore, liability: Liability? = nil) {
        self.store = store
        self.existing = liability
        _draft = State(initialValue: LiabilityDraft(
            existing: liability,
            name: liability?.name ?? "",
            type: liability?.type ?? .loan,
            currency: liability?.totalAmount.currency ?? .omr,
            totalText: liability.map { majorString($0.totalAmount) } ?? "",
            remainingText: liability.map { majorString($0.remainingAmount) } ?? "",
            hasDueDate: liability?.dueDate != nil,
            dueDate: liability?.dueDate ?? Date(),
            aprText: liability?.aprBps.map { String(Double($0) / 100) } ?? "",
            minPaymentText: liability?.minimumPayment.map { majorString($0) } ?? "",
            termText: liability?.termMonths.map(String.init) ?? "",
            statementDayText: liability?.statementDay.map(String.init) ?? "",
            dueDayText: liability?.dueDay.map(String.init) ?? ""
        ))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("e.g. Car loan", text: $draft.name)
                        .focused($focusedField, equals: \.name)
                        .accessibilityLabel(Text("Name"))
                }
                .listRowBackground(ThemeTokens.surface)
                Section("Type") {
                    Picker("Type", selection: $draft.type) {
                        ForEach(LiabilityType.allCases, id: \.self) { t in
                            Label(t.displayName, systemImage: t.systemImage).tag(t)
                        }
                    }
                }
                .listRowBackground(ThemeTokens.surface)
                Section("Currency") {
                    Picker("Currency", selection: $draft.currency) {
                        ForEach(Currency.selectable, id: \.code) { c in
                            Text(verbatim: Locale.current.localizedString(forCurrencyCode: c.code)
                                .map { "\($0) · \(c.code)" } ?? c.code).tag(c)
                        }
                    }
                }
                .listRowBackground(ThemeTokens.surface)
                Section {
                    numericField("Total owed", text: \.totalText, money: true,
                                 prompt: Text(verbatim: Money.zero(in: draft.currency).decimalString))
                    numericField("Still owed", text: \.remainingText, money: true)
                } header: {
                    Text("Amount")
                } footer: {
                    Text("How much the debt was in total, and how much is left. Leave \"Still owed\" blank for a brand-new debt — we'll use the full total. \"Still owed\" can't exceed the total.")
                        .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
                }
                .listRowBackground(ThemeTokens.surface)
                Section {
                    Toggle("Has a due date", isOn: $draft.hasDueDate.animation(reduceMotion ? nil : .default))
                    if draft.hasDueDate {
                        DatePicker("Due date", selection: $draft.dueDate, displayedComponents: .date)
                            .environment(\.timeZone, ReportingService.reportCalendar.timeZone)
                    }
                }
                .listRowBackground(ThemeTokens.surface)
                Section {
                    numericField("APR %", text: \.aprText, keyboard: .decimalPad)
                    if draft.type == .installment || draft.type == .loan {
                        numericField("Term in months", text: \.termText)
                    }
                    numericField("Minimum payment", text: \.minPaymentText, money: true)
                    if draft.type == .creditCard {
                        numericField("Statement day", text: \.statementDayText, prompt: Text("1–28"))
                        numericField("Payment due day", text: \.dueDayText, prompt: Text("1–28"))
                    }
                } header: {
                    Text("Finance details (optional)")
                } footer: {
                    Text("Used by the payoff planner and statement reminders. Leave blank if you don't know them.")
                        .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
                }
                .listRowBackground(ThemeTokens.surface)
                if let reason = draft.validationError {
                    Text(reason.userMessage).font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.semanticDebit)
                        .listRowBackground(ThemeTokens.surface)
                }
            }
            .alert("liability.save.failed", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            }
            .navigationTitle(existing == nil ? Text("New liability") : Text("Edit liability"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(!draft.isValid)
                }
            }
            .transactionKeyboardDone($focusedField)
        }
    }

    private func numericField(_ title: LocalizedStringKey, text: WritableKeyPath<LiabilityDraft, String>,
                              keyboard: UIKeyboardType = .numberPad, money: Bool = false,
                              prompt: Text = Text("optional")) -> some View {
        TransactionAmountLine {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            HStack(spacing: ThemeTokens.spaceSM) {
                TextField(title, text: $draft[dynamicMember: text], prompt: prompt)
                    .focused($focusedField, equals: text)
                    .keyboardType(money ? .decimalPad : keyboard)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(minHeight: 44)
                    .accessibilityLabel(Text(title))
                if money {
                    Text(verbatim: draft.currency.code)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .fixedSize()
                }
            }
        }
    }

    private func save() {
        guard case .success(let liability) = draft.makeLiability() else { return }
        guard store.liability(liability.id) == existing, store.upsert(liability) else {
            saveFailed = true
            return
        }
        dismiss()
    }
}

/// Whole/major-unit string for seeding the edit form's text fields from stored minor units.
private func majorString(_ money: Money) -> String {
    let scale = money.currency.minorUnitScale
    if scale == 0 { return String(money.amountMinor) }
    let divisor = Int64(pow(10.0, Double(scale)))
    let whole = money.amountMinor / divisor
    let frac = abs(money.amountMinor % divisor)
    return "\(whole)." + String(format: "%0\(scale)d", frac)
}

// MARK: - Previews

#Preview("Light") {
    // `LiabilityStore` has no seeding init (only `defaults:`) — seed it explicitly into an isolated
    // preview UserDefaults suite, same convention as RecentlyDeletedView's preview.
    let store = LiabilityStore(defaults: UserDefaults(suiteName: "preview.liabilities.light")!)
    SampleData.liabilities.forEach { store.upsert($0) }
    return LiabilityStoreListView(store: store)
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    let store = LiabilityStore(defaults: UserDefaults(suiteName: "preview.liabilities.dark")!)
    SampleData.liabilities.forEach { store.upsert($0) }
    return LiabilityStoreListView(store: store)
        .preferredColorScheme(.dark)
}

#Preview("Nothing owed") {
    LiabilityStoreListView(store: LiabilityStore(defaults: UserDefaults(suiteName: "preview.liabilities.empty")!))
}
