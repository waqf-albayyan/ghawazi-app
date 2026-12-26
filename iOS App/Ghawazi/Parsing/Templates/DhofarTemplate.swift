// Regex template for Bank Dhofar SMS formats.
import Foundation

/// Bank Dhofar deterministic SMS template.
///
/// ⚠️ **SCAFFOLD (v0.2.4-alpha).** Patterns are written against **synthetic** samples in
/// `GhawaziTests/Fixtures/Dhofar/samples.json` (flagged `"synthetic": true`) and **must be re-tuned
/// against real redacted Bank Dhofar samples** when the v0.0.3 corpus lands.
///
/// Recognised shapes (synthetic) — `was debited/credited with` phrasing, masked `card XXXXNNNN`,
/// and an `Avbl Bal` figure:
///   - debit:   `Bank Dhofar: Card XXXX7890 was debited with OMR 42.300 at MERCHANT on dd/MM/yyyy HH:mm. Avbl Bal OMR …`
///   - credit:  `Bank Dhofar: Card XXXX7890 was credited with OMR 1,200.000 from SOURCE on dd/MM/yyyy HH:mm. Avbl Bal OMR …`
///   - balance: `Bank Dhofar: Card XXXX7890 available balance OMR 980.000 on dd/MM/yyyy HH:mm`
public struct DhofarTemplate: BankTemplate {

    public let bankId = "bank-dhofar"
    public let displayName = "Bank Dhofar"
    public let senderIds = ["BankDhofar", "Bank Dhofar", "BkDhofar"]

    public init() {}

    private static let currency = Currency.omr

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // PERF-112: normalize the message ONCE here and thread `alreadyNormalized: true` into every
        // currency/money/firstGroup/contains call below, instead of each helper re-folding the same
        // string 3–5×. `normalize` is idempotent, so captures (and thus extracted values) are identical.
        // (The `date(in:pattern:formats:)` helper has no `alreadyNormalized:` overload, so its calls keep
        // passing `rawMessage`; threading it is deferred until Core adds that overload.)
        let normalized = TemplateRegex.normalize(rawMessage)

        if let real = extractDhofarReal(rawMessage: rawMessage, normalized: normalized, senderId: senderId, source: source) {
            return real
        }

