// View/edit a single transaction; any field the parser (or a past entry) got wrong is fixable here.
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Pure, SwiftUI-free edit state for one transaction, so validation/build logic is unit-testable and
/// reusable on Android later. Seeded from an existing `Transaction`, it **preserves identity**
/// (id / createdAt) and the fields this screen doesn't touch (confidence —
/// review-clearing is v0.4.3's explicit job), and rebuilds a `Transaction` from the edited values.
/// `categoryId` is editable here (the picker is v0.4.4). Validation matches manual entry: amount is
/// positive minor units, direction carries the sign — so a leading "-" or a zero amount is rejected
/// rather than silently flipped.
///
/// `currency` is fixed to the transaction's existing currency: this screen edits a transaction, it
/// allows reassignment only to an active account in the booked currency.
struct TransactionEditDraft {
    let id: UUID
    var accountId: UUID
    let createdAt: Date
    let confidence: Confidence
    let status: TransactionStatus   // preserved verbatim; this screen doesn't edit settlement state
    let currency: Currency
    let originalAmount: Money?
    /// Preserved verbatim so an untouched draft rebuilds an identical transaction (change detection)
    /// and a normal save never wipes the retained source — purging raw is a separate, explicit action.
    let rawMessage: String?
    /// LP-5 (design decision B) — the provenance snapshot as loaded; carried through unchanged unless
    /// the corresponding field is actually edited (see `makeTransaction()`, which re-stamps just the
    /// changed field(s) as `.userSource` — the strongest possible source). `nil` for manual entry, a
    /// legacy row, or any transaction with no snapshot to carry.
    let fieldProvenance: [String: FieldProvenanceEntry]?

    /// LP-5 — the values as loaded, kept only to detect which field(s) were actually edited (compared
    /// against the live `var`s below in `makeTransaction()`). A value type has no back-reference to the
    /// source `Transaction`, so this keeps the "what changed" check self-contained rather than requiring
    /// every call site to also pass the original transaction back in.
    private let baselineAmountText: String
    private let baselineDirection: TransactionDirection
    private let baselineDate: Date
    private let baselineMerchantName: String

    var amountText: String
    var direction: TransactionDirection
    var date: Date
    var merchantName: String
    var note: String
    var categoryId: UUID?
    /// FB2-51 — read-only here, but carried through the edit round-trip so saving never drops it.
    var location: String?
    /// 121 — personal vs business. Editable here (the toggle below); carried through the round-trip so
    /// a normal edit never silently drops the business tag (which would remove the row from VAT /
    /// expense-export / freelance views).
    var isBusiness: Bool
    /// Task 102 — carried verbatim so a normal edit doesn't resurrect a row the user excluded from reports.
    let excludedFromReports: Bool

    // MARK: - D-1 — fields this screen does not edit, carried verbatim
    //
    // These five were absent from the draft entirely, so `makeTransaction()` fell through to their
    // defaults in `Transaction.init` (`tags: []`, `splits: nil`, `reference: nil`,
    // `linkedTransferId: nil`, `isSampleData: false`). The effect was silent data loss on EVERY save:
    // correcting a typo in a merchant name was enough to wipe all five, with nothing on screen to
    // suggest it and no way to undo it.
    //
    // Four of them are load-bearing, which is why this is data loss rather than cosmetic:
    //   • `reference`   — the Stage-14 guarantee that every transaction carries one, and the key
    //                     `DuplicateDetector` dedups bank messages on. Clearing it can let the same
    //                     bank message re-import as a second transaction.
    //   • `linkedTransferId` — pairs the two halves of a transfer. Clearing one side ORPHANS the other,
    //                     which still points back at this row; the pair can no longer be resolved.
    //   • `splits`      — the bill-split result (`BillSplitCalculator`), unreachable from this screen
    //                     and therefore unrecoverable once dropped.
    //   • `isSampleData` — the fabricated-data honesty flag. Resetting it to `false` promotes seeded or
    //                     decoy rows into the user's real ledger, which is the exact confusion
    //                     `PROJECT_DESCRIPTION.md` introduced the flag to make impossible.
    //
    // They are `let`, not `var`: this screen has no UI for any of them, so "carry verbatim" is the
    // whole contract — the same treatment `rawMessage`, `location` and `excludedFromReports` already
    // get above. A future screen that genuinely edits one should promote it to `var` deliberately.
    let tags: [String]
    let splits: [TransactionSplit]?
    let reference: String?
    let linkedTransferId: UUID?
    let isSampleData: Bool

    init(transaction: Transaction) {
        id = transaction.id
        accountId = transaction.accountId
        createdAt = transaction.createdAt
        categoryId = transaction.categoryId
        confidence = transaction.confidence
        status = transaction.status
        currency = transaction.amount.currency
        originalAmount = transaction.originalAmount
        rawMessage = transaction.rawMessage
        fieldProvenance = transaction.fieldProvenance
        amountText = transaction.amount.decimalString   // e.g. OMR 12500 → "12.500"
        direction = transaction.direction
        date = transaction.date
        merchantName = transaction.merchantName ?? ""
        note = transaction.note ?? ""
        location = transaction.location
        isBusiness = transaction.isBusiness
        excludedFromReports = transaction.excludedFromReports
        // D-1 — see the declarations above; these are seeded here purely so `makeTransaction()` can
        // hand them back unchanged.
        tags = transaction.tags
        splits = transaction.splits
        reference = transaction.reference
        linkedTransferId = transaction.linkedTransferId
        isSampleData = transaction.isSampleData
        baselineAmountText = amountText
        baselineDirection = direction
        baselineDate = date
        baselineMerchantName = merchantName
    }

    /// Rebuild the transaction with edited values, or report why the input isn't valid yet.
    /// Reuses the module's amount-validation error (`ManualEntryError`) since the rule is identical;
    /// `.missingAccount` can't occur here because an edited transaction always has its account.
    func makeTransaction(locale: Locale = .current) -> Result<Transaction, ManualEntryError> {
        let amount: Money
        do {
            amount = try ManualEntryDraft.parseAmount(amountText, currency: currency, locale: locale)
        } catch let error as ManualEntryError {
            return .failure(error)
        } catch {
            return .failure(.invalidAmount(amountText))
        }
        guard amount.amountMinor > 0 else { return .failure(.nonPositiveAmount) }

        let merchant = merchantName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        return .success(Transaction(
            id: id,
            accountId: accountId,
            amount: amount,
            originalAmount: originalAmount,
            direction: direction,
            date: date,
            merchantName: merchant.isEmpty ? nil : merchant,
            categoryId: categoryId,
            confidence: confidence,
            status: status,
            note: trimmedNote.isEmpty ? nil : trimmedNote,
            location: location,
            rawMessage: rawMessage,
            excludedFromReports: excludedFromReports,
            isBusiness: isBusiness,
            // D-1 — carried verbatim. Omitting these let `Transaction.init`'s defaults silently reset
            // them on every save; `TransactionEditDraftCarriesEveryFieldTests` now pins that the draft
            // round-trip is lossless for the WHOLE model, not just the fields listed today.
            isSampleData: isSampleData,
            tags: tags,
            splits: splits,
            reference: reference,
            linkedTransferId: linkedTransferId,
            fieldProvenance: stampedFieldProvenance(),
            createdAt: createdAt
        ))
    }

