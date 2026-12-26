// Manual add/edit transaction flow; always available even when automation is off.
import SwiftUI

/// Why manual entry doesn't go through `IngestionService`: that service exists to parse + dedupe
/// *incoming text* (forwarded SMS, CSV rows). A hand-entered transaction has no raw message and is
/// authored by the user, so it is certain by definition — there is nothing to parse, nothing to
/// dedupe, and it is stored at `.high` confidence straight to the repository. Manual entry must
/// always work even with automation disabled (product truth #6), so it depends on nothing but the
/// store.

/// Why a draft can't yet be turned into a `Transaction`.
enum ManualEntryError: Error, Equatable {
    case missingAccount
    case invalidAmount(String)
    case nonPositiveAmount
    case missingSettlement

    /// Short, user-facing reason shown inline under the form.
    var userMessage: String {
        switch self {
        case .missingSettlement:
            return String(localized: "posting.settlementRequired", defaultValue: "Enter the exact amount shown on the account statement before saving.")
        case .missingAccount:    return String(localized: "Choose an account.")
        case .invalidAmount:     return String(localized: "Enter a valid amount.")
        case .nonPositiveAmount: return String(localized: "Amount must be greater than zero.")
        }
    }
}

/// The raw form state, kept SwiftUI-free so the validation/build logic is pure and unit-testable
/// (and reusable on Android later). The view owns one of these as `@State`; `makeTransaction`
/// is the single place that turns user input into a domain `Transaction`.
///
/// `currency` is the source of truth for how `amountText` is interpreted (OMR parses 3 decimals,
/// USD 2). A foreign receipt requires a separate, user-confirmed account amount.
struct ManualEntryDraft {
    var accountId: UUID?
    var currency: Currency
    var amountText: String
    var direction: TransactionDirection
    var date: Date
    var merchantName: String
    var note: String
    var categoryId: UUID?
    var bookedAmountText = ""

    mutating func selectAccount(_ account: Account) {
        guard !account.isArchived, account.id != accountId else { return }
        accountId = account.id
        bookedAmountText = ""
        if amountText.isEmpty { currency = account.currency }
    }

