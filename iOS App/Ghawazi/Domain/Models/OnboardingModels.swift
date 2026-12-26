// Tasks 70/73/76 — pure value types backing the onboarding flow: the bank catalog (bank-picker step),
// the personalized setup checklist, and the migration import summary.
//
// All of this is deterministic and offline (no network, no AI). The bank catalog is derived from the
// bank templates already shipped (so the picker and the parser never disagree on which banks are
// supported); the checklist is computed from observable app state; the migration summary aggregates a
// preview/commit result. Bilingual by construction — Arabic is a first-class language.
import Foundation

// MARK: - Task 70 — Bank picker catalog

/// One selectable bank in the onboarding bank-picker step. Backed by the shipped bank templates so the
/// picker offers exactly the banks the deterministic parser can handle (plus a generic/“other” option),
/// keeping the promise that what the user picks is what the parser supports.
public struct BankOption: Identifiable, Hashable, Sendable {
    /// Stable kebab-case id, matching the template `bankId` (or `"other"` for the generic option).
    public let id: String
    public let nameEn: String
    public let nameAr: String
    /// SF Symbol or asset name for the row icon (a neutral building/landmark glyph; brand-flat).
    public let iconSystemName: String

    public init(id: String, nameEn: String, nameAr: String, iconSystemName: String = "building.columns") {
        self.id = id
        self.nameEn = nameEn
        self.nameAr = nameAr
        self.iconSystemName = iconSystemName
    }

    public func name(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? nameAr : nameEn
    }
}

/// The Oman-first bank catalog for the picker. Ordered to match the launch priority in
/// the local edition (Bank Muscat, Alizz, Meethaq, Bank Nizwa, Dhofar, Sohar, Thawani),
/// ending with a generic "Other / not listed" option that still works via the anchored generic template.
///
/// Pure data — no template instances are created here; the ids line up with the template `bankId`s so a
/// caller can correlate a chosen bank with its template when needed.
public enum BankCatalog {

    public static let omanBanks: [BankOption] = [
        BankOption(id: "bank-muscat",          nameEn: "Bank Muscat",          nameAr: "بنك مسقط"),
        BankOption(id: "alizz",                nameEn: "Alizz Islamic Bank",   nameAr: "بنك العز الإسلامي"),
        BankOption(id: "meethaq",              nameEn: "Meethaq",              nameAr: "ميثاق"),
        BankOption(id: "bank-nizwa",           nameEn: "Bank Nizwa",           nameAr: "بنك نزوى"),
        BankOption(id: "dhofar",               nameEn: "Bank Dhofar",          nameAr: "بنك ظفار"),
        BankOption(id: "sohar-international",   nameEn: "Sohar International",  nameAr: "صحار الدولي"),
        BankOption(id: "thawani",              nameEn: "Thawani",              nameAr: "ثواني",            iconSystemName: "creditcard"),
        BankOption(id: "other",                nameEn: "Other / not listed",   nameAr: "أخرى / غير مدرج",  iconSystemName: "ellipsis.circle")
    ]

    /// Apply identical folding to the search terms and to both display names. Prefixes
    /// match only at token boundaries. Never pick one institution on the user's behalf.
    private static func tokens(_ text: String) -> [String] {
        let folded = text.lowercased().unicodeScalars.compactMap { scalar -> String? in
            if CharacterSet.nonBaseCharacters.contains(scalar) || scalar == "ـ" { return nil }
            switch scalar {
            case "أ", "إ", "آ": return "ا"
            case "ة": return "ه"
            case "ى": return "ي"
            default: return String(scalar)
            }
        }.joined()
        return folded.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func index(_ option: BankOption) -> [String] {
        let english = tokens(option.nameEn)
        let arabic = tokens(option.nameAr)
        return english + arabic + tokens(option.id) + [english.joined(), arabic.joined()]
    }

    public static func filtered(by query: String, in options: [BankOption] = omanBanks) -> [BankOption] {
        let terms = tokens(query)
        guard !terms.isEmpty else { return options }
        return options.filter { option in
            if option.id == "other" { return true }
            let aliases = index(option)
            return terms.allSatisfy { term in aliases.contains { $0.hasPrefix(term) } }
        }
    }

    /// Look up a bank option by id.
    public static func option(id: String) -> BankOption? {
        omanBanks.first { $0.id == id }
    }
}

// MARK: - Guided first capture

/// The reviewed date also fixes the fallback timestamp of a dateless alert. Only
/// extraction values matter here, not internal provenance or confidence updates.
struct GuidedMessagePreview: Sendable {
    let request: GuidedMessageDraft.Request
    let result: ParseResult

