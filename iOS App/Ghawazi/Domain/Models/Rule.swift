// A learned or user-defined rule (e.g. merchant -> category) applied deterministically to new transactions.
import Foundation

/// What a rule matches and what it produces.
/// String raw values are fixed: changing them breaks persisted data.
public enum RuleType: String, Codable, Hashable, Sendable, CaseIterable {
    case merchantToCategory = "merchantToCategory"  // pattern matched against merchant name
    case senderToAccount    = "senderToAccount"     // pattern matched against SMS sender id
}

/// A deterministic rule applied by the parsing pipeline before AI steps.
///
/// Rules are the primary mechanism for local personalization without AI.
/// `isUserDefined` distinguishes hand-crafted rules from those learned by `RuleLearner` (v0.7.5).
/// Higher `priority` rules are evaluated first; when two rules match, only the highest applies.
public struct Rule: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var type: RuleType
    public var pattern: String        // substring or exact match against the relevant field
    public var categoryId: UUID?      // target for merchantToCategory rules
    public var accountId: UUID?       // target for senderToAccount rules
    public var isUserDefined: Bool    // false = learned automatically
    public var priority: Int          // higher wins; default 0
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        type: RuleType,
        pattern: String,
        categoryId: UUID? = nil,
        accountId: UUID? = nil,
        isUserDefined: Bool = true,
        priority: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.type = type
        self.pattern = pattern
        self.categoryId = categoryId
        self.accountId = accountId
        self.isUserDefined = isUserDefined
        self.priority = priority
        self.createdAt = createdAt
    }
}

public extension Rule {
    /// A rule learned automatically by `RuleLearner` (v0.7.5) from repeated user corrections:
    /// merchant → category, flagged `isUserDefined: false` so the UI can distinguish it from a
    /// hand-written rule and the user can review or remove it.
    static func learnedMerchantToCategory(
        merchant: String,
        categoryId: UUID,
        priority: Int = 0,
        createdAt: Date = Date()
    ) -> Rule {
        Rule(
            type: .merchantToCategory,
            pattern: merchant,
            categoryId: categoryId,
            isUserDefined: false,
            priority: priority,
            createdAt: createdAt
        )
    }
}