    /// LP-5 (design decision B) — `fieldProvenance`, with any field the user actually edited in THIS
    /// draft re-stamped `.userSource` (every other field's entry — and its score — is left exactly as
    /// parsed). Pure comparison against the loaded baseline, so opening and saving unchanged never
    /// touches the snapshot.
    private func stampedFieldProvenance() -> [String: FieldProvenanceEntry]? {
        var map = fieldProvenance
        func stamp(_ kind: ParsedFieldKind) {
            var entries = map ?? [:]
            entries[kind.rawValue] = FieldProvenanceEntry(source: FieldProvenanceEntry.userSource, score: 1.0)
            map = entries
        }
        if amountText != baselineAmountText { stamp(.amount) }
        if direction != baselineDirection { stamp(.direction) }
        if date != baselineDate { stamp(.date) }
        if merchantName != baselineMerchantName { stamp(.merchant) }
        return map
    }

    var isValid: Bool {
        if case .success = makeTransaction() { return true }
        return false
    }

    /// Whether the edited transaction differs from `original` — so Save isn't offered for a no-op.
    func hasChanges(from original: Transaction) -> Bool {
        if case .success(let edited) = makeTransaction() { return edited != original }
        return false
    }
}

/// Builds the short, plain-language "why this category" line shown in the detail view (v0.7.4).
///
/// Trust over magic: when an *imported* transaction (one with a retained raw message — so its category
/// came from the premium AI categorization step, v0.7.1, not manual entry) still carries the category
/// the import assigned, explain it in one sentence. Once the user overrides the category here it is
/// their choice, so the AI explanation is withdrawn (`currentCategoryId != originalCategoryId`). Pure
/// and bilingual-name-aware, so it is unit-testable without rendering.
enum CategoryExplanation {
    static func text(
        importedRawMessage: String?,
        originalCategoryId: UUID?,
        currentCategoryId: UUID?,
        merchant: String?,
        categories: [Category],
        locale: Locale = .current
    ) -> String? {
        guard importedRawMessage != nil,
              let originalCategoryId,
              currentCategoryId == originalCategoryId,
              let category = categories.first(where: { $0.id == originalCategoryId })
        else { return nil }

        let name = category.localizedName(locale: locale)
        let trimmedMerchant = merchant?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedMerchant, !trimmedMerchant.isEmpty {
            return String(localized: "AI suggested \(name) from the merchant “\(trimmedMerchant)”.")
        }
        return String(localized: "AI suggested \(name) from the imported message.")
    }
}

/// NF-010 — which editable field(s) the review system thinks are weakest, so the editor can tint the
/// one(s) that actually need a second look instead of presenting every field plain.
///
/// The rich per-field `ParseResult` confidence is transient (it lives only at ingestion time and is
/// **not** stored on `Transaction` — see `ReviewReason`'s docstring), so this derives field attention
/// from the signals the persisted row still carries, mirroring `ReviewReason`'s own logic at field
/// granularity. Pure and currency-aware, so it is unit-testable without rendering. Returns an empty set
/// for a fully trusted (high-confidence) transaction — quiet by default.
enum FieldAttention {
    enum Field: Hashable { case amount, date }

    /// The set of fields worth flagging for a transaction, given its owning account's currency.
    static func fields(confidence: Confidence, amountCurrency: Currency, accountCurrency: Currency?) -> Set<Field> {
        guard confidence.level != .high else { return [] }
        // An FX amount that differs from the account's home currency (or OMR when unknown) is the most
        // actionable: it can be mis-scaled, so flag the amount. This matches ReviewReason's first branch.
        let home = accountCurrency?.code ?? Currency.omr.code
        if amountCurrency.code != home { return [.amount] }
        switch confidence.level {
        case .low:    return [.amount, .date]   // low confidence: both required fields deserve a look
        case .medium: return [.date]            // medium: the date is the usual soft spot
        case .high:   return []
        }
    }

    static func fields(for transaction: Transaction, account: Account?) -> Set<Field> {
        fields(confidence: transaction.confidence,
               amountCurrency: transaction.amount.currency,
               accountCurrency: account?.currency)
    }
}

/// NF-013 — builds a clean, shareable single-line (plus optional detail lines) text for one transaction
/// so a user can copy/share a row out as plain text. Distinct from CSV/PDF *report* export: this is one
/// human-readable transaction, not a machine round-trip. Pure and locale-aware, so it is unit-testable.
enum TransactionShareText {
    /// `merchant · ±amount · date · account[ · reference]`, with optional note on its own line.
    static func make(
        for transaction: Transaction,
        accountName: String?,
        reference: String? = nil,
        locale: Locale = .current,
        calendar: Calendar = .current
    ) -> String {
        let merchant = transaction.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sign = !transaction.status.affectsBalance || transaction.direction == .transfer ? "" : (transaction.direction == .debit ? "-" : "+")
        let amount = transaction.hasUnconfirmedAttemptAmount ? transaction.displayAmountString(locale: locale) : sign + transaction.amount.displayString(locale: locale, showCode: true)

        var dateFormatter = Date.FormatStyle(date: .abbreviated, time: .shortened)
        dateFormatter.calendar = calendar
        dateFormatter.locale = locale
        let date = transaction.date.formatted(dateFormatter)

        var parts: [String] = []
        if let merchant, !merchant.isEmpty { parts.append(merchant) }
        parts.append(amount)
        parts.append(date)
        if let accountName, !accountName.isEmpty { parts.append(accountName) }
        if let reference = reference?.trimmingCharacters(in: .whitespacesAndNewlines), !reference.isEmpty {
            parts.append(reference)
        }
        var line = parts.joined(separator: " · ")
        if let note = transaction.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            line += "\n" + note
        }
        return line
    }
}

/// NF-007 — pure transfer-pair detection. An inter-account move shows as a phantom debit on one account
/// **and** a credit on another; this finds the matching opposite-direction, same-amount, near-time row so
/// the editor can offer "Mark as transfer to…". Deterministic (rule-based), offline, free. It only
/// *identifies* the counterpart; persisting the link needs a `Transaction` field owned elsewhere
/// (reported as a cross-file need for NF-007), so this is the safe, self-contained half.
enum TransferPairing {
    /// Default window for "near-time": transfers usually settle within a few minutes on both legs.
    static let defaultWindow: TimeInterval = 60 * 60
    private static let referencedWindow: TimeInterval = 6 * 24 * 60 * 60

    /// Match only transfer IDs explicitly labelled in the retained source. Display or synthesized
    /// transaction references and bare numbers have no bank provenance.
    private static func bankTransferReference(for transaction: Transaction) -> String? {
        guard let raw = transaction.rawMessage else { return nil }
        return TemplateRegex.firstGroup(
            in: raw,
            pattern: #"\b(?:txn\s+id|transfer\s+ref|ref)\s*[.:]?\s*((?:BNZWMB|BMCT|MTHQ|IZZB|NBOMMB)[a-z0-9]{8,12})\b"#
        )
    }