    func validate(_ live: ParseResult?) throws -> Date {
        guard let live,
              live.amount.value == result.amount.value,
              live.direction.value == result.direction.value,
              live.date.value == result.date.value,
              live.status == result.status,
              live.needsDeclineConfirmation == result.needsDeclineConfirmation,
              live.merchant.value == result.merchant.value,
              live.bankId == result.bankId,
              live.accountRef.value == result.accountRef.value,
              live.balance.value == result.balance.value,
              live.category.value == result.category.value else {
            throw GuidedReviewChange(result: live)
        }
        return request.receivedAt
    }
}

struct GuidedReviewChange: Error {
    let result: ParseResult?
}

/// A sample has a separate read-only surface. Never make it an editable draft,
/// even when the user opens the sample while their own message is in progress.
struct GuidedMessageDraft {
    static let sampleMessage =
        "Card of a/c 8306 used for OMR 6.325 at Juniper Loom. Avl Bal OMR 98.475."

    struct Request: Sendable {
        let id = UUID()
        let message: String
        let receivedAt = Date()
    }

    private(set) var message = ""
    private(set) var preview: GuidedMessagePreview?
    private(set) var isSaving = false
    private(set) var unrecognized = false
    private var pending: Request?
    var isParsing: Bool { pending != nil }
    var canParse: Bool {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return !isSaving && !isParsing && !text.isEmpty && text.count <= ParsingEngine.maxParseInputLength
            && !text.contains(Self.sampleMessage) && !text.localizedCaseInsensitiveContains("GHAWAZI-DEMO")
    }

    mutating func edit(_ text: String) {
        guard !isSaving else { return }
        message = text
        preview = nil
        pending = nil
        unrecognized = false
    }

    mutating func beginPreview() -> Request? {
        guard canParse else { return nil }
        let request = Request(message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        preview = nil
        unrecognized = false
        pending = request
        return request
    }

    mutating func finishPreview(_ request: Request, result: ParseResult?) {
        guard pending?.id == request.id else { return }
        pending = nil
        if let result, GuidedFirstParse.isCapturable(result) {
            preview = GuidedMessagePreview(request: request, result: result)
        } else {
            unrecognized = true
        }
    }

    mutating func beginSave() -> GuidedMessagePreview? {
        guard !isSaving, let preview else { return nil }
        isSaving = true
        return preview
    }

    mutating func requireReview(_ change: GuidedReviewChange) {
        guard isSaving, let request = preview?.request else { return }
        isSaving = false
        preview = nil
        pending = request
        finishPreview(request, result: change.result)
    }

    mutating func finishSave(success: Bool) {
        isSaving = false
        if success { edit("") }
    }
}

// MARK: - Personalized setup checklist

public struct ShortcutProgress: Equatable, Sendable {
    enum Stage: String, CaseIterable, Sendable { case notOffered, offered, skipped, instructionsCompleted }

    var stage: Stage = .notOffered
    var lastCapture: Date?
    var lastTest: Date?

    public init() {}

    init(stage: Stage, lastCapture: Date? = nil, lastTest: Date? = nil) {
        self.stage = stage
        self.lastCapture = lastCapture
        self.lastTest = lastTest
    }

    /// Past evidence only. Shortcuts may be disabled again at any time.
    var hasReceipt: Bool { lastCapture != nil || lastTest != nil }
}

/// One step in the personalized first-run setup checklist. The checklist nudges the user through the
/// few actions that make the app immediately useful — without blocking: every step is optional and the
/// app is fully usable offline/manually at any time (PROJECT_DESCRIPTION trust principle).
public enum SetupStep: String, CaseIterable, Identifiable, Sendable {
    /// Pick the bank(s) you receive messages from (Task 70).
    case pickBank
    /// Add your first account or card.
    case addAccount
    /// Record your first transaction (manual entry, or the guided first-parse moment — Task 74).
    case firstTransaction
    /// Verify receipt from Shortcuts.
    case enableAutoInput
    /// Import history from another app / a statement file (Tasks 71/72).
    case importHistory

    public var id: String { rawValue }

    /// Bilingual title. The UI prefers a `Localizable` key by `localizationKey`, but these are the
    /// canonical English/Arabic strings the keys mirror.
    public var titleEn: String {
        switch self {
        case .pickBank:          return "Choose your bank"
        case .addAccount:        return "Add an account or card"
        case .firstTransaction:  return "Record your first transaction"
        case .enableAutoInput:   return "Verify a Shortcut forward"
        case .importHistory:     return "Import your history"
        }
    }

    public var titleAr: String {
        switch self {
        case .pickBank:          return "اختر بنكك"
        case .addAccount:        return "أضف حسابًا أو بطاقة"
        case .firstTransaction:  return "سجّل أول عملية"
        case .enableAutoInput:   return "تحقّق من وصول رسالة من الاختصارات"
        case .importHistory:     return "استورد سجلك"
        }
    }

    public func title(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? titleAr : titleEn
    }

    /// The Localizable.strings key the UI looks up first.
    public var localizationKey: String { "onboarding.checklist.\(rawValue)" }

