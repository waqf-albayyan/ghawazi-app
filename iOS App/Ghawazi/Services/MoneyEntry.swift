import Foundation

/// Decimal-pad input, including pasted Arabic/Persian digits. A lone comma is decimal even
/// on a dot keyboard. Never drop a separator if that could turn overprecision into a larger sum.
enum MoneyEntry {
    enum Failure: Error, Equatable {
        case invalid
        case nonPositive
    }

    static func parse(_ raw: String, currency: Currency, locale: Locale = .current,
                      allowZero: Bool = false) -> Result<Money, Failure> {
        var text = Money.foldDigitsToASCII(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        let decimal: Character
        if text.contains("٫") {
            decimal = "٫"
        } else if text.contains(","), !text.contains(".") || locale.decimalSeparator == "," {
            decimal = ","
        } else {
            decimal = "."
        }
        let parts = text.split(separator: decimal, omittingEmptySubsequences: false)
        guard let whole = parts.first, parts.count <= 2 else { return .failure(.invalid) }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        if parts.count == 2 {
            guard !fraction.isEmpty, fraction.count <= currency.minorUnitScale,
                  fraction.allSatisfy({ $0.isASCII && $0.isNumber }) else { return .failure(.invalid) }
        }

        // Accept grouped amounts only with unambiguous thousands groups. A lone period
        // remains decimal even in a comma locale, including on prefilled edit screens.
        let grouping: Character = whole.contains("٬") ? "٬" : (decimal == "," ? "." : ",")
        let groups = whole.split(separator: grouping, omittingEmptySubsequences: false)
        var integer = String(whole)
        if groups.count > 1 {
            guard (1...3).contains(groups[0].count),
                  groups.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return .failure(.invalid) }
            integer = groups.joined()
        }
        guard !integer.contains(where: { ".,٫٬".contains($0) }) else { return .failure(.invalid) }
        text = integer + (fraction.isEmpty ? "" : "." + fraction)
        guard let money = try? Money(decimalString: text, currency: currency) else { return .failure(.invalid) }
        guard money.amountMinor > 0 || (allowZero && money.amountMinor == 0) else {
            return .failure(.nonPositive)
        }
        return .success(money)
    }
}

/// Only an explicit off toggle supplies nil. A bad enabled field rejects the entire draft.
struct SubAccountLimits {
    let allowanceMinor: Int64?
    let capMinor: Int64?

    init?(allowance: String?, cap: String?, currency: Currency, locale: Locale = .current) {
        do {
            allowanceMinor = try allowance.map { try MoneyEntry.parse($0, currency: currency, locale: locale).get().amountMinor }
            capMinor = try cap.map { try MoneyEntry.parse($0, currency: currency, locale: locale).get().amountMinor }
        } catch {
            return nil
        }
    }

    func applying(to account: SubAccount, cadence: AllowanceSchedule.Cadence) -> SubAccount {
        var updated = account
        updated.allowance = allowanceMinor.map {
            AllowanceSchedule(amountMinor: $0, cadence: cadence, lastPaidAt: account.allowance?.lastPaidAt)
        }
        updated.spendingCapMinor = capMinor
        return updated
    }
}