    static func candidateWindow(for transaction: Transaction) -> TimeInterval {
        bankTransferReference(for: transaction) == nil ? defaultWindow : referencedWindow
    }

    /// The best counterpart candidate for `transaction` among `candidates`, or `nil` if none qualifies.
    /// A candidate must be: a different transaction, on a different account, the exact opposite direction,
    /// and the same amount. A labelled bank reference requires a unique match, even if the bank
    /// posted the other leg on a later day. Unreferenced rows retain the short-window suggestion.
    static func counterpart(
        for transaction: Transaction,
        in candidates: [Transaction],
        window: TimeInterval = defaultWindow
    ) -> Transaction? {
        // T1: a transfer-typed entry is not one leg of a debit/credit pair, so it has no opposite-direction
        // counterpart to detect — don't let the binary ternary fall through and hunt for a phantom debit.
        guard transaction.direction != .transfer, transaction.status == .posted,
              transaction.linkedTransferId == nil else { return nil }
        let opposite: TransactionDirection = transaction.direction == .debit ? .credit : .debit
        let compatible = candidates.filter { other in
            other.id != transaction.id
                && other.accountId != transaction.accountId
                && other.direction == opposite
                && other.status == .posted
                && other.linkedTransferId == nil
                && other.amount == transaction.amount
        }
        if let reference = bankTransferReference(for: transaction) {
            let matching = compatible.filter {
                bankTransferReference(for: $0) == reference
                    && abs($0.date.timeIntervalSince(transaction.date)) <= referencedWindow
            }
            return matching.count == 1 ? matching.first : nil
        }
        return compatible
            .filter {
                bankTransferReference(for: $0) == nil
                    && abs($0.date.timeIntervalSince(transaction.date)) <= window
            }
            .min { lhs, rhs in
                let dl = abs(lhs.date.timeIntervalSince(transaction.date))
                let dr = abs(rhs.date.timeIntervalSince(transaction.date))
                if dl != dr { return dl < dr }
                return lhs.createdAt > rhs.createdAt
            }
    }
}

/// A minimal, premium detail/edit screen. Pushed from the transaction list (navigation arrives with
/// the badge tap in v0.4.2), so it does **not** wrap itself in a `NavigationStack`. On Save the
/// transaction is updated in the repository and `onSaved` fires so the presenter can refresh the
/// list — which is how an edit reflects back in it.
struct TransactionDetailView: View {
    private let original: Transaction
    private let repository: any TransactionRepository
    private let accounts: [Account]
    private let categories: [Category]
    /// PERF-105 / PERF-106 — id→value maps built once at init so per-render account/category resolution
    /// is an O(1) dictionary read instead of a linear `first { $0.id == … }` scan of the whole array.
    private let accountsById: [UUID: Account]
    private let categoriesById: [UUID: Category]
    private let normalizer: MerchantNormalizer
    /// Task 49 — user merchant-alias merges, loaded ONCE for this screen's lifetime (immutable `original`
    /// transaction, so a merge made elsewhere while this screen is open is picked up on next open, not
    /// mid-session) and reused everywhere a merchant name is normalized for display or matching —
    /// `canonicalMerchantKey`, `merchantSuggestion`, and the "apply to future" back-fill. Never re-read
    /// per render.
    private let resolver: MerchantAliasResolver
    /// J1-05 — feeds `ReportWrongParseButton` in the Source section. Threaded as an explicit init
    /// parameter (mirroring how `repository` is passed to `RawMessageView`) rather than read from an
    /// environment object, with a default so existing call sites keep compiling; a caller that wants the
    /// app-wide instance (sharing its telemetry + "reported" state) passes `AppEnvironment.parseFeedback`.
    private let parseFeedback: ParseFeedbackService
    private let onSaved: ((Transaction) -> Void)?
    /// PERF-107 — the canonical merchant key for `original`. `original` is immutable, so this normalizes
    /// once at init instead of re-running the locale-aware `normalize()` on every render/edit. `nil` when
    /// the row has no merchant to pivot on.
    private let merchantKey: String?

    @Environment(\.locale) private var entryLocale
    @State private var bookedAmountText = ""
    @State private var reviewedPosting: Transaction?
    private enum EditorField: Hashable { case amount, booked, merchant, note }
    @FocusState private var editorField: EditorField?
    @State private var draft: TransactionEditDraft
    @State private var errorMessage: String?
    @State private var isSaving = false
    /// SH-030 — the privacy-lock glyph scales with Dynamic Type rather than staying a fixed 40pt.
    @ScaledMetric(relativeTo: .largeTitle) private var lockIconSize: CGFloat = 40
    @State private var showingCategoryPicker = false
    /// Task 50 — when on, a category change is also applied to this merchant's other uncategorized
    /// transactions and remembered for future ones. Defaults to the user's preference.
    @State private var applyToFuture = AutoCategorizePreference.isOn()
    /// The retained raw source text, if any. Drives the "Original message" entry point and is cleared
    /// in place when the user purges it — kept separate from the draft so deleting raw doesn't look
    /// like an unsaved edit.
    @State private var currentRaw: String?
    @State private var rawToAudit: RawAudit?
    /// NF-013 — the share sheet's text payload (nil when not presenting).
    @State private var shareText: ShareItem?
    /// NF-015 — drives the "Duplicate" sheet that opens manual entry pre-seeded from this row.
    @State private var showingDuplicate = false
    /// NF-017 — when set, presents the in-screen "all transactions at this merchant" sheet.
    @State private var merchantHistory: MerchantHistory?
    @State private var loadingMerchantHistory = false
    /// NF-007 — the detected opposite-leg of a possible inter-account transfer (nil until/unless found).
    /// Surfacing only: linking the pair so it drops out of spend/income needs a `Transaction` field owned
    /// by another file (reported as a cross-file need), so the detail screen presents the match for now.
    @State private var transferCandidate: Transaction?
    @State private var checkingTransfer = false
    /// T4 — true while a link/unlink write is in flight, so the buttons disable.
    @State private var isLinking = false
    /// SH-030 — for a privacy-locked category, the whole detail's sensitive fields stay concealed until a
    /// fresh biometric/passcode reveal (the raw-message reveal is gated separately and even more strictly,
    /// SH-029). Seeded in `init` so a locked transaction never flashes its amount before the gate runs.
    @State private var isDetailRevealed: Bool
    @State private var isRevealing = false
    private let authenticator: BiometricAuthenticator
    @Environment(\.dismiss) private var dismiss

