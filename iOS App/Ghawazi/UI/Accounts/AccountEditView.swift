// Create or edit an account/card, including cash accounts.
import SwiftUI

/// Human-readable labels for account types. Kept in the UI layer (not the domain model) so
/// `AccountType` stays a pure, Apple-free value usable on Android later. Shared by the list and edit
/// screens. Localized strings arrive with the broader Arabic pass; English placeholders for now.
extension AccountType {
    var displayName: String {
        switch self {
        case .debit:   return String(localized: "Current / Debit")
        case .credit:  return String(localized: "Credit Card")
        case .savings: return String(localized: "Savings")
        case .cash:    return String(localized: "Cash")
        }
    }

    var systemImage: String {
        switch self {
        case .debit:   return "building.columns"
        case .credit:  return "creditcard"
        case .savings: return "banknote"
        case .cash:    return "dollarsign.circle"
        }
    }
}

/// Why a draft can't yet be turned into an `Account`.
enum AccountDraftError: Error, Equatable {
    case emptyName
    case missingBank
    /// NF-038 UI (last-4 assist, feature request 2026-07-31): the "Last 4 Digits" field has 1-3 or 5+
    /// digits after stripping non-digits. Empty is valid (the field is optional) — only a PARTIAL/
    /// malformed entry is an error, so this never fires for a user who simply leaves it blank.
    case invalidLast4

    /// Short, user-facing reason shown inline under the form.
    var userMessage: String {
        switch self {
        case .emptyName:   return String(localized: "Enter a name for this account.")
        case .missingBank: return String(localized: "Enter the bank for this account.")
        case .invalidLast4:
            return String(localized: "Enter exactly 4 digits, or leave this blank.")
        }
    }
}

/// Raw form state, kept SwiftUI-free so validation/build is pure and unit-testable (and reusable on
/// Android later). The view owns one as `@State`; `makeAccount` is the single place that turns input
/// into a domain `Account`.
///
/// Cash accounts have no institution, so a cash draft drops `bankName` regardless of what was typed;
/// every other type requires a bank. Editing reuses the same draft and passes the existing id back
/// into `makeAccount(existingId:)` so an edit updates in place rather than creating a duplicate.
struct AccountDraft {
    var name: String
    var bankName: String
    var type: AccountType
    var currency: Currency
    var isArchived: Bool

    /// Fields the form doesn't yet expose an editor for (NF-036/037/051): opening balance, credit limit,
    /// IBAN tail, and ownership share. Seeded from the edited account and carried straight back into
    /// `makeAccount` so an edit-save preserves them instead of resetting to defaults — which would break
    /// net worth, credit utilization, and joint-ownership math.
    var openingBalance: Money?
    var openingBalanceAsOf: Date?
    var creditLimit: Money?
    /// NF-038: not form-editable — no UI writes this directly; kept only so an edit-save round-trips
    /// whatever `ibanTail` an import/sync already set, unchanged (mirrors the other not-yet-editable
    /// fields above).
    var ibanTail: String?
    var ownershipShareBasisPoints: Int

    /// Last-4 assist (feature request, 2026-07-31) — the form-editable "Last 4 Digits" field. Holds ONLY
    /// the raw digits the user typed (already Arabic-Indic-normalized and non-digit-stripped as they
    /// type — see `AccountEditView`'s `TextField` binding), never the `"****"`-prefixed
    /// `Account.maskedReference` convention; `makeAccount()` is the single place that converts between
    /// the two. Empty means "no last-4 set" (optional field, matching `Account.maskedReference == nil`).
    var last4Input: String = ""

    /// Currencies offered in the picker. OMR first (launch market); the rest cover the MENA roadmap.
    // F22: offer the full set of currencies the FX/scale layer already knows, via the shared
    // `Currency.selectable` list (Oman → Gulf → MENA → global), instead of just 5.
    static let selectableCurrencies: [Currency] = Currency.selectable

    static func empty() -> AccountDraft {
        AccountDraft(name: "", bankName: "", type: .debit, currency: .omr, isArchived: false)
    }

    init(name: String, bankName: String, type: AccountType, currency: Currency, isArchived: Bool) {
        self.name = name
        self.bankName = bankName
        self.type = type
        self.currency = currency
        self.isArchived = isArchived
        self.ownershipShareBasisPoints = Account.fullOwnershipBasisPoints
    }