    /// MA-08 — normalize the typed amount for the user's locale BEFORE the strict `Money` parse.
    ///
    /// `.decimalPad` in a comma-decimal locale (fr/de/tr/nl/…) offers a **comma** as its only
    /// separator, but `Money.parse` treats an ASCII comma as *grouping* and strips it — so a typed
    /// "1,5" silently became 15.000, a 10x error stored at HIGH confidence. CSV import solved this
    /// with currency-scale-aware separator detection (`CSVImporter.normalizedAmount`, ACC-07);
    /// manual entry applies the same idea, scoped to what a decimal pad can produce:
    ///  1. When the locale's decimal separator is not "." (and not the Arabic "٫", which
    ///     `Money.parse` already maps), the LAST occurrence of that separator is the decimal
    ///     point; any earlier occurrences and any "." are grouping and are dropped.
    ///  2. Otherwise, a LONE ASCII comma with 1…scale trailing digits reads as a decimal
    ///     separator (a pasted "1,5" must not silently 10x). Everything else is left for
    ///     `Money.parse` to validate strictly.
    ///
    /// Pure and locale-injectable for tests; the view path uses `Locale.current`.
    static func normalizedAmountText(_ raw: String, currency: Currency, locale: Locale = .current) -> String {
        let s = Money.foldDigitsToASCII(raw.trimmingCharacters(in: .whitespaces))
        guard !s.isEmpty else { return s }

        let localeSeparator = locale.decimalSeparator ?? "."
        if localeSeparator != ".", localeSeparator != "\u{066B}", s.contains(localeSeparator) {
            // Comma-decimal (or other non-dot) locale: the typed separator IS the decimal point.
            guard let lastSep = s.range(of: localeSeparator, options: .backwards) else { return s }
            let integerPart = String(s[..<lastSep.lowerBound])
                .replacingOccurrences(of: localeSeparator, with: "")
                .replacingOccurrences(of: ".", with: "")   // "." is grouping in these locales
            let fractionPart = String(s[lastSep.upperBound...])
            return integerPart + "." + fractionPart
        }

        // Dot-decimal locale, but the text carries a lone ASCII comma (paste / external keyboard):
        // with 1…scale trailing digits it can only sensibly be a decimal separator for this currency.
        if !s.contains("."), s.filter({ $0 == "," }).count == 1, currency.minorUnitScale > 0 {
            let parts = s.split(separator: ",", omittingEmptySubsequences: false)
            if parts.count == 2 {
                let fraction = parts[1]
                if !fraction.isEmpty, fraction.count <= currency.minorUnitScale,
                   fraction.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    return String(parts[0]) + "." + String(fraction)
                }
            }
        }
        return s
    }

    static func parseAmount(_ raw: String, currency: Currency, locale: Locale) throws -> Money {
        switch MoneyEntry.parse(raw, currency: currency, locale: locale) {
        case .success(let money): return money
        case .failure(.nonPositive): throw ManualEntryError.nonPositiveAmount
        case .failure(.invalid): throw ManualEntryError.invalidAmount(raw)
        }
    }

    /// Build a domain `Transaction`, or report exactly why the input isn't valid yet.
    ///
    /// The amount is always stored as **positive** minor units; `direction` carries the in/out
    /// signal (matching `Transaction`'s invariant), so a leading "-" or a zero amount is rejected
    /// rather than silently flipped. Manual entries are `.high` confidence — the user typed them.
    func makeTransaction(accountCurrency: Currency? = nil, locale: Locale = .current) -> Result<Transaction, ManualEntryError> {
        guard let accountId else { return .failure(.missingAccount) }

        let amount: Money
        do {
            amount = try Self.parseAmount(amountText, currency: currency, locale: locale)
        } catch let error as ManualEntryError {
            return .failure(error)
        } catch {
            return .failure(.invalidAmount(amountText))
        }

        let booked: Money
        if let accountCurrency, accountCurrency != currency {
            guard accountCurrency.code != currency.code,
                  let settlement = try? Self.parseAmount(bookedAmountText, currency: accountCurrency, locale: locale),
                  settlement.amountMinor > 0 else { return .failure(.missingSettlement) }
            booked = settlement
        } else {
            booked = amount
        }

        let merchant = merchantName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        return .success(Transaction(
            accountId: accountId,
            amount: booked,
            originalAmount: booked.currency == currency ? nil : amount,
            direction: direction,
            date: date,
            merchantName: merchant.isEmpty ? nil : merchant,
            categoryId: categoryId,
            confidence: .high,
            note: trimmedNote.isEmpty ? nil : trimmedNote
        ))
    }

    /// Whether the form can be saved as-is (drives the Save button).
    var isValid: Bool {
        if case .success = makeTransaction() { return true }
        return false
    }
}

/// Root supplies the same account scope as the transaction repository. A missing
/// scope must never fall back to live data in previews or a duress session.
private struct ManualEntryAccountKey: EnvironmentKey {
    static let defaultValue: (any AccountRepository)? = nil
}

extension EnvironmentValues {
    var manualEntryAccounts: (any AccountRepository)? {
        get { self[ManualEntryAccountKey.self] }
        set { self[ManualEntryAccountKey.self] = newValue }
    }
}

extension Notification.Name {
    static let manualEntryAccountsChanged = Notification.Name("ghawazi.manualEntryAccountsChanged")
}

struct ManualEntryView: View {
    private let repository: any TransactionRepository
    private let initialAccounts: [Account]
    @Environment(\.manualEntryAccounts) private var activeAccounts

    private var accountRepository: (any AccountRepository)? {
        guard let activeAccounts,
              (repository is DecoyTransactionRepository) == (activeAccounts is DecoyAccountRepository) else {
            return nil
        }
        return activeAccounts
    }