    init(
        transaction: Transaction,
        repository: any TransactionRepository,
        accounts: [Account] = [],
        categories: [Category] = [],
        normalizer: MerchantNormalizer = MerchantNormalizer(),
        resolver: MerchantAliasResolver = MerchantAliasStore.loadResolver(),
        authenticator: BiometricAuthenticator = LABiometricAuthenticator(),
        parseFeedback: ParseFeedbackService = ParseFeedbackService(telemetry: Telemetry()),
        onSaved: ((Transaction) -> Void)? = nil
    ) {
        self.original = transaction
        self.repository = repository
        self.accounts = accounts
        self.categories = categories
        self.accountsById = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.categoriesById = Dictionary(categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.normalizer = normalizer
        self.resolver = resolver
        // PERF-107 — resolve the canonical merchant key once (from the immutable `transaction`).
        self.merchantKey = Self.canonicalMerchantKey(for: transaction, normalizer: normalizer, resolver: resolver)
        self.authenticator = authenticator
        self.parseFeedback = parseFeedback
        self.onSaved = onSaved
        _draft = State(initialValue: TransactionEditDraft(transaction: transaction))
        _currentRaw = State(initialValue: transaction.rawMessage)
        // SH-030: conceal a privacy-locked transaction's body up-front, but only when the device can
        // actually evaluate biometrics/passcode — otherwise reveal immediately so a passcode-less device
        // is never locked out of its own data (mirrors RawMessageView / AppLockService.enable()).
        let locked = transaction.categoryId.map { CategoryPrivacyLockStore.persistedLockedIds().contains($0) } ?? false
        _isDetailRevealed = State(initialValue: !(locked && authenticator.canEvaluate()))
    }

    /// Identifiable wrapper so the raw-audit sheet captures a stable text for its lifetime, even after
    /// `currentRaw` is nilled by a delete.
    private struct RawAudit: Identifiable {
        let id = UUID()
        let text: String
    }

    /// NF-013 — Identifiable text payload for the share sheet.
    private struct ShareItem: Identifiable {
        let id = UUID()
        let text: String
    }

    /// NF-017 — a resolved merchant key plus the rows at that merchant, captured for the history sheet.
    /// J1-13: `fetchFailed` distinguishes "the fetch itself threw" from "this merchant genuinely has no
    /// other transactions" — both used to render as the same "0 transactions" summary.
    private struct MerchantHistory: Identifiable {
        let id = UUID()
        let merchant: String
        let currency: Currency
        let rows: [Transaction]
        var fetchFailed: Bool = false
    }

    private var account: Account? {
        accountsById[draft.accountId]
    }

    /// NF-010 — the field(s) the review system thinks are weakest, for tinting in the editor.
    private var fieldsNeedingAttention: Set<FieldAttention.Field> {
        FieldAttention.fields(for: original, account: account)
    }

    /// NF-017 / PERF-107 — the canonical merchant key for a row, or nil when it has no merchant to pivot
    /// on. Static + pure so it can be resolved once in `init` (the source transaction is immutable) rather
    /// than re-running the locale-aware `normalize()` on every render.
    private static func canonicalMerchantKey(for transaction: Transaction,
                                             normalizer: MerchantNormalizer,
                                             resolver: MerchantAliasResolver) -> String? {
        guard let name = transaction.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        let canonical = normalizer.normalize(name, applying: resolver)
        return canonical.isEmpty ? nil : canonical
    }

    /// SH-030 — true when this transaction sits in a category the user has marked privacy-locked
    /// (Task 106). Read without a live store instance so it stays a pure, side-effect-free check. The
    /// raw-message reveal is gated regardless (SH-029, the raw SMS is the most sensitive on-device
    /// string), so this is surfaced for the rest of the detail screen and to document the locked case.
    private var categoryPrivacyLocked: Bool {
        guard let categoryId = original.categoryId else { return false }
        return CategoryPrivacyLockStore.persistedLockedIds().contains(categoryId)
    }

    /// The "why this category" explanation for an AI-assigned category, or nil when there is nothing to
    /// explain (manual entry, no category, or the user has overridden the import's category this session).
    private var categoryExplanation: String? {
        CategoryExplanation.text(
            importedRawMessage: original.rawMessage,
            originalCategoryId: original.categoryId,
            currentCategoryId: draft.categoryId,
            merchant: original.merchantName,
            categories: categories
        )
    }

    /// A canonical merchant suggestion when the typed name matches a known alias and differs from it.
    /// `nil` means nothing to suggest (blank, unknown, or already canonical).
    private var merchantSuggestion: String? {
        let trimmed = draft.merchantName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = normalizer.normalize(trimmed, applying: resolver)
        return normalized != trimmed ? normalized : nil
    }

    private var needsSettlement: Bool {
        guard let account else { return false }
        return original.status.affectsBalance && original.amount.currency != account.currency
    }

    private var editedTransaction: Result<Transaction, ManualEntryError> {
        let result = draft.makeTransaction(locale: entryLocale)
        guard needsSettlement, let account else { return result }
        guard case .success(let edited) = result, edited.amount == original.amount,
              let amount = try? ManualEntryDraft.parseAmount(bookedAmountText, currency: account.currency, locale: entryLocale),
              let posted = edited.booking(amount, on: account) else { return .failure(.missingSettlement) }
        return .success(posted)
    }

    private var canSave: Bool {
        guard !isSaving, case .success(let value) = editedTransaction else { return false }
        return value != original
    }

    var body: some View {
        Group {
            if isDetailRevealed {
                detailForm
            } else {
                lockedGate
            }
        }
        .navigationTitle("Transaction")
        .navigationBarTitleDisplayMode(.inline)
        .transactionKeyboardDone($editorField)
    }

    private var trailingChevron: some View {
        Image(systemName: "chevron.forward")
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(ThemeTokens.textTertiary)
            .accessibilityHidden(true)
    }

    /// SH-030 — the concealment screen shown for a privacy-locked transaction until a fresh unlock. The
    /// sensitive fields (amount, merchant, raw message) are never built into the hierarchy behind it, so
    /// they can't surface in a screenshot or the app switcher before the user authenticates.
    private var lockedGate: some View {
        VStack(spacing: ThemeTokens.spaceLG) {
            Image(systemName: "lock.fill")
                .font(.system(size: lockIconSize))
                .foregroundStyle(ThemeTokens.textSecondary)
                .accessibilityHidden(true)
            Text("This transaction is in a privacy-locked category.")
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                Task { await revealDetail() }
            } label: {
                if isRevealing {
                    ProgressView()
                } else {
                    Label(String(localized: "Unlock to view"), systemImage: "faceid")
                }
            }
            .disabled(isRevealing)
        }
        .padding(ThemeTokens.spaceLG)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detailForm: some View {
        Form {
            Section("Amount") {
                if repository is TransactionStore,
                   accounts.contains(where: { $0.id != original.accountId && original.canReassign(to: $0) }) {
                    TransactionAccountPicker(
                        accounts: accounts.filter { $0.id == original.accountId || original.canReassign(to: $0) },
                        selected: account
                    ) { destination in
                        guard draft.accountId != destination.id else { return }
                        draft.accountId = destination.id
                        bookedAmountText = ""
                    }
                    .disabled(isSaving)
                } else if let account {
                    LabeledContent("Account", value: account.displayNameWithReference)
                }
                if original.status != .posted {
                    LabeledContent("Status") { StatusPill(status: original.status) }
                }
                if let receipt = draft.originalAmount {
                    PlanningValueRow {
                        Text(String(localized: "posting.original", defaultValue: "Original amount"))
                    } value: {
                        CurrencyAmount(receipt, symbolHeight: 15)
                            .font(ThemeTokens.fontBodyMedium)
                    }
                    Text(String(localized: "posting.bookedAmount", defaultValue: "Amount on statement"))
                        .font(ThemeTokens.fontFootnote)
                }
                if needsSettlement, let account {
                    Text(String(localized: "posting.needsReview", defaultValue: "Not included in balances. Check the account and statement amount."))
                        .foregroundStyle(ThemeTokens.warningText)
                    if original.isSplitParent || original.linkedTransferId != nil || original.originalAmount != nil
                        || original.amount.currency.code == account.currency.code {
                        Text(String(localized: "posting.reviewLinks", defaultValue: "Review the account currency, splits and transfer links before changing this entry."))
                    } else {
                        BookedAmountField(text: $bookedAmountText, currency: account.currency)
                            .focused($editorField, equals: .booked)
                    }
                    Text(String(localized: "posting.original", defaultValue: "Original amount"))
                        .font(ThemeTokens.fontFootnote)
                }
                if original.hasUnconfirmedAttemptAmount {
                    Text(String(localized: "integrity.parsedEvidence", defaultValue: "This retained parsed value may be a balance. The attempted charge is not established; it does not affect your settled balance or spending."))
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                TransactionAmountLine {
                    TextField(amountPlaceholder, text: $draft.amountText)
                        .focused($editorField, equals: .amount)
                        .transactionAmountStyle()
                        .keyboardType(.decimalPad)
                        .numericFieldAlignment()
                        .accessibilityLabel(String(localized: "manualEntry.amount.a11y.label", defaultValue: "Amount"))
                        .moneyEntryAccessibility(draft.amountText, currency: draft.currency)
                        .disabled(needsSettlement)
                    Text(draft.currency.code)
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                MoneyEntryFeedback(text: draft.amountText, currency: draft.currency, showWhenEmpty: true)
                // NF-010 — flag the amount when the parser scored it weakest, so review draws the eye here.
                if fieldsNeedingAttention.contains(.amount) {
                    attentionHint(String(localized: "Check this amount — imported with low confidence."))
                }
                TransactionTypePicker(direction: $draft.direction)
            }

            Section("Details") {
                DatePicker("Date", selection: $draft.date, displayedComponents: [.date, .hourAndMinute])
                // NF-010 — flag the date when it's the weak field on a low/medium-confidence import.
                if fieldsNeedingAttention.contains(.date) {
                    attentionHint(String(localized: "Check this date — imported with low confidence."))
                }
                // PART B — when empty, the placeholder shows the SAME "Unknown merchant" label the list
                // row/review queue already substitute (`TransactionListViewModel.unknownMerchant`) instead
                // of a differently-worded "(optional)" hint, so opening a row that displayed as Unknown
                // reads consistently here too. Purely a placeholder: typing anything replaces it at once,
                // and the field stays fully editable — including from blank, unlike the stale generic hint.
                TextField(TransactionListViewModel.unknownMerchant, text: $draft.merchantName)
                    .focused($editorField, equals: .merchant)
                if let suggestion = merchantSuggestion {
                    Button {
                        draft.merchantName = suggestion
                    } label: {
                        Label(String(localized: "Use “\(suggestion)”"), systemImage: "wand.and.stars")
                            .font(ThemeTokens.fontFootnote)
                    }
                }
                Button {
                    showingCategoryPicker = true
                } label: {
                    TransactionCategoryLabel(category: draft.categoryId.flatMap { categoriesById[$0] })
                }
                // Task 50 — offer to apply the chosen category to this merchant's future (and existing
                // uncategorized) transactions. Shown only when a category is set and changed.
                if draft.categoryId != nil, draft.categoryId != original.categoryId {
                    Toggle(String(localized: "Apply to future transactions here"), isOn: $applyToFuture)
                }
                if let categoryExplanation {
                    Label(categoryExplanation, systemImage: "sparkles")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .labelStyle(.titleAndIcon)
                }
                TextField("Note (optional)", text: $draft.note)
                    .focused($editorField, equals: .note)
                // 121 — personal/business separation. Surfaces the existing `isBusiness` flag so this
                // row counts toward VAT, the expense-report export, and freelance income. FREE feature.
                Toggle(String(localized: "Mark as business"), isOn: $draft.isBusiness)
            }

            if account?.isCash == false || original.confidence.level != .high || currentRaw != nil
                || (merchantKey != nil && (account != nil || original.status != .posted)) || draft.location?.isEmpty == false {
                Section("Source") {
                    if let account {
                        // PART A — a `.cash` account has no institution concept at all (row omitted, as
                        // before); any other account with a blank/absent `bankName` shows the bilingual
                        // "Unknown" label instead of silently omitting the whole row.
                        if !account.isCash {
                            let bank = account.bankName?.trimmingCharacters(in: .whitespacesAndNewlines)
                            LabeledContent("Bank", value: (bank?.isEmpty == false ? bank! : Institution.unknown.localizedName()))
                        }
                    }
                    // FB2-51 — branch/location (read-only).
                    if let location = draft.location, !location.isEmpty {
                        LabeledContent("Location", value: location)
                    }
                    // FIX 7(b) — a decline-flagged parse (`ReviewReason.text(...needsDeclineConfirmation:)`)
                    // is NOT wired in here yet: it would need to show even at `.high` confidence (see that
                    // function's doc comment), but `Transaction`/the store don't persist the flag past
                    // `IngestionService.storeAndClassify` today, so there is no `Bool` to read for a row
                    // fetched back out of the repository. Reported as a cross-file need (`Transaction`
                    // needs a persisted equivalent, or `IngestionService.makeTransaction` needs to floor
                    // `confidence` when `result.needsDeclineConfirmation` is set) — both outside this
                    // file's ownership. `ReviewReason` is ready to consume the flag the moment either lands.
                    if original.confidence.level != .high {
                        LabeledContent("Confidence") {
                            ConfidenceBadge(level: original.confidence.level)
                        }
                        if let reason = ReviewReason.text(for: original, account: account) {
                            Text(reason)
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                        // LP-5 (design decision B) — supplementary hint pointing at the single field with
                        // the weakest parse provenance, sourced from `Transaction.fieldProvenance`. Display
                        // only; never a second source of truth for the confidence badge/reason above.
                        if let hint = ReviewReason.weakestProvenanceHint(original) {
                            Text(hint)
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(ThemeTokens.textTertiary)
                        }
                    }
                    // NF-017 — pivot to every transaction at this merchant, making detail a hub instead of
                    // a dead-end editor. Feeds the same MerchantInsights grouping the merchant report uses.
                    if merchantKey != nil {
                        Button {
                            Task { await loadMerchantHistory() }
                        } label: {
                            HStack {
                                Label(seeAllAtMerchantTitle, systemImage: "chart.bar.doc.horizontal")
                                    .foregroundStyle(ThemeTokens.textPrimary)
                                Spacer()
                                if loadingMerchantHistory {
                                    ProgressView()
                                } else {
                                    trailingChevron
                                }
                            }
                        }
                        .disabled(loadingMerchantHistory)
                    }
                    if let raw = currentRaw {
                        Button {
                            rawToAudit = RawAudit(text: raw)
                        } label: {
                            HStack {
                                Text("Original message")
                                    .foregroundStyle(ThemeTokens.textPrimary)
                                Spacer()
                                // SH-029 / SH-030 — the reveal is biometric-gated; show a lock glyph so
                                // the gate (and a privacy-locked category) is signalled before tapping.
                                Image(systemName: categoryPrivacyLocked ? "lock.fill" : "doc.plaintext")
                                    .foregroundStyle(ThemeTokens.textSecondary)
                                trailingChevron
                            }
                        }
                    }
                    // J1-05 — the parser-feedback loop was built (Task 101 / `ParseFeedbackService`) but
                    // never mounted anywhere, so it was unreachable. Shown only for transactions that
                    // actually went through the parser (a retained raw source, or a confidence below
                    // high) — a manual entry (always `.high`, never a raw message) has nothing to report.
                    if currentRaw != nil || original.confidence.level != .high {
                        ReportWrongParseButton(transaction: original, feedback: parseFeedback)
                    }
                }
            }

            // NF-013 / NF-015 — get this one row out (copy/share) or seed a new entry from it. Both are
            // deterministic, offline, free-tier conveniences; kept in their own section so the form stays calm.
            Section {
                Button {
                    shareText = ShareItem(text: TransactionShareText.make(
                        for: original,
                        accountName: account?.name
                    ))
                } label: {
                    Label(String(localized: "Copy or share details"), systemImage: "square.and.arrow.up")
                }
                Button {
                    showingDuplicate = true
                } label: {
                    Label(String(localized: "Duplicate transaction"), systemImage: "plus.square.on.square")
                }
                // NF-007 / T4 — recognise this row as half of an inter-account transfer. Finds the
                // near-time, same-amount, opposite-direction leg on another account so the pair can be linked
                // and hidden from spend/income (both legs keep their real direction, so balances stay right).
                // Deterministic, rule-based, offline.
                if original.linkedTransferId != nil {
                    Label(String(localized: "Linked as a transfer"), systemImage: "arrow.left.arrow.right")
                        .foregroundStyle(ThemeTokens.textSecondary)
                    Button(role: .destructive) {
                        unlinkTransfer()
                    } label: {
                        Label(String(localized: "Unlink transfer"), systemImage: "link.badge.minus")
                    }
                    .disabled(isLinking)
                } else {
                    Button {
                        Task { await detectTransfer() }
                    } label: {
                        HStack {
                            Label(String(localized: "Mark as transfer to…"), systemImage: "arrow.left.arrow.right")
                            Spacer()
                            if checkingTransfer { ProgressView() }
                        }
                    }
                    .disabled(checkingTransfer || isLinking || needsSettlement)
                    if let transferCandidate {
                        Text(transferMatchDescription(transferCandidate))
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        Button {
                            linkTransfer(transferCandidate)
                        } label: {
                            Label(String(localized: "Link these as a transfer"), systemImage: "link")
                        }
                        .disabled(isLinking)
                    }
                }
            }
        }
        .safeAreaInset(edge: .top) { TransactionWriteWarning(message: errorMessage) }
        .disabled(isSaving)
        .alert(String(localized: "posting.saved", defaultValue: "Statement amount saved"), isPresented: Binding(
            get: { reviewedPosting != nil }, set: { _ in }
        )) {
            Button("Done") {
                if let reviewedPosting { onSaved?(reviewedPosting) }
                reviewedPosting = nil
                dismiss()
            }
            Button("Undo") { undoSettlement() }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save).disabled(!canSave)
            }
        }
        .sheet(isPresented: $showingCategoryPicker) {
            CategoryPickerView(
                categories: categories,
                selectedId: draft.categoryId,
                onSelect: { draft.categoryId = $0 }
            )
        }
        .sheet(item: $rawToAudit) { audit in
            // SH-029 / SH-030 — the raw SMS reveal requires a fresh biometric/passcode unlock (and is
            // strictly stronger than the per-category privacy lock, `categoryPrivacyLocked`).
            RawMessageView(
                transactionId: original.id,
                rawMessage: audit.text,
                repository: repository,
                requiresAuth: true,
                onDeleted: { currentRaw = nil }
            )
        }
        // NF-013 — system share sheet for the one-line text.
        .sheet(item: $shareText) { item in
            ShareTextSheet(text: item.text)
        }
        // NF-015 — manual entry pre-seeded from this row (amount/merchant/category/account, today's date).
        .sheet(isPresented: $showingDuplicate) {
            ManualEntryView(
                repository: repository,
                accounts: accounts,
                preselectedAccountId: original.accountId,
                categories: categories,
                onSaved: { tx in onSaved?(tx) }
            )
        }
        // NF-017 — the in-screen merchant history pivot.
        .sheet(item: $merchantHistory) { history in
            MerchantHistorySheet(
                merchant: history.merchant,
                currency: history.currency,
                rows: history.rows,
                fetchFailed: history.fetchFailed,
                categoryName: { id in
                    id.flatMap { id in categoriesById[id]?.localizedName() }
                        ?? String(localized: "None")
                }
            )
        }
    }

    /// Placeholder hints the expected precision: "0.000" for OMR, "0.00" for USD, "0" for JPY.
    private var amountPlaceholder: String {
        draft.currency.minorUnitScale > 0
            ? "0." + String(repeating: "0", count: draft.currency.minorUnitScale)
            : "0"
    }

    /// NF-010 — a small inline "needs a look" hint, in the warning tint, under the flagged field.
    private func attentionHint(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(ThemeTokens.fontFootnote)
            .foregroundStyle(ThemeTokens.warningText)
            .labelStyle(.titleAndIcon)
    }

    /// NF-017 — "See all at <merchant>", using the displayed merchant name when present.
    private var seeAllAtMerchantTitle: String {
        let name = original.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty {
            return String(localized: "See all at \(name)")
        }
        return String(localized: "See all at this merchant")
    }

    /// NF-007 — a one-line human description of the detected transfer counterpart.
    private func transferMatchDescription(_ candidate: Transaction) -> String {
        let amount = candidate.amount.displayString(showCode: true)
        if let other = accountsById[candidate.accountId] {
            return String(localized: "Matches \(amount) on \(other.name).")
        }
        return String(localized: "Matches \(amount) on another account.")
    }

    /// J1-14 — the transaction to base a transfer link/unlink write on. Linking/unlinking used to always
    /// write `original` and then dismiss, silently discarding any edit still sitting in the (unsaved)
    /// draft. This merges the two actions instead of adding a second confirmation: when the draft is
    /// currently valid and has unsaved changes, the link/unlink write is based on the draft's rebuilt
    /// value (so the edit is kept), otherwise it falls back to `original` unchanged.
    private var draftBase: Transaction {
        guard draft.hasChanges(from: original), case .success(let built) = draft.makeTransaction() else {
            return original
        }
        return built
    }

    /// T4 — link this row and its detected counterpart as one internal transfer: cross-reference their ids
    /// and exclude both from spend/income reports. Each leg keeps its real debit/credit direction, so the
    /// two account balances still move correctly; only the double-counting as spend+income is removed.
    private func linkTransfer(_ candidate: Transaction) {
        guard !isLinking else { return }
        isLinking = true
        errorMessage = nil
        let base = draftBase
        let accountIds = activeTransferAccountIDs
        Task {
            defer { isLinking = false }
            do {
                guard let store = repository as? any ConditionalTransactionUpdating,
                      accountIds.contains(base.accountId), accountIds.contains(candidate.accountId),
                      TransferPairing.counterpart(for: base, in: [candidate])?.id == candidate.id else {
                    throw TransactionStoreError.stalePair
                }
                var a = base
                var b = candidate
                a.linkedTransferId = b.id
                b.linkedTransferId = a.id
                a.excludedFromReports = true
                b.excludedFromReports = true
                try await store.updatePair(a, b, ifUnchangedFrom: original, and: candidate)
                onSaved?(a)
                dismiss()
            } catch {
                transferCandidate = nil
                errorMessage = String(localized: "Couldn't link. Please try again.")
            }
        }
    }

    /// T4 — break a transfer link: clear both legs' `linkedTransferId` and re-include them in reports.
    private func unlinkTransfer() {
        guard !isLinking, let counterpartId = original.linkedTransferId else { return }
        isLinking = true
        errorMessage = nil
        let base = draftBase   // J1-14: carries any unsaved draft edits into the unlinked write.
        Task {
            // T4 / UI1-15 — resolve the counterpart by id directly (a targeted fetch also finds a leg that
            // `fetchAll()` wouldn't return), so we don't leave B one-sidedly excluded with a dangling link.
            let counterpart = try? await repository.fetch(id: counterpartId)
            var a = base; a.linkedTransferId = nil; a.excludedFromReports = false
            do {
                try await repository.update(a)
                if var b = counterpart {
                    b.linkedTransferId = nil
                    b.excludedFromReports = false
                    try await repository.update(b)
                    onSaved?(a)
                    dismiss()
                } else {
                    // The other leg couldn't be found (deleted or unavailable). Leg A is unlinked, but if B
                    // ever reappears it would still carry a dangling link + report exclusion — so surface a
                    // note instead of silently succeeding, and don't dismiss.
                    onSaved?(a)
                    errorMessage = String(localized: "Unlinked this transaction, but its transfer counterpart couldn't be found to update.")
                    isLinking = false
                }
            } catch {
                errorMessage = String(localized: "Couldn't unlink. Please try again.")
                isLinking = false
            }
        }
    }

    // MARK: - Async actions

    /// SH-030 — run a fresh biometric/passcode prompt and reveal the detail body on success.
    private func revealDetail() async {
        guard !isRevealing else { return }
        isRevealing = true
        defer { isRevealing = false }
        let ok = await authenticator.authenticate(
            reason: String(localized: "Unlock to view this transaction")
        )
        if ok { isDetailRevealed = true }
    }

    /// NF-017 — load every transaction at this merchant (same canonical key + currency) and present them.
    /// J1-13: a genuine fetch failure now surfaces as a distinct error state in the sheet instead of the
    /// old `try?` collapsing it to an empty (0 transactions / OMR 0.000) result indistinguishable from a
    /// merchant that really has no other history.
    private func loadMerchantHistory() async {
        guard let key = merchantKey, !loadingMerchantHistory else { return }
        loadingMerchantHistory = true
        defer { loadingMerchantHistory = false }
        let currency = original.amount.currency
        do {
            // perf-12 — merchant history groups by the *canonical* merchant key, which folds different raw
            // spellings (e.g. "STARBUCKS" and "Starbucks Coffee") into one merchant. That grouping needs
            // locale-aware normalization + aliasing that a `#Predicate` can't express, so an exact-name
            // fetch would silently drop aliased spellings and regress the list. We therefore keep the
            // whole-ledger fetch here and group in memory; the perf-12 bounding is applied to the
            // uncategorized back-fill below (a clean `categoryId == nil` predicate) instead.
            let all = try await repository.fetchAll()
            let rows = MerchantInsights(normalizer: normalizer, resolver: resolver)
                .transactions(forMerchant: key, currency: currency, in: all)
            merchantHistory = MerchantHistory(merchant: key, currency: currency, rows: rows)
        } catch {
            merchantHistory = MerchantHistory(merchant: key, currency: currency, rows: [], fetchFailed: true)
        }
    }

    private var activeTransferAccountIDs: Set<UUID> {
        Set(accounts.filter { !$0.isArchived && $0.id != IngestionComposition.unassignedAccountId }.map(\.id))
    }

    /// NF-007 — scan the ledger for this row's opposite transfer leg and surface the best match.
    private func detectTransfer() async {
        guard !checkingTransfer else { return }
        checkingTransfer = true
        defer { checkingTransfer = false }
        // Push date, amount and direction predicates into the store, then validate source references.
        let opposite: TransactionDirection = original.direction == .debit ? .credit : .debit
        let window = TransferPairing.candidateWindow(for: original)
        let activeAccounts = activeTransferAccountIDs
        let candidates: [Transaction]
        if original.direction == .transfer || !activeAccounts.contains(original.accountId) {
            candidates = []
        } else {
            candidates = (try? await repository.fetch(query: TransactionQuery(
                from: original.date.addingTimeInterval(-window),
                to: original.date.addingTimeInterval(window),
                minAmountMinor: original.amount.amountMinor,
                maxAmountMinor: original.amount.amountMinor,
                direction: opposite
            ))) ?? []
        }
        transferCandidate = TransferPairing.counterpart(
            for: original, in: candidates.filter { activeAccounts.contains($0.accountId) }
        )
        if transferCandidate == nil {
            errorMessage = String(localized: "No matching transfer found on another account.")
        } else {
            errorMessage = nil
        }
    }

    private func undoSettlement() {
        guard let store = repository as? TransactionStore, let posted = reviewedPosting else { return }
        reviewedPosting = nil
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await store.undoSettlement(posted, restoring: original)
                onSaved?(original)
                dismiss()
            } catch {
                errorMessage = String(localized: "posting.undoFailed", defaultValue: "Couldn’t undo the saved amount. Reopen this transaction to check the current value.")
                onSaved?(posted)
            }
        }
    }