    /// Seed a draft from an existing account for editing. Carries the not-yet-editable fields verbatim
    /// so saving an edit round-trips them unchanged.
    ///
    /// `last4Input` is seeded from `maskedReference`'s trailing digit run ONLY when that run is exactly
    /// 4 digits (our `"****NNNN"` convention, and the only shape this field can express) — e.g.
    /// `"****1017"` → `"1017"`. A `maskedReference` in some other shape (never produced by this UI, but
    /// possible via sync/import from before this feature) is a rare edge case: it seeds nothing here, so
    /// re-saving with the field left blank clears it, exactly as if the user cleared a value they typed.
    init(account: Account) {
        self.name = account.name
        self.bankName = account.bankName ?? ""
        self.type = account.type
        self.currency = account.currency
        self.isArchived = account.isArchived
        self.openingBalance = account.openingBalance
        self.openingBalanceAsOf = account.openingBalanceAsOf
        self.creditLimit = account.creditLimit
        self.ibanTail = account.ibanTail
        self.ownershipShareBasisPoints = account.ownershipShareBasisPoints
        let trailing = Account.trailingDigits(account.maskedReference ?? "")
        self.last4Input = trailing.count == 4 ? trailing : ""
    }

    /// Last-4 assist (feature request, 2026-07-31) — normalizes `raw` (Arabic-Indic digits folded to
    /// Latin via the SAME `TemplateRegex.normalize` the parser uses, then every non-digit character
    /// stripped) and validates it. `nil` result means "valid and empty" (the field is optional); a
    /// non-nil, non-4-digit result means invalid. Pure/static so the view's live inline-error footer and
    /// `makeAccount`'s save-time gate share exactly one rule.
    static func normalizedLast4Digits(_ raw: String) -> String {
        TemplateRegex.normalize(raw).filter { $0.isASCII && $0.isNumber }
    }

    /// Build a domain `Account`, or report exactly why the input isn't valid yet. Pass `existingId`
    /// when editing so the account keeps its identity; omit it to mint a new account.
    func makeAccount(existingId: UUID? = nil) -> Result<Account, AccountDraftError> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return .failure(.emptyName) }

        let bank: String?
        if type == .cash {
            bank = nil   // cash has no institution, whatever was typed
        } else {
            let trimmedBank = bankName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedBank.isEmpty else { return .failure(.missingBank) }
            bank = trimmedBank
        }

        // NF-038 UI: exactly 4 digits, or empty (optional). Stored with the existing `"****NNNN"`
        // convention (`Account.disambiguationReference`/`displayNameWithReference`,
        // `AccountFeatureItemsTests`) so every reader of `maskedReference` is unchanged.
        let digits = Self.normalizedLast4Digits(last4Input)
        let resolvedMaskedReference: String?
        if digits.isEmpty {
            resolvedMaskedReference = nil
        } else if digits.count == 4 {
            resolvedMaskedReference = "****" + digits
        } else {
            return .failure(.invalidLast4)
        }

        return .success(Account(
            id: existingId ?? UUID(),
            name: trimmedName,
            bankName: bank,
            type: type,
            currency: currency,
            isArchived: isArchived,
            openingBalance: openingBalance,
            openingBalanceAsOf: openingBalanceAsOf,
            creditLimit: creditLimit,
            maskedReference: resolvedMaskedReference,
            ibanTail: ibanTail,
            ownershipShareBasisPoints: ownershipShareBasisPoints
        ))
    }

    /// Whether the form can be saved as-is (drives the Save button).
    var isValid: Bool {
        if case .success = makeAccount() { return true }
        return false
    }
}

/// A minimal, premium-feeling form for creating or editing an account/card.
///
/// Two entry points: the add init starts from an empty draft and inserts on save; the edit init
/// seeds from an existing account and updates in place (the id is preserved). On save the account is
/// written to the repository and `onSaved` fires so the list can refresh and the sheet dismiss.
struct AccountEditView: View {
    private let repository: any AccountRepository
    private let editingId: UUID?
    private let onSaved: ((Account) -> Void)?
    /// S18 — the account being edited (edit mode), so a manual balance adjustment can re-notify `onSaved`
    /// to refresh the list/detail balance. nil in add mode (where the adjust button is not offered).
    private let editingAccount: Account?

    @State private var draft: AccountDraft
    @State private var errorMessage: String?
    @State private var isSaving = false
    /// NF-047 — drives the manual balance-adjust / reconcile sheet (edit mode only).
    @State private var isAdjustingBalance = false
    @Environment(\.dismiss) private var dismiss

    /// Create a new account.
    init(repository: any AccountRepository, onSaved: ((Account) -> Void)? = nil) {
        self.repository = repository
        self.editingId = nil
        self.onSaved = onSaved
        self.editingAccount = nil
        _draft = State(initialValue: .empty())
    }

    /// Edit an existing account (keeps its id).
    init(repository: any AccountRepository, account: Account, onSaved: ((Account) -> Void)? = nil) {
        self.repository = repository
        self.editingId = account.id
        self.onSaved = onSaved
        self.editingAccount = account
        _draft = State(initialValue: AccountDraft(account: account))
    }

