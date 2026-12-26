// Advanced (#109): saved smart-filter views — a named, reusable predicate over transactions.
import Foundation

/// A reusable, named filter over the transaction list — "Dining over OMR 10 this month", "Low-
/// confidence credits", etc. Pure value type with a **deterministic** matcher; the UI saves a few of
/// these and offers them as one-tap views. Offline, free-tier, no AI.
///
/// Every field is optional and AND-combined: an unset field doesn't constrain. Money bounds are stored
/// as **integer minor units in a fixed currency** (never a Double), honoring the OMR 3-decimal rule;
/// comparing across currencies is meaningless, so an amount bound only applies to transactions in its
/// own currency.
public struct SmartFilter: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String

    /// Free-text needle matched (case/diacritic-insensitive) against the merchant name and note.
    public var searchText: String?
    public var direction: TransactionDirection?
    public var categoryId: UUID?
    /// When set, match only transactions explicitly lacking a category (overrides `categoryId`).
    public var uncategorizedOnly: Bool
    /// Confidence ceiling — match transactions at or below this level (e.g. `.low` → only low).
    public var maxConfidenceLevel: ConfidenceLevel?
    /// Inclusive lower amount bound, in minor units + currency. Applies only within `amountCurrency`.
    public var minAmountMinor: Int64?
    public var maxAmountMinor: Int64?
    /// The currency the amount bounds are expressed in (required when either bound is set).
    public var amountCurrency: Currency?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        searchText: String? = nil,
        direction: TransactionDirection? = nil,
        categoryId: UUID? = nil,
        uncategorizedOnly: Bool = false,
        maxConfidenceLevel: ConfidenceLevel? = nil,
        minAmountMinor: Int64? = nil,
        maxAmountMinor: Int64? = nil,
        amountCurrency: Currency? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.searchText = searchText
        self.direction = direction
        self.categoryId = categoryId
        self.uncategorizedOnly = uncategorizedOnly
        self.maxConfidenceLevel = maxConfidenceLevel
        self.minAmountMinor = minAmountMinor
        self.maxAmountMinor = maxAmountMinor
        self.amountCurrency = amountCurrency
        self.createdAt = createdAt
    }

    // MARK: - Matching (pure)

    /// Whether `transaction` satisfies every set predicate. Deterministic; no side effects.
    public func matches(_ transaction: Transaction) -> Bool {
        if let direction, transaction.direction != direction { return false }

        if uncategorizedOnly {
            if transaction.categoryId != nil { return false }
        } else if let categoryId, transaction.categoryId != categoryId {
            return false
        }

        if let maxConfidenceLevel, !Self.confidence(transaction.confidence.level, isAtOrBelow: maxConfidenceLevel) {
            return false
        }

        // Amount bounds apply only to transactions in the bound's currency (no implicit FX).
        if minAmountMinor != nil || maxAmountMinor != nil {
            guard let currency = amountCurrency, transaction.amount.currency == currency else { return false }
            if let lo = minAmountMinor, transaction.amount.amountMinor < lo { return false }
            if let hi = maxAmountMinor, transaction.amount.amountMinor > hi { return false }
        }

        if let needle = searchText?.trimmingCharacters(in: .whitespacesAndNewlines), !needle.isEmpty {
            let folded = Self.fold(needle)
            let haystack = [transaction.merchantName, transaction.note].compactMap { $0 }.map(Self.fold)
            guard haystack.contains(where: { $0.contains(folded) }) else { return false }
        }

        return true
    }

    /// Apply the filter to a list, preserving order. Convenience over `matches`.
    public func apply(to transactions: [Transaction]) -> [Transaction] {
        transactions.filter(matches)
    }

    /// True when no predicate is set — a "match everything" filter. The UI can disable Save for one.
    public var isEmpty: Bool {
        searchText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
            && direction == nil && categoryId == nil && !uncategorizedOnly
            && maxConfidenceLevel == nil && minAmountMinor == nil && maxAmountMinor == nil
    }

    // MARK: - Helpers

    /// Confidence ordering for the `≤` ceiling: high(2) > medium(1) > low(0).
    static func confidence(_ level: ConfidenceLevel, isAtOrBelow ceiling: ConfidenceLevel) -> Bool {
        rank(level) <= rank(ceiling)
    }

    private static func rank(_ level: ConfidenceLevel) -> Int {
        switch level {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        }
    }

    /// Case/diacritic/whitespace-insensitive fold for the text search (Latin + Arabic), matching the
    /// tolerance the rest of the parser uses.
    ///
    /// J1-11: also folds Eastern Arabic-Indic / Persian digits to ASCII (via `Money.foldDigitsToASCII`,
    /// shared with the amount parser) and normalizes the Arabic decimal separator (٫ U+066B) to `.`, so
    /// searching "١٢٫٥" matches an amount haystack rendered as ASCII "12.500" (`Money.decimalString`).
    /// Without this, an Arabic-keyboard user's search needle never matched the amount text at all.
    static func fold(_ s: String) -> String {
        let digitsFolded = Money.foldDigitsToASCII(s).replacingOccurrences(of: "\u{066B}", with: ".")
        return digitsFolded.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Persists `SmartFilter`s **on device only** (UserDefaults, JSON), mirroring `CustomTemplateStore`.
@MainActor
public final class SmartFilterStore: ObservableObject {

    @Published public private(set) var filters: [SmartFilter]

    private var slot: DefaultsJSON.Slot<[SmartFilter]>
    nonisolated public static let storageKey = "ghawazi.smartFilters"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.filters = slot.value ?? []
    }

    /// Add or replace by id; newest first.
    @discardableResult
    public func save(_ filter: SmartFilter) -> Bool {
        var next = filters
        next.removeAll { $0.id == filter.id }
        next.insert(filter, at: 0)
        return persist(next)
    }

    public func remove(_ filter: SmartFilter) {
        var next = filters
        next.removeAll { $0.id == filter.id }
        persist(next)
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[SmartFilter]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: DefaultsJSON.unique)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        filters = slot.value ?? []
        return true
    }

    @discardableResult
    private func persist(_ next: [SmartFilter]) -> Bool {
        guard slot.save(next) else { return false }
        filters = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [SmartFilter] {
        open(defaults).value ?? []
    }
}
