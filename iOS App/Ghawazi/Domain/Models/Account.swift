// An account or card belonging to the user; the app supports many across multiple banks.
import Foundation

/// The kind of account — drives how balances and liabilities are computed.
/// String raw values are fixed: changing them breaks persisted data.
public enum AccountType: String, Codable, Hashable, Sendable, CaseIterable {
    case debit   = "debit"    // standard bank/debit account
    case credit  = "credit"   // credit card; outstanding balance is a liability
    case savings = "savings"  // savings account, typically earns interest
    case cash    = "cash"     // physical cash wallet, no bank institution
}

/// A user-owned account or card at a specific institution (or a cash wallet).
///
/// `currency` is per-account because a user might hold USD and OMR accounts simultaneously.
/// `isArchived` lets users hide closed accounts without deleting their history.
///
/// Several fields are optional, additive extensions (all default to `nil`/`100%` so existing
/// call-sites and persisted rows are unaffected):
///   - NF-036 opening balance anchor (`openingBalance` + `openingBalanceAsOf`)
///   - NF-037 credit limit for utilization (`creditLimit`)
///   - NF-038 masked account reference / last-4 + IBAN tail (`maskedReference`, `ibanTail`)
///   - NF-051 joint-ownership share for accurate net worth (`ownershipShareBasisPoints`)
public struct Account: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var bankName: String?   // nil for cash accounts
    public var type: AccountType
    public var currency: Currency
    public var isArchived: Bool

    // MARK: - NF-036 Opening balance anchor

    /// A one-time opening balance for this account, used as the day-one anchor before any SMS or
    /// statement history exists. `BalanceService` should treat this (pinned to `openingBalanceAsOf`)
    /// as the starting figure that running totals build on, so manually tracked / cash accounts
    /// show correct balances from the very first transaction. Deterministic — no AI involved.
    ///
    /// `nil` means "no anchor set" → today's balance starts from zero (the prior behavior).
    public var openingBalance: Money?

    /// The as-of date for `openingBalance`. Transactions dated **at or after** this point are added
    /// on top of the opening figure; anything before it is considered already reflected in it.
    /// `nil` while `openingBalance` is set is treated as "since the beginning of time".
    public var openingBalanceAsOf: Date?

    // MARK: - NF-037 Credit limit + utilization

    /// The card's credit limit. Only meaningful for `.credit` accounts; outstanding ÷ limit gives
    /// the utilization ratio (see `utilizationFraction(outstanding:)`). `nil` = limit unknown, so
    /// no utilization can be shown.
    public var creditLimit: Money?

    // MARK: - NF-038 Masked reference / last-4 + IBAN tail

    /// A short masked reference the user recognizes, e.g. `****1017`. Lets multi-card users
    /// disambiguate two identical "Bank Muscat" rows, and lets the account-mapper match a parsed
    /// card reference (often only a last-4) to the right account. Display-only; not a secret.
    public var maskedReference: String?

    /// The last few digits of the IBAN (e.g. `…4408`), shown for debit/current accounts where a
    /// card last-4 doesn't apply. Display/disambiguation only.
    public var ibanTail: String?

    // MARK: - NF-051 Joint ownership share

    /// The user's ownership share of this account in **basis points** (10000 = 100%). For a joint
    /// account where the user owns half, this is `5000`. Net-worth and zakat computations should
    /// count only the user's portion (see `ownedPortion(of:)`). Stored as integer basis points so
    /// the value round-trips exactly with no floating-point drift.
    ///
    /// Defaults to `10000` (100%) — sole ownership, matching the prior all-balances-count behavior.
    public var ownershipShareBasisPoints: Int

    public init(
        id: UUID = UUID(),
        name: String,
        bankName: String? = nil,
        type: AccountType,
        currency: Currency,
        isArchived: Bool = false,
        openingBalance: Money? = nil,
        openingBalanceAsOf: Date? = nil,
        creditLimit: Money? = nil,
        maskedReference: String? = nil,
        ibanTail: String? = nil,
        ownershipShareBasisPoints: Int = Account.fullOwnershipBasisPoints
    ) {
        self.id = id
        self.name = name
        self.bankName = bankName
        self.type = type
        self.currency = currency
        self.isArchived = isArchived
        self.openingBalance = openingBalance
        self.openingBalanceAsOf = openingBalanceAsOf
        self.creditLimit = creditLimit
        self.maskedReference = maskedReference
        self.ibanTail = ibanTail
        // Clamp into [0, 100%] — a decoded/garbage share can't poison net-worth math.
        self.ownershipShareBasisPoints =
            Swift.min(Account.fullOwnershipBasisPoints, Swift.max(0, ownershipShareBasisPoints))
    }

    // MARK: - Codable (additive, back-compatible)

    /// Custom coding so rows persisted before these fields existed still decode: every new key is
    /// optional and falls back to its default. Keeps backup/sync JSON forward- and backward-safe.
    private enum CodingKeys: String, CodingKey {
        case id, name, bankName, type, currency, isArchived
        case openingBalance, openingBalanceAsOf
        case creditLimit, maskedReference, ibanTail
        case ownershipShareBasisPoints
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.bankName = try c.decodeIfPresent(String.self, forKey: .bankName)
        self.type = try c.decode(AccountType.self, forKey: .type)
        self.currency = try c.decode(Currency.self, forKey: .currency)
        self.isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        self.openingBalance = try c.decodeIfPresent(Money.self, forKey: .openingBalance)
        self.openingBalanceAsOf = try c.decodeIfPresent(Date.self, forKey: .openingBalanceAsOf)
        self.creditLimit = try c.decodeIfPresent(Money.self, forKey: .creditLimit)
        self.maskedReference = try c.decodeIfPresent(String.self, forKey: .maskedReference)
        self.ibanTail = try c.decodeIfPresent(String.self, forKey: .ibanTail)
        let bp = try c.decodeIfPresent(Int.self, forKey: .ownershipShareBasisPoints)
            ?? Account.fullOwnershipBasisPoints
        self.ownershipShareBasisPoints =
            Swift.min(Account.fullOwnershipBasisPoints, Swift.max(0, bp))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(bankName, forKey: .bankName)
        try c.encode(type, forKey: .type)
        try c.encode(currency, forKey: .currency)
        try c.encode(isArchived, forKey: .isArchived)
        try c.encodeIfPresent(openingBalance, forKey: .openingBalance)
        try c.encodeIfPresent(openingBalanceAsOf, forKey: .openingBalanceAsOf)
        try c.encodeIfPresent(creditLimit, forKey: .creditLimit)
        try c.encodeIfPresent(maskedReference, forKey: .maskedReference)
        try c.encodeIfPresent(ibanTail, forKey: .ibanTail)
        try c.encode(ownershipShareBasisPoints, forKey: .ownershipShareBasisPoints)
    }

    public var isCreditCard: Bool { type == .credit }
    public var isCash: Bool       { type == .cash }

    // MARK: - NF-036 helpers

    /// `true` when a usable opening anchor is configured.
    public var hasOpeningAnchor: Bool { openingBalance != nil }

    /// The opening balance pinned to its as-of date, or `nil` if no anchor is set.
    /// `BalanceService` can fold this in as the base figure that running totals build on.
    public func openingAnchor() -> BalanceSnapshot? {
        guard let opening = openingBalance else { return nil }
        return BalanceSnapshot(
            accountId: id,
            balance: opening,
            capturedAt: openingBalanceAsOf ?? Date.distantPast,
            source: .manual
        )
    }

    // MARK: - NF-038 helpers

    /// A short reference shown after the account name to disambiguate duplicates, e.g. `****1017`
    /// or `…4408`. Prefers the explicit masked card reference, falling back to the IBAN tail.
    public var disambiguationReference: String? {
        if let masked = maskedReference, !masked.trimmingCharacters(in: .whitespaces).isEmpty {
            return masked
        }
        if let tail = ibanTail, !tail.trimmingCharacters(in: .whitespaces).isEmpty {
            return "…\(tail)"
        }
        return nil
    }

    /// The system inbox predates language switching. Never change a user-entered account name.
    public var localizedDisplayName: String {
        guard id == IngestionComposition.unassignedAccountId,
              name == "Inbox" || name == "صندوق الوارد" else { return name }
        return String(localized: "account.inbox.name")
    }

    /// `name` with its disambiguation reference appended when one exists, e.g.
    /// "Bank Muscat ****1017". Used by account lists where two rows would otherwise look identical.
    public var displayNameWithReference: String {
        guard let ref = disambiguationReference else { return localizedDisplayName }
        return "\(localizedDisplayName) \(ref)"
    }

    /// Best-effort match of a parsed card/account reference (often only a last-4) to this account.
    /// Compares the trailing run of digits so `"1017"`, `"****1017"`, and `"XXXX1017"` all match a
    /// stored `"****1017"`. Requires at least 3 shared trailing digits to avoid coincidental hits.
    /// Deterministic — feeds the account-mapper, no AI.
    public func referenceMatches(_ parsed: String?) -> Bool {
        guard let parsed else { return false }
        let parsedDigits = Account.trailingDigits(parsed)
        guard !parsedDigits.isEmpty else { return false }
        let candidates = [maskedReference, ibanTail].compactMap { $0 }
        for candidate in candidates {
            let candidateDigits = Account.trailingDigits(candidate)
            guard !candidateDigits.isEmpty else { continue }
            let n = Swift.min(parsedDigits.count, candidateDigits.count)
            if n >= 3, parsedDigits.suffix(n) == candidateDigits.suffix(n) { return true }
        }
        return false
    }

    /// The trailing run of ASCII digits in a string, e.g. `"****1017"` → `"1017"`.
    static func trailingDigits(_ s: String) -> String {
        let digits = s.reversed().prefix { $0.isASCII && $0.isNumber }
        return String(digits.reversed())
    }

    // MARK: - NF-037 Credit-utilization helpers

    /// Utilization as a fraction in `0...1` (or higher if over-limit), given the current
    /// outstanding balance. Returns `nil` when no `creditLimit` is set, the limit is non-positive,
    /// or the account isn't a credit card — there's nothing meaningful to show in those cases.
    ///
    /// `outstanding` and `creditLimit` must share this account's currency; a mismatch returns `nil`
    /// rather than producing a bogus cross-currency ratio (no implicit FX).
    public func utilizationFraction(outstanding: Money) -> Double? {
        guard isCreditCard, let limit = creditLimit, limit.amountMinor > 0 else { return nil }
        guard outstanding.currency == limit.currency else { return nil }
        // Outstanding is conceptually a positive owed amount. A non-positive value means the card
        // owes nothing (paid off, or overpaid into credit) — that's 0% utilization, not `abs`'d
        // into a phantom positive owed amount.
        let owed = Swift.max(0, outstanding.amountMinor)
        return Double(owed) / Double(limit.amountMinor)
    }

    /// Utilization as a whole-number percentage (e.g. `42` for 42%), or `nil` when not computable.
    public func utilizationPercent(outstanding: Money) -> Int? {
        guard let fraction = utilizationFraction(outstanding: outstanding) else { return nil }
        return Int((fraction * 100).rounded())
    }

    /// Remaining headroom on the card = limit − outstanding, floored at zero. `nil` when no limit
    /// is set / not a credit card / currencies mismatch.
    public func availableCredit(outstanding: Money) -> Money? {
        guard isCreditCard, let limit = creditLimit else { return nil }
        guard outstanding.currency == limit.currency else { return nil }
        // Non-positive outstanding ⇒ nothing owed ⇒ the full limit is available (don't `abs` a
        // credit balance into a phantom owed amount, and don't add it on top of the limit).
        let owed = Swift.max(0, outstanding.amountMinor)
        let remaining = Swift.max(0, limit.amountMinor - owed)
        return Money(amountMinor: remaining, currency: limit.currency)
    }

    // MARK: - NF-051 Joint-ownership helpers

    /// Basis points representing full (100%) ownership.
    public static let fullOwnershipBasisPoints = 10_000

    /// `true` when the user owns less than 100% of this account (a joint account).
    public var isJoint: Bool { ownershipShareBasisPoints < Account.fullOwnershipBasisPoints }

    /// The ownership share as a `0...1` fraction, e.g. `5000 bp` → `0.5`.
    public var ownershipFraction: Double {
        Double(ownershipShareBasisPoints) / Double(Account.fullOwnershipBasisPoints)
    }

    /// The user's owned portion of a balance, scaling the amount by the ownership share. Used by
    /// net-worth and zakat so a 50%-owned joint account contributes only half its balance.
    ///
    /// Integer math (`minor × bp / 10000`, split into quotient + remainder to avoid Int64 overflow
    /// on large balances) keeps the result drift-free and in the input's currency.
    public func ownedPortion(of amount: Money) -> Money {
        guard ownershipShareBasisPoints != Account.fullOwnershipBasisPoints else { return amount }
        let full = Int64(Account.fullOwnershipBasisPoints)
        let bp = Int64(ownershipShareBasisPoints)
        let quotient = (amount.amountMinor / full) * bp
        let remainder = (amount.amountMinor % full) * bp / full
        return Money(amountMinor: quotient + remainder, currency: amount.currency)
    }
}