    private var isEditing: Bool { editingId != nil }

    var body: some View {
        NavigationStack {
            form
                .navigationTitle(isEditing ? "Edit Account" : "New Account")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", action: save)
                            .disabled(!draft.isValid || isSaving)
                    }
                }
                .sheet(isPresented: $isAdjustingBalance) {
                    balanceAdjustSheet
                }
        }
    }

    /// NF-047 — the manual balance-adjust sheet, wired to the persisted ledger. Only reachable in edit
    /// mode (the button lives behind `isEditing`), so `editingId` is non-nil here; if it somehow isn't,
    /// fall back to an empty view rather than presenting a no-op form.
    @ViewBuilder
    private var balanceAdjustSheet: some View {
        if let accountId = editingId {
            let ledger = BalanceLedgerStore.load()
            BalanceAdjustView(
                accountName: draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                currency: draft.currency,
                currentBalance: ledger.knownBalance(accountId: accountId),
                onApply: { target, asOf in
                    applyBalanceAdjustment(accountId: accountId, target: target, asOf: asOf)
                    isAdjustingBalance = false
                    // S18: notify the host so the account list/detail recomputes and the new balance shows.
                    if let account = editingAccount { onSaved?(account) }
                },
                onCancel: { isAdjustingBalance = false }
            )
        }
    }

    /// Persist a manual balance correction: re-anchor the on-device ledger to `target` as of `asOf`. The
    /// signed delta `applyManualAdjustment` returns is the audit figure the host would log; we discard it
    /// here since this screen owns no audit surface. Deterministic, free, offline — no AI, no network.
    private func applyBalanceAdjustment(accountId: UUID, target: Money, asOf: Date) {
        var ledger = BalanceLedgerStore.load()
        ledger.applyManualAdjustment(accountId: accountId, target: target, date: asOf)
        BalanceLedgerStore.save(ledger)
    }

    private var form: some View {
        Form {
            Section("Name") {
                TextField(namePlaceholder, text: $draft.name)
            }

            Section {
                Picker("Type", selection: $draft.type) {
                    ForEach(AccountType.allCases, id: \.self) { type in
                        Label(type.displayName, systemImage: type.systemImage).tag(type)
                    }
                }
            } header: {
                Text("Type")
            } footer: {
                if draft.type == .cash {
                    Text("A cash wallet has no bank. Track physical cash here and include it in combined-cash balances.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }

            // Cash has no institution, so the bank field is hidden for it.
            if draft.type != .cash {
                Section {
                    TextField("e.g. Bank Muscat", text: $draft.bankName)
                } header: {
                    Text("Bank")
                } footer: {
                    // F23: make the requirement explicit so it's clear why Save stays disabled until the
                    // bank/card account names its institution (cash accounts, which need none, hide this).
                    Text("Required for bank and card accounts.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }

                // Last-4 assist (feature request, 2026-07-31): optional, helps the deterministic parser
                // attribute an incoming bank message to THIS account (`AccountReferenceAttributor`) and
                // lets multi-card users tell two same-bank rows apart in lists/pickers
                // (`Account.displayNameWithReference`). Hidden for cash — a wallet has no card/bank
                // messages to match. A11Y: the numeric keyboard alone doesn't announce the 4-digit
                // requirement to VoiceOver, so the footer/error text carries it in words too.
                Section {
                    TextField("1234", text: last4Binding)
                        .keyboardType(.numberPad)
                        .accessibilityLabel(Text("Last 4 Digits"))
                } header: {
                    Text("Last 4 Digits")
                } footer: {
                    if let last4ValidationMessage {
                        // Shares the "Error: %@" a11y framing convention with the save-time `errorMessage`
                        // banner below (see its own `.accessibilityLabel`) — visible text stays the plain
                        // message; VoiceOver additionally hears the "Error:" prefix.
                        Text(last4ValidationMessage)
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                            .accessibilityLabel(String(
                                localized: "a11y.form.errorPrefix",
                                defaultValue: "Error: \(last4ValidationMessage)",
                                comment: "Accessibility label prefixing a form validation/save error with 'Error:' for VoiceOver"
                            ))
                    } else {
                        Text("Optional. Helps Ghawazi match bank messages to this account and tell cards apart in lists.")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                }
            }

            Section("Currency") {
                Picker("Currency", selection: $draft.currency) {
                    ForEach(AccountDraft.selectableCurrencies, id: \.code) { currency in
                        // UX#17: show the locale's currency name with the ISO code ("ريال عماني · OMR" /
                        // "Omani Rial · OMR") instead of a bare "OMR".
                        Text(verbatim: Locale.current.localizedString(forCurrencyCode: currency.code)
                            .map { "\($0) · \(currency.code)" } ?? currency.code)
                            .tag(currency)
                    }
                }
            }

            if isEditing {
                // NF-047 — manual balance reconcile. FREE-tier (no gate): manual entry always works,
                // deterministic and offline. Only offered when editing, since a new account has no id /
                // ledger anchor to correct yet.
                Section {
                    Button {
                        isAdjustingBalance = true
                    } label: {
                        Label("Adjust balance", systemImage: "slider.horizontal.3")
                    }
                } footer: {
                    Text("Post a one-time correction to set this account's balance. Later activity re-anchors from the figure you enter.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }

                Section {
                    Toggle("Archived", isOn: $draft.isArchived)
                } footer: {
                    Text("Archived accounts are hidden from lists but keep their transaction history.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.warningText)
                        // A11Y: color alone marks this as an error; a VoiceOver user swiping through the
                        // form gets no "Error" framing from the red/orange text alone. State it explicitly.
                        // Shared key: the same "Error: %@" framing is reused wherever a form shows an
                        // inline validation/save error as plain colored text (see DuressPINSetupView).
                        .accessibilityLabel(String(
                            localized: "a11y.form.errorPrefix",
                            defaultValue: "Error: \(errorMessage)",
                            comment: "Accessibility label prefixing a form validation/save error with 'Error:' for VoiceOver"
                        ))
                }
            }
        }
    }

    /// Cash wallets read naturally with a wallet-style hint instead of a bank-account one.
    private var namePlaceholder: String {
        draft.type == .cash ? String(localized: "e.g. Cash Wallet") : String(localized: "e.g. Bank Muscat Current")
    }

    /// Last-4 assist (feature request, 2026-07-31) — normalizes on every keystroke: Arabic-Indic digits
    /// (٠-٩) fold to Latin (the app is Arabic-first; a user on an Arabic keyboard types these), then any
    /// remaining non-digit character is silently dropped (standard numeric-field behavior — with the
    /// `.numberPad` keyboard this only ever catches a paste), and the result is capped at 4 characters so
    /// typing past the limit is a no-op rather than producing a string `makeAccount` would reject. This is
    /// normalization, not validation — a 1-3 digit in-progress entry is left as-is (not silently coerced
    /// to empty or rejected) so `last4ValidationMessage` below has something honest to describe.
    private var last4Binding: Binding<String> {
        Binding(
            get: { draft.last4Input },
            set: { newValue in
                draft.last4Input = String(AccountDraft.normalizedLast4Digits(newValue).prefix(4))
            }
        )
    }

    /// Live inline-validation message for the "Last 4 Digits" field, or `nil` when it's valid (empty, or
    /// exactly 4 digits) — the CAPTURE requirement for "a clear inline validation message, not a silent
    /// rejection." Shares its wording and its digit-count rule with `AccountDraftError.invalidLast4`
    /// (`makeAccount()`'s save-time gate), so the live footer and the save-blocking error never disagree.
    private var last4ValidationMessage: String? {
        let digits = AccountDraft.normalizedLast4Digits(draft.last4Input)
        guard !digits.isEmpty, digits.count != 4 else { return nil }
        return AccountDraftError.invalidLast4.userMessage
    }

    /// JI-04 — pure, unit-testable re-check of the free account cap at save time. Only applies to a
    /// net-new insert (`isEditing == false`); edits and restores are exempt by policy (a restore isn't
    /// routed through this view at all, and an edit never changes the account count).
    static func evaluateSaveCap(isEditing: Bool, currentAccountCount: Int, tier: Tier) -> EntitlementDecision {
        guard !isEditing else { return .allowed }
        return EntitlementService(tier: tier).evaluateAddAccount(activeAccountCount: currentAccountCount)
    }

    private func save() {
        switch draft.makeAccount(existingId: editingId) {
        case .failure(let error):
            errorMessage = error.userMessage
        case .success(let account):
            errorMessage = nil
            isSaving = true
            Task {
                do {
                    if let editingAccount, let store = repository as? AccountStore {
                        try await store.change(account, expected: editingAccount)
                    } else if isEditing {
                        try await repository.update(account)
                    } else {
                        try await repository.insert(account)
                    }
                    onSaved?(account)
                    dismiss()
                } catch {
                    errorMessage = String(localized: "Couldn't save. Please try again.")
                    isSaving = false
                }
            }
        }
    }
}

// MARK: - Previews

#Preview("New") {
    let env = AppEnvironment.preview()
    return AccountEditView(repository: env.accountRepository)
        .environmentObject(env)
        .environmentObject(env.featureFlags)
}

#Preview("Edit") {
    let env = AppEnvironment.preview()
    return AccountEditView(
        repository: env.accountRepository,
        account: SampleData.accounts[1]
    )
    .environmentObject(env)
    .environmentObject(env.featureFlags)
}
