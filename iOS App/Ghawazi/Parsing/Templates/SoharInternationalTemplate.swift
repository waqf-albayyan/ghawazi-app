// Regex template for Sohar International SMS formats.
import Foundation

/// Sohar International deterministic SMS template — the 6th launch bank (chosen in v0.0.1-alpha).
///
/// Covers account debit, credit and balance message formats.
///
/// Recognised shapes (synthetic) — unique `withdrawn/deposited` verbs (no other launch template uses
/// them, so transactions never cross-claim), `a/c` ref, and a `dd-MMM-yyyy` date:
///   - debit:   `Sohar International: OMR 33.000 withdrawn from a/c 2233 at MERCHANT on dd-MMM-yyyy HH:mm. Avail Bal OMR …`
///   - credit:  `Sohar International: OMR 750.000 deposited to a/c 2233 from SOURCE on dd-MMM-yyyy HH:mm. Avail Bal OMR …`
///   - balance: `Sohar International: a/c 2233 current balance OMR 467.000 on dd-MMM-yyyy HH:mm`
public struct SoharInternationalTemplate: BankTemplate {

    public let bankId = "sohar-international"
    public let displayName = "Sohar International"
    // "Sohar Islamic" is Sohar International's Islamic window; its real SMS arrive under that sender.
    public let senderIds = ["Sohar", "SoharIntl", "Sohar International", "Sohar Islamic", "Bank Sohar Islamic"]

    public init() {}

    private static let currency = Currency.omr

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        if let real = extractSoharReal(rawMessage: rawMessage, senderId: senderId, source: source) {
            return real
        }

        let accountRef = TemplateRegex.firstGroup(in: rawMessage, pattern: #"a/c\s+(\d{3,4})"#)
        // ACC-03: tolerate SMS drift across HH:mm / HH:mm:ss / 12-hour, and (D4) accept the "/" separator
        // alongside the documented "-", instead of one rigid format that silently nils a good parse.
        let dateValue  = TemplateRegex.date(in: rawMessage,
                                            pattern: #"on\s+(\d{2}[-/][A-Za-z]{3}[-/]\d{4}\s+\d{2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?)"#,
                                            formats: ["dd-MMM-yyyy HH:mm", "dd-MMM-yyyy HH:mm:ss",
                                                      "dd/MMM/yyyy HH:mm", "dd/MMM/yyyy HH:mm:ss",
                                                      "dd-MMM-yyyy hh:mm a", "dd/MMM/yyyy hh:mm a"])

        // "withdrawn" = debit, "deposited" = credit. Presence of either marks a transaction.
        if let keyword = TemplateRegex.firstGroup(in: rawMessage, pattern: #"\b(withdrawn|deposited)\b"#) {
            let direction: TransactionDirection = keyword.lowercased() == "deposited" ? .credit : .debit

            // Amount precedes the verb ("OMR 33.000 withdrawn"), not the trailing "Avail Bal" figure.
            guard let amount = TemplateRegex.money(
                in: rawMessage,
                pattern: #"OMR\s+([\d,]+\.\d{3})\s+(?:withdrawn|deposited)"#,
                currency: Self.currency
            ) else {
                return nil // direction present but no amount we understand → decline
            }

            let balance  = TemplateRegex.money(in: rawMessage,
                                               pattern: #"Avail Bal\s+OMR\s+([\d,]+\.\d{3})"#,
                                               currency: Self.currency)
            let merchant = TemplateRegex.firstGroup(
                in: rawMessage,
                // PARSE-16: terminate on the date-introducing " on <digit>", not the first bare "on",
                // so a merchant containing "ON" as a word ("ADD ON STORE") is not truncated.
                pattern: direction == .debit ? #"\bat\s+(.+?)\s+on\s+\d"# : #"\bfrom\s+(.+?)\s+on\s+\d"#
            )

            return ParseResult(
                rawMessage: rawMessage,
                senderId: senderId,
                bankId: bankId,
                importSource: source,
                amount: required(amount),
                direction: required(direction),
                date: required(dateValue),
                merchant: optional(merchant),
                accountRef: optional(accountRef),
                balance: optional(balance)
            )
        }

        // Balance-only notice: no transaction, just the figure → low-confidence, non-transaction.
        if let balance = TemplateRegex.money(in: rawMessage,
                                             pattern: #"current balance\s+OMR\s+([\d,]+\.\d{3})"#,
                                             currency: Self.currency) {
            return ParseResult(
                rawMessage: rawMessage,
                senderId: senderId,
                bankId: bankId,
                importSource: source,
                amount: required(Money?.none),
                direction: required(TransactionDirection?.none),
                date: optional(dateValue),
                accountRef: optional(accountRef),
                balance: optional(balance)
            )
        }

        return nil // not a Sohar International shape we recognise (e.g. OTP, promo)
    }

    // MARK: - Real format (v0.13.8)

    /// Account debit with an OMR amount, date, merchant and available balance.
    /// "A/C … has been debited OMR …", a `dd/MM/yyyy` date, a `by <method>` merchant, and a "Your
    /// available balance is OMR …" figure.
    private func extractSoharReal(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // MA-06: report padding (ACC-13 parity) so a 1-2 digit fraction is demoted to review instead of
        // trusted at high confidence.
        guard TemplateRegex.contains(rawMessage, pattern: #"A/C"#),
              let amountResult = TemplateRegex.moneyReportingPadding(in: rawMessage,
                pattern: #"has been debited\s+OMR\s+\#(TemplateRegex.amountBody)"#, currency: .omr)
        else { return nil }

        let account = TemplateRegex.lastFourDigits(TemplateRegex.firstGroup(in: rawMessage, pattern: #"A/C\s+([0-9#Xx]+)"#))
        let date = TemplateRegex.date(in: rawMessage, pattern: #"on\s+(\d{2}/\d{2}/\d{4})"#, formats: ["dd/MM/yyyy"])
        let merchant = TemplateRegex.firstGroup(in: rawMessage, pattern: #"\bby\s+(.+?)\."#)
        let balance = TemplateRegex.money(in: rawMessage,
            pattern: #"available balance is\s+OMR\s+\#(TemplateRegex.amountBody)"#, currency: .omr)
        let result = ParseResult(
            rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
            amount: required(amountResult.money),
            direction: required(TransactionDirection.debit),
            date: required(date),
            merchant: optional(merchant), accountRef: optional(account), balance: optional(balance))
        return amountResult.fractionWasPadded ? BankMuscatTemplate.demotedToReview(result) : result
    }
}