        let accountRef = TemplateRegex.firstGroup(in: normalized, pattern: #"card\s+[X\*x]*(\d{3,4})"#, alreadyNormalized: true)
        // ACC-03: tolerate SMS drift across HH:mm / HH:mm:ss / 12-hour, and (D4) the "-" date separator
        // alongside "/", instead of a single rigid format that silently nils an otherwise-perfect parse.
        let dateValue  = TemplateRegex.date(in: rawMessage,
                                            pattern: #"on\s+(\d{2}[/-]\d{2}[/-]\d{4}\s+\d{2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?)"#,
                                            formats: ["dd/MM/yyyy HH:mm", "dd/MM/yyyy HH:mm:ss",
                                                      "dd-MM-yyyy HH:mm", "dd-MM-yyyy HH:mm:ss",
                                                      "dd/MM/yyyy hh:mm a", "dd-MM-yyyy hh:mm a"])

        // Direction keyword distinguishes a transaction from a balance-only notice.
        if let keyword = TemplateRegex.firstGroup(in: normalized, pattern: #"\b(debited|credited)\b"#, alreadyNormalized: true) {
            let direction: TransactionDirection = keyword.lowercased() == "credited" ? .credit : .debit

            // Dhofar inserts "with" before the amount ("debited with OMR 42.300"), unlike Bank Muscat.
            guard let amount = TemplateRegex.money(
                in: normalized,
                pattern: #"(?:debited|credited)\s+with\s+OMR\s+([\d,]+\.\d{3})"#,
                currency: Self.currency,
                alreadyNormalized: true
            ) else {
                return nil // direction present but no amount we understand → decline
            }

            let balance  = TemplateRegex.money(in: normalized,
                                               pattern: #"Avbl Bal\s+OMR\s+([\d,]+\.\d{3})"#,
                                               currency: Self.currency,
                                               alreadyNormalized: true)
            let merchant = TemplateRegex.firstGroup(
                in: normalized,
                // PARSE-16: terminate on the date-introducing " on <digit>", not the first bare "on",
                // so a merchant containing "ON" as a word ("ADD ON STORE") is not truncated.
                pattern: direction == .debit ? #"\bat\s+(.+?)\s+on\s+\d"# : #"\bfrom\s+(.+?)\s+on\s+\d"#,
                alreadyNormalized: true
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
        // ACC-17: anchored to Dhofar's own "card NNNN available balance OMR" lead-in (mirroring
        // Meethaq/Nizwa). A bare `available balance OMR` substring also appears in other banks'
        // notices, so under sender-less content routing an unanchored match would cross-claim them.
        if let balance = TemplateRegex.money(in: normalized,
                                             pattern: #"card\s+[X\*x]*\d{3,4}\s+available balance\s+OMR\s+([\d,]+\.\d{3})"#,
                                             currency: Self.currency,
                                             alreadyNormalized: true) {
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

        return nil // not a Bank Dhofar shape we recognise (e.g. OTP, promo)
    }

    // MARK: - Real formats (v0.13.8)

    /// Bank Dhofar's real alerts: an **account credit** ("Your account … has been credited of OMR … on
    /// dd-MM-yyyy. Your Available Balance is OMR …") and a **foreign-currency debit-card** use ("Your
    /// Debit Card no … has been used at … for USD … . Your Available Balance is OMR …"). The FX card use
    /// is demoted to review (its amount is in a foreign currency; the balance stays OMR).
    // PERF-112: `normalized` is the once-normalized `rawMessage` from `extract`; thread it (with
    // `alreadyNormalized: true`) through the currency/money/firstGroup/contains calls so the FX path
    // doesn't re-fold the message 3–5×. `rawMessage` is still stored on the result and used for the
    // `date(...)` calls (no `alreadyNormalized:` overload yet — deferred).
    private func extractDhofarReal(rawMessage: String, normalized: String, senderId: String?, source: ImportSource) -> ParseResult? {
        let balance = TemplateRegex.money(in: normalized,
            pattern: #"Available Balance is\s+OMR\s+\#(TemplateRegex.amountBody)"#, currency: .omr,
            alreadyNormalized: true)
        let date = TemplateRegex.date(in: rawMessage, pattern: #"on\s+(\d{2}-\d{2}-\d{4})"#, formats: ["dd-MM-yyyy"])

        // Account credit. MA-06: report padding (ACC-13 parity) so a 1-2 digit fraction is demoted to
        // review instead of trusted at high confidence.
        if let amountResult = TemplateRegex.moneyReportingPadding(in: normalized,
                pattern: #"has been credited of\s+OMR\s+\#(TemplateRegex.amountBody)"#, currency: .omr,
                alreadyNormalized: true) {
            let account = TemplateRegex.lastFourDigits(TemplateRegex.firstGroup(in: normalized, pattern: #"account\s+([0-9Xx]+)"#, alreadyNormalized: true))
            let result = ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: required(amountResult.money),
                direction: required(TransactionDirection.credit),
                date: required(date),
                accountRef: optional(account), balance: optional(balance))
            return amountResult.fractionWasPadded ? BankMuscatTemplate.demotedToReview(result) : result
        }

        // Foreign-currency debit-card use.
        if TemplateRegex.contains(normalized, pattern: #"Debit Card no"#, alreadyNormalized: true),
           TemplateRegex.contains(normalized, pattern: #"has been used at"#, alreadyNormalized: true) {
            let currency = HeuristicParser.currency(in: normalized, alreadyNormalized: true)
            guard let amount = TemplateRegex.money(in: normalized,
                    pattern: #"for\s+\#(TemplateRegex.currencyToken)\s+\#(TemplateRegex.amountBody)"#,
                    currency: currency, alreadyNormalized: true) else { return nil }
            let card = TemplateRegex.lastFourDigits(TemplateRegex.firstGroup(in: normalized, pattern: #"Debit Card no\s+([A-Z0-9Xx]+)"#, alreadyNormalized: true))
            let merchant = TemplateRegex.firstGroup(in: normalized, pattern: #"used at\s+(.+?)\s+for\b"#, alreadyNormalized: true)
            let result = ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: required(amount),
                direction: required(TransactionDirection.debit),
                date: required(date),
                merchant: optional(merchant), accountRef: optional(card), balance: optional(balance))
            // ACC-11: foreign currency differs from home OMR — keep the value but route to review.
            return currency.code == Currency.omr.code ? result : BankMuscatTemplate.demotedToReview(result)
        }
        return nil
    }
}