    private func save() {
        guard !isSaving else { return }
        switch editedTransaction {
        case .failure(let error):
            errorMessage = error.userMessage
        case .success(let updated):
            let destination = account
            let settling = needsSettlement
            errorMessage = nil
            isSaving = true
            Task {
                do {
                    if settling {
                        guard let store = repository as? TransactionStore, let account = destination else {
                            throw TransactionStoreError.stalePosting
                        }
                        try await store.updatePosting(updated, replacing: original, expectedAccount: account)
                        isSaving = false
                        reviewedPosting = updated
                        return
                    }
                    if updated.accountId != original.accountId || (updated.originalAmount != nil && repository is TransactionStore) {
                        guard let store = repository as? TransactionStore, let destination else {
                            throw TransactionStoreError.stalePosting
                        }
                        try await store.updatePosting(updated, replacing: original, expectedAccount: destination)
                    } else {
                        try await repository.update(updated)
                    }
                    let backfillFailures = await applyCategoryLearning(updated)
                    onSaved?(updated)
                    isSaving = false
                    if backfillFailures > 0 {
                        // J1-15: the PRIMARY edit saved fine; only the "apply to future" back-fill had
                        // partial failures. Surface that instead of silently dismissing as if every
                        // similar transaction was updated — the user can reopen and retry if they care.
                        errorMessage = String(
                            localized: "categoryBackfill.partialFailure",
                            defaultValue: "Saved, but \(backfillFailures) similar transaction(s) couldn't be updated to match."
                        )
                    } else {
                        dismiss()
                    }
                } catch {
                    errorMessage = String(localized: "Couldn't save. Please try again.")
                    isSaving = false
                }
            }
        }
    }