    @State private var showingNewAccount = false
    @State private var createdAccounts: [Account] = []

    private var accounts: [Account] {
        initialAccounts + createdAccounts.filter { created in !initialAccounts.contains { $0.id == created.id } }
    }
    private let categories: [Category]
    private let onSaved: ((Transaction) -> Void)?

    @State private var draft: ManualEntryDraft
    @State private var errorMessage: String?
    @State private var isSaving = false
    private enum AmountField: Hashable { case original, booked }
    @FocusState private var amountField: AmountField?
    @State private var recentMerchants: [String] = []
    @State private var showingCategoryPicker = false
    /// Once the user chooses a category by hand, stop auto-predicting from the merchant.
    @State private var categoryManuallySet = false
    /// EASE-020: dismissible one-time tip (shared dismissal via UserDefaults).
    @ObservedObject private var seenTips = SeenTipsStore.shared
    @Environment(\.dismiss) private var dismiss
    /// A-2: the locale the amount field is parsed against, so the spoken value matches the save path.
    @Environment(\.locale) private var entryLocale

    /// Smart-default keys: remember the last account + direction used here so repeated entries pre-fill
    /// sensibly (most people log many transactions on the same card/direction in a row).
    private static let lastAccountKey = "ghawazi.manualEntry.lastAccountId"
    private static let lastDirectionKey = "ghawazi.manualEntry.lastDirection"

    init(
        repository: any TransactionRepository,
        accounts: [Account],
        preselectedAccountId: UUID? = nil,
        categories: [Category] = [],
        onSaved: ((Transaction) -> Void)? = nil
    ) {
        self.repository = repository
        let accounts = accounts.filter { !$0.isArchived }
        self.initialAccounts = accounts
        self.categories = categories
        self.onSaved = onSaved

        // Default account: an explicit preselection wins; else the last account used here; else the first.
        let remembered = UserDefaults.standard.string(forKey: Self.lastAccountKey).flatMap { UUID(uuidString: $0) }
        let account = accounts.first { $0.id == preselectedAccountId }
            ?? accounts.first { $0.id == remembered }
            ?? accounts.first
        let direction = UserDefaults.standard.string(forKey: Self.lastDirectionKey)
            .flatMap { TransactionDirection(rawValue: $0) } ?? .debit
        _draft = State(initialValue: ManualEntryDraft(
            accountId: account?.id,
            currency: account?.currency ?? .omr,
            amountText: "",
            direction: direction,
            date: Date(),
            merchantName: "",
            note: "",
            categoryId: nil
        ))
    }

