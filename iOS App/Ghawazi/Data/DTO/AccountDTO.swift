// SwiftData persistence model for `Account` — flattens the domain value type into scalar columns.
import SwiftData
import Foundation

/// SwiftData row for `Account` (added in SchemaV2, v0.5.0).
///
/// `Account` is a value type and cannot be persisted directly, so this DTO mirrors it as scalar
/// columns. `currency` is stored as **code + scale** (not just the code) so a currency with a
/// non-standard minor-unit scale round-trips exactly, rather than being re-derived from the known
/// table on read — accounts are user-configured and must survive verbatim.
///
/// Column mapping:
///   typeRaw                       →  AccountType.rawValue
///   currencyCode + currencyScale  →  Currency
///
/// The NF-036/037/038/051 extras (opening balance, credit limit, masked reference, IBAN tail,
/// ownership share) are stored as additive-optional columns so pre-existing rows migrate lightweight
/// (SwiftData backfills each as `nil`/`nil default`) and round-trip verbatim. `Money` is flattened
/// into its own minor-units + currency-code pair; a missing amount means the field is unset.
///
/// `id` is `.unique` so fetch-by-id and upsert behave correctly. `bankName` is nil for cash accounts.
@Model
final class AccountDTO {

    @Attribute(.unique) var id: UUID
    var name: String
    var bankName: String?
    var typeRaw: String        // AccountType.rawValue
    var currencyCode: String
    var currencyScale: Int     // Currency.minorUnitScale, stored so custom scales survive
    var isArchived: Bool
    // Local removal intent. Retain only IDs/time so a queued ingest cannot orphan a row
    // after the account disappears. These markers are never accounts in reads or exports.
    var removedAt: Date?
    var movedTo: UUID?

    func markRemoved(destination: UUID?) {
        update(from: Account(id: id, name: "", type: .cash, currency: .omr, isArchived: true))
        movedTo = destination
        removedAt = Date()
    }

    // NF-036 opening-balance anchor (Money flattened to minor + code; both nil when unset).
    var openingBalanceMinor: Int?
    var openingBalanceCurrencyCode: String?
    var openingBalanceAsOf: Date?
    // NF-037 credit limit (Money flattened; nil when unset).
    var creditLimitMinor: Int?
    var creditLimitCurrencyCode: String?
    // NF-038 masked reference / IBAN tail.
    var maskedReference: String?
    var ibanTail: String?
    // NF-051 ownership share in basis points; nil (from older rows) reads back as full ownership.
    var ownershipShareBasisPoints: Int?

    init(
        id: UUID,
        name: String,
        bankName: String?,
        typeRaw: String,
        currencyCode: String,
        currencyScale: Int,
        isArchived: Bool,
        openingBalanceMinor: Int? = nil,
        openingBalanceCurrencyCode: String? = nil,
        openingBalanceAsOf: Date? = nil,
        creditLimitMinor: Int? = nil,
        creditLimitCurrencyCode: String? = nil,
        maskedReference: String? = nil,
        ibanTail: String? = nil,
        ownershipShareBasisPoints: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.bankName = bankName
        self.typeRaw = typeRaw
        self.currencyCode = currencyCode
        self.currencyScale = currencyScale
        self.isArchived = isArchived
        self.openingBalanceMinor = openingBalanceMinor
        self.openingBalanceCurrencyCode = openingBalanceCurrencyCode
        self.openingBalanceAsOf = openingBalanceAsOf
        self.creditLimitMinor = creditLimitMinor
        self.creditLimitCurrencyCode = creditLimitCurrencyCode
        self.maskedReference = maskedReference
        self.ibanTail = ibanTail
        self.ownershipShareBasisPoints = ownershipShareBasisPoints
    }

    // MARK: - Domain → DTO

    convenience init(account: Account) {
        self.init(
            id: account.id,
            name: account.name,
            bankName: account.bankName,
            typeRaw: account.type.rawValue,
            currencyCode: account.currency.code,
            currencyScale: account.currency.minorUnitScale,
            isArchived: account.isArchived,
            openingBalanceMinor: account.openingBalance.map { Int($0.amountMinor) },
            openingBalanceCurrencyCode: account.openingBalance?.currency.code,
            openingBalanceAsOf: account.openingBalanceAsOf,
            creditLimitMinor: account.creditLimit.map { Int($0.amountMinor) },
            creditLimitCurrencyCode: account.creditLimit?.currency.code,
            maskedReference: account.maskedReference,
            ibanTail: account.ibanTail,
            ownershipShareBasisPoints: account.ownershipShareBasisPoints
        )
    }

    // MARK: - DTO → Domain

    var domainModel: Account {
        let accountCurrency = Currency(code: currencyCode, minorUnitScale: currencyScale)
        return Account(
            id: id,
            name: name,
            bankName: bankName,
            type: AccountType(rawValue: typeRaw) ?? .debit,
            currency: accountCurrency,
            isArchived: isArchived,
            openingBalance: Self.money(minor: openingBalanceMinor,
                                       code: openingBalanceCurrencyCode,
                                       accountCurrency: accountCurrency),
            openingBalanceAsOf: openingBalanceAsOf,
            creditLimit: Self.money(minor: creditLimitMinor,
                                    code: creditLimitCurrencyCode,
                                    accountCurrency: accountCurrency),
            maskedReference: maskedReference,
            ibanTail: ibanTail,
            ownershipShareBasisPoints: ownershipShareBasisPoints ?? Account.fullOwnershipBasisPoints
        )
    }

    /// Rebuild a flattened `Money`. Preserves the account's exact scale when the stored code matches
    /// the account currency (the common case), otherwise resolves the scale from the known table.
    private static func money(minor: Int?, code: String?, accountCurrency: Currency) -> Money? {
        guard let minor, let code else { return nil }
        let currency = code == accountCurrency.code ? accountCurrency : Currency(code: code)
        return Money(amountMinor: Int64(minor), currency: currency)
    }

    // MARK: - In-place update

    func update(from account: Account) {
        name = account.name
        bankName = account.bankName
        typeRaw = account.type.rawValue
        currencyCode = account.currency.code
        currencyScale = account.currency.minorUnitScale
        isArchived = account.isArchived
        openingBalanceMinor = account.openingBalance.map { Int($0.amountMinor) }
        openingBalanceCurrencyCode = account.openingBalance?.currency.code
        openingBalanceAsOf = account.openingBalanceAsOf
        creditLimitMinor = account.creditLimit.map { Int($0.amountMinor) }
        creditLimitCurrencyCode = account.creditLimit?.currency.code
        maskedReference = account.maskedReference
        ibanTail = account.ibanTail
        ownershipShareBasisPoints = account.ownershipShareBasisPoints
        // id is immutable.
    }
}
