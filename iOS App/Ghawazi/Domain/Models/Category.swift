// A spending/income category with subcategories, a direction, and bilingual (Arabic/English) names.
import Foundation

/// A category or subcategory for classifying transactions.
///
/// `parentId == nil` means this is a top-level category; a non-nil `parentId` makes it a
/// subcategory. The tree is deliberately shallow (two levels max) — complexity added later
/// if real usage demands it.
///
/// `direction` is part of the model so reports and budgeting logic do not need to hardcode
/// which categories are income vs. expense (Salaries and Reimbursements are not expenses).
public struct Category: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var nameEn: String
    public var nameAr: String
    public var direction: CategoryDirection
    public var parentId: UUID?

    public init(
        id: UUID = UUID(),
        nameEn: String,
        nameAr: String,
        direction: CategoryDirection,
        parentId: UUID? = nil
    ) {
        self.id = id
        self.nameEn = nameEn
        self.nameAr = nameAr
        self.direction = direction
        self.parentId = parentId
    }

    /// Returns the localized name for the given locale, defaulting to English.
    public func localizedName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? nameAr : nameEn
    }

    public var isTopLevel: Bool { parentId == nil }

    /// S8 — a sensible default SF Symbol when the user hasn't assigned a custom icon. Maps the seeded
    /// category set by its English name; an unknown/custom category falls back to a direction-based glyph
    /// rather than a generic tag, so every category reads at a glance. (SF Symbol names are plain strings,
    /// so this stays Apple-free and Domain-pure.)
    public var defaultIconName: String {
        switch nameEn.lowercased() {
        case "food & drink", "food and drink", "food", "dining": return "fork.knife"
        case "salaries", "salary": return "banknote"
        case "transportation", "transport": return "car.fill"
        case "investment", "investments": return "chart.line.uptrend.xyaxis"
        case "housing", "rent", "home": return "house.fill"
        case "electricity", "power": return "bolt.fill"
        case "phone", "mobile": return "phone.fill"
        case "internet", "wifi": return "wifi"
        case "grocery", "groceries": return "cart.fill"
        case "medical", "health", "healthcare": return "cross.case.fill"
        case "travel": return "airplane"
        case "entertainment": return "film.fill"
        case "fitness", "gym": return "figure.run"
        case "shopping": return "bag.fill"
        case "atm", "cash": return "banknote.fill"
        case "reimbursement", "reimbursements": return "arrow.uturn.backward"
        case "loans", "loan", "debt": return "building.columns.fill"
        case "education", "school": return "graduationcap.fill"
        default:
            switch direction {
            case .income:   return "arrow.down.circle.fill"
            case .expense:  return "arrow.up.circle.fill"
            case .transfer: return "arrow.left.arrow.right"
            }
        }
    }
}