    var body: some View {
        NavigationStack {
            form.disabled(isSaving)
                .navigationTitle("New Transaction")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.disabled(isSaving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", action: save)
                            .disabled(!canSave || isSaving)
                    }
                }
                .interactiveDismissDisabled(isSaving)
                .transactionKeyboardDone($amountField)
                .sheet(isPresented: $showingCategoryPicker) {
                    CategoryPickerView(
                        categories: categories,
                        selectedId: draft.categoryId,
                        // Only treat this as a manual override when a real category is chosen; clearing to
                        // "No category" (nil) should let merchant-driven prediction resume (UI1-26).
                        onSelect: { id in draft.categoryId = id; if id != nil { categoryManuallySet = true } }
                    )
                }
                .sheet(isPresented: $showingNewAccount) {
                    if let accountRepository {
                        AccountEditView(repository: accountRepository) { account in
                            guard !account.isArchived else { return }
                            createdAccounts.append(account)
                            draft.selectAccount(account)
                            errorMessage = nil
                        }
                    }
                }
                .onDisappear {
                    // Reload the root account list only after leaving the draft. Reloading
                    // earlier changes the Transactions tab identity and discards this form.
                    if !createdAccounts.isEmpty {
                        Foundation.NotificationCenter.default.post(name: .manualEntryAccountsChanged, object: nil)
                    }
                }
                .task { await loadRecentMerchants() }
        }
    }

    private var selectedAccount: Account? {
        accounts.first { $0.id == draft.accountId }
    }

    private var validatedDraft: Result<Transaction, ManualEntryError> {
        guard let selectedAccount else { return .failure(.missingAccount) }
        return draft.makeTransaction(accountCurrency: selectedAccount.currency, locale: entryLocale)
    }

    private var canSave: Bool {
        if case .success = validatedDraft { return true }
        return false
    }

    private var form: some View {
        Form {
            ContextualTipView(tip: ContextualTips.manualEntry, store: seenTips)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            Section {
                if accounts.isEmpty {
                    Text("Add an account before recording a transaction.")
                } else {
                    TransactionAccountPicker(accounts: accounts, selected: selectedAccount) { account in
                        draft.selectAccount(account)
                    }
                }
                if accountRepository != nil {
                    Button {
                        showingNewAccount = true
                    } label: {
                        Label("onboarding.checklist.addAccount", systemImage: "plus.circle")
                            .frame(minHeight: 44)
                    }
                }
            }

            Section {
                TransactionAmountLine {
                    TextField(amountPlaceholder, text: $draft.amountText)
                        .focused($amountField, equals: .original)
                        .transactionAmountStyle()
                        .keyboardType(.decimalPad)
                        // A3/S14: the amount sits at the leading edge and the currency trails it (number
                        // left / currency right in LTR, mirrored in Arabic), on an expanding frame.
                        //
                        // The alignment itself is `numericFieldAlignment()`, not the plain `.leading`
                        // A3/S14 used: under RTL `.leading` is the trailing edge, and a numeric field
                        // whose text sits there draws NOTHING while it has focus — the user typed a valid
                        // amount into an apparently empty row. See `NumericFieldAlignment`.
                        .numericFieldAlignment()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // A-2 (audit 2026-08-05): the amount is the single most important value on this
                        // screen and VoiceOver had nothing to say about it beyond the raw characters in
                        // the field. The placeholder alone ("0.000") does not identify what is being
                        // typed, and the currency lives in a SEPARATE picker to the trailing side, so a
                        // non-visual user could not tell OMR from USD without hunting for it.
                        //
                        // `accessibilityValue` speaks the parsed amount back — currency-correct and
                        // OMR-3-decimal via `Money.displayString` — so what is announced is what will
                        // actually be saved, not the literal keystrokes. An unparseable draft announces
                        // the entry hint instead of a stale or misleading figure.
                        .accessibilityLabel(String(localized: "manualEntry.amount.a11y.label",
                                                   defaultValue: "Amount",
                                                   comment: "VoiceOver label for the manual-entry amount field"))
                        .accessibilityValue(amountAccessibilityValue)
                    // F21: per-transaction currency. Defaults to the account's currency (set on account
                    // change) but can be overridden to log a one-off foreign-currency entry without
                    // creating a whole foreign-currency account. The picked currency drives how the amount
                    // is parsed (OMR 3-decimal, USD 2-decimal, …).
                    Picker("Currency", selection: currencyCodeSelection) {
                        ForEach(currencyOptions, id: \.code) { currency in
                            Text(currency.code).tag(currency.code)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                TransactionTypePicker(direction: $draft.direction)
            } header: {
                Text("Amount")
            } footer: {
                if selectedAccount != nil, !draft.amountText.isEmpty, case .failure(let error) = validatedDraft, error != .missingSettlement {
                    Text(error.userMessage).foregroundStyle(ThemeTokens.warningText)
                }
            }

            if let account = selectedAccount, account.currency != draft.currency {
                Section {
                    BookedAmountField(text: $draft.bookedAmountText, currency: account.currency)
                        .focused($amountField, equals: .booked)
                } footer: {
                    Text(ManualEntryError.missingSettlement.userMessage)
                }
            }

            Section("Details") {
                DatePicker("Date", selection: $draft.date, displayedComponents: [.date, .hourAndMinute])
                TextField("Merchant (optional)", text: $draft.merchantName)
                    .onChange(of: draft.merchantName) { _, newValue in predictCategory(for: newValue) }
                if !recentMerchants.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            ForEach(recentMerchants, id: \.self) { merchant in
                                Button(merchant) {
                                    draft.merchantName = merchant
                                    predictCategory(for: merchant)
                                }
                                .font(ThemeTokens.fontFootnote)
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                }
                if !categories.isEmpty {
                    Button {
                        showingCategoryPicker = true
                    } label: {
                        TransactionCategoryLabel(category: categories.first { $0.id == draft.categoryId })
                    }
                }
                TextField("Note (optional)", text: $draft.note)
            }
        }
        .safeAreaInset(edge: .top) { TransactionWriteWarning(message: errorMessage) }
    }

    /// Placeholder hints the expected precision: "0.000" for OMR, "0.00" for USD, "0" for JPY.
    private var amountPlaceholder: String {
        draft.currency.minorUnitScale > 0
            ? "0." + String(repeating: "0", count: draft.currency.minorUnitScale)
            : "0"
    }

    /// A-2 — what VoiceOver announces for the amount field: the PARSED amount, spoken with its currency
    /// through `Money.displayString`, so the user hears what will actually be saved rather than the raw
    /// keystrokes. Parsing goes through the same `normalizedAmountText` + `Money(decimalString:)` path
    /// the save uses, so the two can never disagree — an amount that announces as "OMR 12.750" is
    /// exactly the amount that gets stored.
    ///
    /// An empty or unparseable draft announces the entry hint instead of a stale figure: silence would
    /// leave the user unsure whether the field took their input, and echoing a half-typed string
    /// ("12.") as if it were money is worse than saying nothing definite.
    private var amountAccessibilityValue: String {
        let trimmed = draft.amountText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return String(localized: "manualEntry.amount.a11y.empty", defaultValue: "Empty",
                          comment: "VoiceOver value for an empty manual-entry amount field")
        }
        guard let money = try? ManualEntryDraft.parseAmount(trimmed, currency: draft.currency, locale: entryLocale) else {
            return String(localized: "manualEntry.amount.a11y.incomplete", defaultValue: "Incomplete amount",
                          comment: "VoiceOver value when the typed manual-entry amount is not yet a valid number")
        }
        return money.displayString(locale: entryLocale)
    }

    /// F21: currencies offered in the per-transaction picker — the shared selectable list plus any
    /// currency in use by the user's own accounts (and the current draft currency), deduped by code so
    /// the picker always contains a valid tag for the current selection.
    private var currencyOptions: [Currency] {
        var seen = Set<String>()
        var result: [Currency] = []
        for currency in [draft.currency] + accounts.map(\.currency) + Currency.selectable {
            if seen.insert(currency.code).inserted { result.append(currency) }
        }
        return result
    }

    /// UI1-11: drive the currency picker by the stable `code` (a `Hashable` key), not by the whole
    /// `Currency` value. Two `Currency`s can share a code but differ in scale (e.g. a legacy account
    /// currency vs. the `selectable` instance); tagging by value would then leave the picker's
    /// selection unmatched, showing an empty row and letting a later change silently reset the
    /// currency — quietly re-parsing the amount at a different decimal scale. Reading the code and
    /// resolving it back through `currencyOptions` (which always contains the current draft currency)
    /// keeps identity stable.
    private var currencyCodeSelection: Binding<String> {
        Binding(
            get: { draft.currency.code },
            set: { newCode in
                if let match = currencyOptions.first(where: { $0.code == newCode }) {
                    if draft.currency != match { draft.bookedAmountText = "" }
                    draft.currency = match
                }
            }
        )
    }

    /// Pre-fill the category from the learning loop when the user enters/picks a known merchant — unless
    /// they have already chosen one by hand. Deterministic and offline (same rule the ingestion path uses).
    private func predictCategory(for merchant: String) {
        guard !categoryManuallySet else { return }
        let predicted = ManualEntrySuggestions.predictedCategory(forMerchant: merchant, using: LearnedRuleStore.loadLearner())
        draft.categoryId = predicted   // nil clears it again if the merchant becomes unknown
    }

    /// Load recent merchants for the quick-pick chips. Best-effort — a fetch failure just shows no chips.
    ///
    /// PERF-14: fetch only the newest 50 rows (bounded, date-sorted, index-backed) instead of reading
    /// the entire history with `fetchAll()` just to derive a handful of distinct recent merchants for
    /// a frequently opened sheet.
    private func loadRecentMerchants() async {
        guard let transactions = try? await repository.fetch(query: TransactionQuery(limit: 50)) else { return }
        recentMerchants = ManualEntrySuggestions.recentMerchants(from: transactions)
    }

    private func save() {
        // UI1-12: block re-entry for the whole async insert window. Setting `isSaving` before the
        // await (and guarding on it) prevents a rapid double-tap — or a re-tap after a transient
        // failure — from enqueuing a second insert and creating a duplicate transaction.
        guard !isSaving else { return }
        switch validatedDraft {
        case .failure(let error):
            errorMessage = error.userMessage
        case .success(let transaction):
            errorMessage = nil
            isSaving = true
            Task {
                do {
                    if let store = repository as? TransactionStore, let selectedAccount {
                        try await store.insertManual(transaction, expectedAccount: selectedAccount)
                    } else {
                        try await repository.insert(transaction)
                    }
                    rememberDefaults(transaction)
                    feedLearnerIfNeeded(transaction)
                    onSaved?(transaction)
                    dismiss()
                } catch {
                    errorMessage = String(localized: "Couldn't save. Please try again.")
                    isSaving = false
                }
            }
        }
    }

    /// Remember the account + direction for the next manual entry's defaults.
    private func rememberDefaults(_ transaction: Transaction) {
        UserDefaults.standard.set(transaction.accountId.uuidString, forKey: Self.lastAccountKey)
        UserDefaults.standard.set(transaction.direction.rawValue, forKey: Self.lastDirectionKey)
    }

    /// A manual entry with a merchant + category is itself a "this merchant is this category" signal, so
    /// feed it into the same self-feeding loop as a parse correction — manual and automatic intake then
    /// categorize a merchant identically over time.
    private func feedLearnerIfNeeded(_ transaction: Transaction) {
        guard let categoryId = transaction.categoryId,
              let merchant = transaction.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !merchant.isEmpty else { return }
        LearnedRuleStore.record(merchant: merchant, categoryId: categoryId)
    }
}

/// Keep the input alive when the layout changes so the keyboard and selection survive.
struct TransactionAmountLine<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let content: Content

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ThemeTokens.spaceXS))
            : AnyLayout(HStackLayout(spacing: ThemeTokens.spaceSM))
        layout { content }
    }
}

