// 121 — Personal/business separation: a typed view over the EXISTING `Transaction.isBusiness` flag.
//
// `Transaction.isBusiness` (Bool) is already the persisted spine of the business/VAT/freelance set:
// VAT is computed only over business rows, the expense-report export filters to business rows, and the
// freelance income tracker totals business credits. This file does NOT add a new column — it gives that
// boolean a small, bilingual, testable surface (an enum + a pure filter) so UI and services can talk in
// "personal vs business" terms without scattering `isBusiness` checks everywhere.
import Foundation

/// Whether a transaction belongs to the user's **personal** life or their **business / freelance**
/// activity. Derived from `Transaction.isBusiness`; default is `.personal` (privacy-first — nothing is
/// business, and therefore nothing is VAT-bearing, until the user tags it).
///
/// String raw values are fixed — they back persisted preferences (mirrors `TransactionDirection`).
public enum TransactionScope: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case personal = "personal"
    case business = "business"

    public var id: String { rawValue }

    /// `true` for the business books — the rows VAT / expense-export / freelance-income care about.
    public var isBusiness: Bool { self == .business }

    /// Bilingual label (Arabic is a first-class language; mirrors `Category.localizedName`).
    public func localizedName(locale: Locale = .current) -> String {
        let ar = locale.language.languageCode?.identifier == "ar"
        switch self {
        case .personal: return ar ? "\u{0634}\u{062e}\u{0635}\u{064a}" : "Personal"
        case .business: return ar ? "\u{0623}\u{0639}\u{0645}\u{0627}\u{0644}" : "Business"
        }
    }
}

public extension Transaction {
    /// The effective scope for filtering/aggregation, derived from the existing `isBusiness` flag.
    /// Reads as `.personal` unless explicitly flagged business — so the default, privacy-first behavior
    /// is "nothing is business until you say so" and nothing silently becomes VAT-bearing.
    var effectiveScope: TransactionScope { isBusiness ? .business : .personal }
}

/// Filters a transaction set by scope. Pure and `Sendable` so it is reusable from UI and background,
/// and trivially testable. Mirrors `ReportingService`'s "caller passes data, service does the work".
public struct ScopeFilter: Sendable {
    public init() {}

    /// Transactions whose `effectiveScope` equals `scope`.
    public func filter(_ transactions: [Transaction], scope: TransactionScope) -> [Transaction] {
        transactions.filter { $0.effectiveScope == scope }
    }

    /// Just the business-scoped transactions — the common case (VAT, expense export, freelance income).
    public func business(_ transactions: [Transaction]) -> [Transaction] {
        filter(transactions, scope: .business)
    }

    /// Just the personal-scoped transactions.
    public func personal(_ transactions: [Transaction]) -> [Transaction] {
        filter(transactions, scope: .personal)
    }
}