    /// SF Symbol for the row (brand-flat, no gradients).
    public var iconSystemName: String {
        switch self {
        case .pickBank:          return "building.columns"
        case .addAccount:        return "creditcard"
        case .firstTransaction:  return "plus.circle"
        case .enableAutoInput:   return "bolt.badge.automatic"
        case .importHistory:     return "square.and.arrow.down"
        }
    }
}

/// The observable inputs that decide which checklist steps are already done. A plain `Sendable` snapshot
/// so the derivation is pure and unit-testable (no SwiftData / no UI). Construct it from live app state.
public struct SetupState: Equatable, Sendable {
    public var hasPickedBank: Bool
    public var accountCount: Int
    public var transactionCount: Int
    public var shortcut: ShortcutProgress
    public var hasImportedHistory: Bool

    public init(
        hasPickedBank: Bool = false,
        accountCount: Int = 0,
        transactionCount: Int = 0,
        shortcut: ShortcutProgress = ShortcutProgress(),
        hasImportedHistory: Bool = false
    ) {
        self.hasPickedBank = hasPickedBank
        self.accountCount = accountCount
        self.transactionCount = transactionCount
        self.shortcut = shortcut
        self.hasImportedHistory = hasImportedHistory
    }
}

/// Computes the personalized checklist from app state. Pure and deterministic, so the UI just renders
/// what this returns and tests assert against it directly.
public struct SetupChecklist: Sendable {

    /// One row of the checklist: the step plus whether it is complete given the current state.
    public struct Item: Identifiable, Equatable, Sendable {
        public let step: SetupStep
        public let isComplete: Bool
        public var id: String { step.rawValue }
    }

    public init() {}

    /// Whether `step` is complete for `state`.
    public func isComplete(_ step: SetupStep, state: SetupState) -> Bool {
        switch step {
        case .pickBank:         return state.hasPickedBank
        case .addAccount:       return state.accountCount > 0
        case .firstTransaction: return state.transactionCount > 0
        case .enableAutoInput:  return state.shortcut.hasReceipt
        case .importHistory:    return state.hasImportedHistory
        }
    }

    public func items(for state: SetupState) -> [Item] {
        SetupStep.allCases.map { Item(step: $0, isComplete: isComplete($0, state: state)) }
    }

    /// Number of completed steps and the total, for the progress ring/label.
    public func progress(for state: SetupState) -> (completed: Int, total: Int) {
        let items = items(for: state)
        return (items.filter(\.isComplete).count, items.count)
    }

    /// The next incomplete step to nudge toward, or `nil` when the checklist is finished.
    public func nextStep(for state: SetupState) -> SetupStep? {
        items(for: state).first { !$0.isComplete }?.step
    }

    /// True when every applicable step is done (so the UI can collapse/dismiss the checklist).
    public func isFinished(for state: SetupState) -> Bool {
        nextStep(for: state) == nil
    }
}

// MARK: - Task 76 — Migration import summary

/// A human-readable summary of a completed migration import (CSV / OFX / QIF), for the wizard's final
/// screen. Wraps the shared `CSVImportSummary` (so all importers feed the same screen) and adds the
/// source format and a small per-currency total of what landed, for an at-a-glance confirmation.
public struct MigrationSummary: Equatable, Sendable {
    /// What kind of file produced this import.
    public enum Origin: String, Equatable, Sendable {
        case csv, ofx, qif
    }

    public let origin: Origin
    public let imported: Int
    public let skippedDuplicates: Int
    public let invalid: Int
    /// Net effect on the running totals, per currency, derived from the committed transactions. Sum of
    /// signed minor units (credits positive, debits negative) keyed by currency code — presentation only
    /// converts; the stored figure is always integer minor units.
    public let netByCurrency: [String: Money]

    public init(
        origin: Origin,
        imported: Int,
        skippedDuplicates: Int,
        invalid: Int,
        netByCurrency: [String: Money]
    ) {
        self.origin = origin
        self.imported = imported
        self.skippedDuplicates = skippedDuplicates
        self.invalid = invalid
        self.netByCurrency = netByCurrency
    }

    /// True when nothing was imported (every row was a duplicate or invalid).
    public var importedNothing: Bool { imported == 0 }

    /// Build a migration summary from a committed preview. `origin` names the source format. The
    /// per-currency net is computed from the transactions the preview marked `.valid` (the same set
    /// `commit` persists), summing signed minor units within each currency — never across currencies
    /// (no implicit FX), mirroring `ReportingService`'s currency discipline.
    public static func from(
        preview: CSVImportPreview,
        summary: CSVImportSummary,
        origin: Origin
    ) -> MigrationSummary {
        var minorByCode: [String: Int64] = [:]
        var currencyByCode: [String: Currency] = [:]
        for transaction in preview.transactionsToImport {
            let code = transaction.amount.currency.code
            currencyByCode[code] = transaction.amount.currency
            minorByCode[code, default: 0] += transaction.signedAmountMinor
        }
        let net = minorByCode.reduce(into: [String: Money]()) { result, entry in
            let currency = currencyByCode[entry.key] ?? Currency(code: entry.key)
            result[entry.key] = Money(amountMinor: entry.value, currency: currency)
        }
        return MigrationSummary(
            origin: origin,
            imported: summary.imported,
            skippedDuplicates: summary.skippedDuplicates,
            invalid: summary.invalid,
            netByCurrency: net
        )
    }
}