extension View {
    /// A keyboard toolbar can get a negative frame while iOS pushes detail.
    /// Keep the dismiss action in the safe area only while a field has focus.
    func transactionKeyboardDone<Field: Hashable>(_ focus: FocusState<Field?>.Binding) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if focus.wrappedValue != nil {
                Button("Done") { focus.wrappedValue = nil }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    .padding(.horizontal, ThemeTokens.spaceMD)
                    .background(.regularMaterial)
            }
        }
    }

    func transactionAmountStyle() -> some View {
        font(ThemeTokens.amountFont(base: ThemeTokens.fontTitle1, stepped: ThemeTokens.fontLargeTitle))
            .monospacedDigit()
            .frame(minHeight: 44)
    }
}

struct TransactionTypePicker: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var direction: TransactionDirection
    var title: LocalizedStringKey = "Type"

    private var choices: some View {
        Picker(title, selection: $direction) {
            Text("Expense").tag(TransactionDirection.debit)
            Text("Income").tag(TransactionDirection.credit)
            Text("Transfer").tag(TransactionDirection.transfer)
        }
    }

    var body: some View {
        if typeSize.isAccessibilitySize {
            choices.pickerStyle(.menu)
        } else {
            choices.pickerStyle(.segmented)
        }
    }
}

/// The complete account name and disambiguating reference can wrap independently
/// of the menu indicator. Preserve the native menu and selected-item checkmark.
struct TransactionAccountPicker: View {
    let accounts: [Account]
    let selected: Account?
    var title: LocalizedStringKey = "Account"
    @Environment(\.dynamicTypeSize) private var typeSize
    let select: (Account) -> Void

