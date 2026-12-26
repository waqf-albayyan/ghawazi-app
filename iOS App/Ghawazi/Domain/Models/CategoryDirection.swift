// Whether a category represents money coming in, going out, or moving between accounts.
import Foundation

/// String raw values are fixed — changing them breaks persisted data.
/// Salaries, Reimbursement, and Loans are income/transfer, not pure expenses — the direction
/// belongs in the model so reports and budgeting logic don't have to guess.
public enum CategoryDirection: String, Codable, Hashable, Sendable, CaseIterable {
    case income   = "income"
    case expense  = "expense"
    case transfer = "transfer"
}