    /// Feed a user's category change back into the self-feeding learning loop (v0.13.6) and, when the
    /// editor's "apply to future" toggle is on (Task 50), back-fill this merchant's other uncategorized
    /// transactions too. Only when the category actually changed and a merchant is present. No-op for
    /// amount-only edits. Deterministic, offline, free-tier.
    ///
    /// J1-15: the back-fill now goes through the batch update path (`BatchUpdatingTransactionRepository`,
    /// one `id IN (…)` fetch + single save — mirrors `TransactionListViewModel.recategorize`) instead of a
    /// per-row `try?`-swallowed update; returns how many of the back-fill rows failed to write so the
    /// caller can surface it instead of the old silent partial-application.
    @discardableResult
    private func applyCategoryLearning(_ updated: Transaction) async -> Int {
        guard let categoryId = updated.categoryId, categoryId != original.categoryId,
              let merchant = updated.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !merchant.isEmpty else { return 0 }
        // Always record the single correction into the learning loop (existing behavior).
        LearnedRuleStore.record(merchant: merchant, categoryId: categoryId)
        // Task 50: when the toggle is on, also back-fill existing uncategorized transactions here.
        guard applyToFuture else { return 0 }
        // perf-12 — the plan only ever back-fills rows with `categoryId == nil`, so fetch just those
        // (pushed into SQL as `categoryId == nil`) instead of scanning the whole ledger. The plan
        // re-filters by canonical merchant + `id != edited.id` over this set, so the result is
        // identical to feeding it the full table.
        let uncategorized = (try? await repository.fetch(
            query: TransactionQuery(onlyUncategorized: true)
        )) ?? []
        let plan = AutoCategorizeFuture(normalizer: normalizer, resolver: resolver)
            .plan(for: updated, categoryId: categoryId, applyToFuture: true, allTransactions: uncategorized)
        var toWrite: [Transaction] = []
        for id in plan.backfillTransactionIds {
            if var tx = uncategorized.first(where: { $0.id == id }) {
                tx.categoryId = categoryId
                toWrite.append(tx)
            }
        }
        guard !toWrite.isEmpty else { return 0 }

        if let batch = repository as? any BatchUpdatingTransactionRepository {
            let written = (try? await batch.update(toWrite)) ?? []
            return toWrite.count - written.count
        }
        // Fall back to per-row updates when the store can't batch, still counting failures.
        var failed = 0
        for tx in toWrite {
            do {
                try await repository.update(tx)
            } catch {
                failed += 1
            }
        }
        return failed
    }
}