    var body: some View {
        Menu {
            Picker(title, selection: Binding<UUID?>(
                get: { selected?.id },
                set: { id in
                    if let account = accounts.first(where: { $0.id == id }) { select(account) }
                }
            )) {
                ForEach(accounts) { account in
                    Text(account.displayNameWithReference).tag(Optional(account.id))
                }
            }
            .pickerStyle(.inline)
        } label: {
            Group {
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            icon
                            caption
                            Spacer(minLength: 0)
                            indicator
                        }
                        name
                    }
                } else {
                    HStack(spacing: ThemeTokens.spaceSM) {
                        icon
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                            caption
                            name
                        }
                        Spacer(minLength: 0)
                        indicator
                    }
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("transaction.account")
        .accessibilityLabel(Text(title))
        .accessibilityValue(displayName)
    }

    private var displayName: String {
        selected?.displayNameWithReference ?? String(localized: "Unassigned")
    }

    private var icon: some View {
        MuscatIcon(systemName: selected?.type.systemImage ?? "wallet.bifold", tone: .sky)
            .accessibilityHidden(true)
    }

    private var caption: some View {
        Text(title).font(ThemeTokens.fontSubheadline).foregroundStyle(ThemeTokens.textSecondary)
    }

    private var name: some View {
        Text(verbatim: displayName)
            .font(ThemeTokens.fontBodyMedium)
            .foregroundStyle(ThemeTokens.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var indicator: some View {
        Image(systemName: "chevron.up.chevron.down")
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(ThemeTokens.brand)
            .accessibilityHidden(true)
    }
}

struct TransactionCategoryLabel: View {
    let category: Category?

    var body: some View {
        HStack(spacing: 12) {
            MuscatIcon(category: category).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text("Category")
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(ThemeTokens.textSecondary)
                Text(category?.localizedName() ?? String(localized: "None"))
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Image(systemName: "chevron.forward")
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textTertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

/// A failed save must remain visible even when the user is editing the first field.
struct TransactionWriteWarning: View {
    let message: String?

    var body: some View {
        if let message {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.warningText)
                .padding(ThemeTokens.spaceMD)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ThemeTokens.backgroundPrimary)
        }
    }
}

struct BookedAmountField: View {
    @Binding var text: String
    let currency: Currency
    @Environment(\.locale) private var locale

    var body: some View {
        let label = String(localized: "posting.bookedAmount", defaultValue: "Amount on statement")
        let value = try? MoneyEntry.parse(text, currency: currency, locale: locale).get()
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            Text(label).font(ThemeTokens.fontFootnote)
            TransactionAmountLine {
                TextField(Money.zero(in: currency).decimalString, text: $text)
                    .transactionAmountStyle()
                    .keyboardType(.decimalPad)
                    .numericFieldAlignment()
                    .accessibilityLabel(label)
                    .accessibilityValue(value?.displayString(locale: locale) ?? currency.code)
                Text(currency.code)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            if !text.isEmpty, (value?.amountMinor ?? 0) <= 0 {
                Text(ManualEntryError.invalidAmount(text).userMessage)
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.warningText)
            }
        }
    }
}

#Preview {
    ManualEntryView(
        repository: AppEnvironment.preview().repository,
        accounts: SampleData.accounts
    )
}
