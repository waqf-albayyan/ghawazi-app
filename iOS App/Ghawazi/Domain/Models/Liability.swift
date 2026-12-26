// Something the user owes: credit-card outstanding, an installment plan, or a borrowed amount.
import Foundation

/// The nature of a liability — drives how it is displayed and totalled.
/// String raw values are fixed: changing them breaks persisted data.
public enum LiabilityType: String, Codable, Hashable, Sendable, CaseIterable {
    case creditCard  = "creditCard"   // outstanding balance on a credit card
    case installment = "installment"  // e.g. a buy-now-pay-later plan or bank installment
    case loan        = "loan"         // personal or bank loan
    case other       = "other"
}

/// An amount the user owes, optionally linked to a credit-card account.
///
/// `remainingAmount` is what is still owed; it decreases as payments are made.
/// `isSettled` is set to true when `remainingAmount` reaches zero rather than deleting the
/// record — history matters for reports.
public struct Liability: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let accountId: UUID?       // linked credit-card account, if any
    public var name: String           // user-visible label, e.g. "MacBook installment"
    public var type: LiabilityType
    public var totalAmount: Money
    public var remainingAmount: Money
    public var dueDate: Date?         // next or final payment due date
    public var isSettled: Bool
    public let createdAt: Date

    // MARK: - Debt-intelligence metadata (Category 3, additive optionals)
    /// Nominal annual rate in basis points (1% = 100 bps). nil/0 = interest-free installment.
    public var aprBps: Int?
    /// Contractual minimum monthly payment, in minor units. nil when unknown.
    public var minimumPayment: Money?
    /// Original loan/installment term in months (used to build the amortization schedule). nil unknown.
    public var termMonths: Int?
    /// Total amount repayable over the plan (principal + financing cost). nil for revolving debt.
    public var totalRepayable: Money?
    /// Credit-card statement-closing day of month (1...28). nil when not a tracked card.
    public var statementDay: Int?
    /// Credit-card payment due day of month (1...28). nil when not a tracked card.
    public var dueDay: Int?

    public init(
        id: UUID = UUID(),
        accountId: UUID? = nil,
        name: String,
        type: LiabilityType,
        totalAmount: Money,
        remainingAmount: Money,
        dueDate: Date? = nil,
        isSettled: Bool = false,
        createdAt: Date = Date(),
        aprBps: Int? = nil,
        minimumPayment: Money? = nil,
        termMonths: Int? = nil,
        totalRepayable: Money? = nil,
        statementDay: Int? = nil,
        dueDay: Int? = nil
    ) {
        self.id = id
        self.accountId = accountId
        self.name = name
        self.type = type
        self.totalAmount = totalAmount
        self.remainingAmount = remainingAmount
        self.dueDate = dueDate
        self.isSettled = isSettled
        self.createdAt = createdAt
        self.aprBps = aprBps
        self.minimumPayment = minimumPayment
        self.termMonths = termMonths
        self.totalRepayable = totalRepayable
        self.statementDay = statementDay
        self.dueDay = dueDay
    }

    // MARK: - Codable (backward-compatible)

    private enum CodingKeys: String, CodingKey {
        case id, accountId, name, type, totalAmount, remainingAmount, dueDate, isSettled, createdAt
        case aprBps, minimumPayment, termMonths, totalRepayable, statementDay, dueDay
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id              = try c.decode(UUID.self, forKey: .id)
        accountId       = try c.decodeIfPresent(UUID.self, forKey: .accountId)
        name            = try c.decode(String.self, forKey: .name)
        type            = try c.decode(LiabilityType.self, forKey: .type)
        totalAmount     = try c.decode(Money.self, forKey: .totalAmount)
        remainingAmount = try c.decode(Money.self, forKey: .remainingAmount)
        dueDate         = try c.decodeIfPresent(Date.self, forKey: .dueDate)
        isSettled       = try c.decode(Bool.self, forKey: .isSettled)
        createdAt       = try c.decode(Date.self, forKey: .createdAt)
        aprBps          = try c.decodeIfPresent(Int.self, forKey: .aprBps)
        minimumPayment  = try c.decodeIfPresent(Money.self, forKey: .minimumPayment)
        termMonths      = try c.decodeIfPresent(Int.self, forKey: .termMonths)
        totalRepayable  = try c.decodeIfPresent(Money.self, forKey: .totalRepayable)
        statementDay    = try c.decodeIfPresent(Int.self, forKey: .statementDay)
        dueDay          = try c.decodeIfPresent(Int.self, forKey: .dueDay)
    }
}