// MARK: - NF-013 share sheet

/// NF-013 — a small sheet offering the system share sheet plus a local copy for one transaction's text.
/// Self-contained so the detail screen owns no extra dependencies; copy is local-only (not synced).
private struct ShareTextSheet: View {
    let text: String
    @State private var didCopy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
                Text(text)
                    .font(ThemeTokens.fontBody)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(ThemeTokens.spaceMD)
                    .background(ThemeTokens.backgroundSecondary)
                    .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.cornerLG))

                ShareLink(item: text) {
                    Label(String(localized: "Share"), systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    copyLocally(text)
                } label: {
                    Label(didCopy ? String(localized: "Copied") : String(localized: "Copy"),
                          systemImage: didCopy ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Spacer()
            }
            .padding(ThemeTokens.spaceLG)
            .navigationTitle(String(localized: "Transaction"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
    }

    private func copyLocally(_ value: String) {
        #if canImport(UIKit)
        // SEC-167 — keep sensitive transaction data off Universal Clipboard (no cross-device
        // sync) and auto-expire it after 60s so it does not linger on the pasteboard.
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": value]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(60)
            ]
        )
        #endif
        didCopy = true
    }
}

// MARK: - NF-017 merchant history sheet

/// NF-017 — a calm, self-contained list of every transaction at one merchant, reached from detail so it
/// stops being a dead-end editor. Read-only; pure presentation over the rows the detail screen resolved.
private struct MerchantHistorySheet: View {
    let merchant: String
    let currency: Currency
    let rows: [Transaction]
    /// J1-13: true when the load actually threw — renders a retryless (reopen to retry) error state
    /// instead of the misleading "0 transactions / OMR 0.000" a fetch failure used to produce.
    var fetchFailed: Bool = false
    let categoryName: (UUID?) -> String
    @Environment(\.dismiss) private var dismiss

    private var totalSpentMinor: Int64 {
        rows.filter { $0.direction == .debit }.reduce(0) { $0 + $1.amount.amountMinor }
    }

    /// PERF-110 — format the total once per body evaluation instead of building the `Money` value inline
    /// in the view tree.
    private var totalSpentDisplay: String {
        Money(amountMinor: totalSpentMinor, currency: currency).displayString()
    }

    /// PERF-113 — build the per-row date style once instead of reconstructing it inside the `ForEach`.
    private static let rowDateStyle = Date.FormatStyle(date: .abbreviated, time: .shortened)

    var body: some View {
        NavigationStack {
            Group {
                if fetchFailed {
                    ContentUnavailableView {
                        Label(String(localized: "merchantHistory.loadFailed.title", defaultValue: "Couldn't load history"), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(String(localized: "merchantHistory.loadFailed.message", defaultValue: "Something went wrong reading this merchant's other transactions. Close and try again."))
                    }
                } else {
                    historyList
                }
            }
            .navigationTitle(merchant)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
    }

    private var historyList: some View {
        List {
                Section {
                    LabeledContent(String(localized: "Transactions"), value: "\(rows.count)")
                    LabeledContent(String(localized: "Total spent"),
                                   value: totalSpentDisplay)
                }
                Section(String(localized: "History")) {
                    ForEach(rows) { tx in
                        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                            HStack {
                                Text(categoryName(tx.categoryId))
                                    .font(ThemeTokens.fontSubheadline)
                                    .foregroundStyle(ThemeTokens.textPrimary)
                                Spacer()
                                Text(tx.displayAmountString())
                                    .font(ThemeTokens.fontSubheadline)
                                    .foregroundStyle(tx.direction == .transfer ? ThemeTokens.textSecondary
                                                     : (tx.direction == .debit ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit))
                            }
                            Text(tx.date.formatted(Self.rowDateStyle))
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                }
        }
        .muscatPage()
    }
}

// MARK: - Preview

#Preview {
    NavigationStack {
        TransactionDetailView(
            transaction: SampleData.transactions[2],   // a medium-confidence restaurant debit
            repository: AppEnvironment.preview().repository,
            accounts: SampleData.accounts,
            categories: SampleData.categories
        )
    }
}
