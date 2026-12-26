// Regex template for Meethaq (Bank Muscat Islamic) SMS formats.
import Foundation

/// Meethaq (Bank Muscat's Islamic banking arm) deterministic SMS template.
///
/// Covers purchase, credit, balance, reversal, deposit and credit email formats.
///
/// Recognised shapes (synthetic) — amount precedes the direction keyword, `acct` ref, ISO-style
/// `yyyy/MM/dd` date, and a `Bal:` figure:
///   - debit:   `Meethaq: OMR 8.250 debited from acct 9012 at MERCHANT on yyyy/MM/dd HH:mm. Bal: OMR …`
///   - credit:  `Meethaq: OMR 300.000 credited to acct 9012 from SOURCE on yyyy/MM/dd HH:mm. Bal: OMR …`
///   - balance: `Meethaq: acct 9012 balance OMR 540.000 on yyyy/MM/dd HH:mm`
public struct MeethaqTemplate: BankTemplate {

    public let bankId = "meethaq"
    public let displayName = "Meethaq"
    public let senderIds = ["Meethaq", "Meethaq-OM", "ميثاق", "بنك ميثاق",
                            "MeethaqNotifications@bankmuscat.com"]   // email alerts route by full From address (v0.13.8)

    public init() {}

    private static let currency = Currency.omr

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // Multi-line EMAIL credit advice (v0.13.8), tried first when the source is email.
        if source == .email, let email = extractEmailAlert(rawMessage: rawMessage, senderId: senderId, source: source) {
            return email
        }
        // Real format (v0.0.3): Meethaq emits the **same** card-processor alert as Bank Muscat (its
        // parent), so the two are distinguishable only by sender — see `extractOmanCardProcessorAlert`.
        if let mobile = extractOmanMobilePayment(rawMessage: rawMessage, senderId: senderId, source: source) {
            return mobile
        }
        if let real = extractOmanCardProcessorAlert(rawMessage: rawMessage, senderId: senderId, source: source) {
            return real
        }
        if let real = extractMeethaqReal(rawMessage: rawMessage, senderId: senderId, source: source) {
            return real
        }

        // PARSE-32: require 4 digits for the masked account/card ref (the masked-ref convention used
        // elsewhere). A 3-digit run yields a too-short, ambiguous key that collides across accounts.
        let accountRef = TemplateRegex.firstGroup(in: rawMessage, pattern: #"acct\s+(\d{4})"#)
        // ACC-03: tolerate SMS drift across HH:mm / HH:mm:ss / 12-hour, and (D4) accept the "-" separator
        // alongside the documented "/", instead of one rigid format that silently nils a good parse.
        let dateValue  = TemplateRegex.date(in: rawMessage,
                                            pattern: #"on\s+(\d{4}[/-]\d{2}[/-]\d{2}\s+\d{2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?)"#,
                                            formats: ["yyyy/MM/dd HH:mm", "yyyy/MM/dd HH:mm:ss",
                                                      "yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm:ss",
                                                      "yyyy/MM/dd hh:mm a", "yyyy-MM-dd hh:mm a"])

        // Direction keyword distinguishes a transaction from a balance-only notice.
        if let keyword = TemplateRegex.firstGroup(in: rawMessage, pattern: #"\b(debited|credited)\b"#) {
            let direction: TransactionDirection = keyword.lowercased() == "credited" ? .credit : .debit

            // Amount precedes the keyword here ("OMR 8.250 debited"), not the trailing "Bal:" figure.
            // MA-06: widen to `amountBody` (1-3 digit fraction) and report padding so a 1-2 digit
            // fraction is demoted to review instead of being silently rejected outright (as the old
            // fixed `\d{3}` did) or trusted at high confidence.
            guard let amountResult = TemplateRegex.moneyReportingPadding(
                in: rawMessage,
                pattern: #"OMR\s+\#(TemplateRegex.amountBody)\s+(?:debited|credited)"#,
                currency: Self.currency
            ) else {
                return nil // direction present but no amount we understand → decline
            }
            let amount = amountResult.money

            let balance  = TemplateRegex.money(in: rawMessage,
                                               pattern: #"Bal:\s+OMR\s+([\d,]+\.\d{3})"#,
                                               currency: Self.currency)
            let merchant = TemplateRegex.firstGroup(
                in: rawMessage,
                // PARSE-16: terminate on the date-introducing " on <digit>", not the first bare "on",
                // so a merchant containing "ON" as a word ("ADD ON STORE") is not truncated.
                pattern: direction == .debit ? #"\bat\s+(.+?)\s+on\s+\d"# : #"\bfrom\s+(.+?)\s+on\s+\d"#
            )

            let result = ParseResult(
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
            // MA-06: a padded (fewer-than-scale) fraction is routed to review (ACC-13 parity).
            return amountResult.fractionWasPadded ? BankMuscatTemplate.demotedToReview(result) : result
        }

        // Balance-only notice: no transaction, just the figure → low-confidence, non-transaction.
        // Anchored to Meethaq's own "acct NNNN balance OMR" lead-in: a bare `balance OMR` substring
        // also appears in Bank Nizwa/Dhofar/Sohar balance notices, and under sender-less content
        // routing (Meethaq precedes those banks) it would otherwise mis-claim them.
        if let balance = TemplateRegex.money(in: rawMessage,
                                             pattern: #"acct\s+\d{3,4}\s+balance\s+OMR\s+([\d,]+\.\d{3})"#,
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

        return nil // not a Meethaq shape we recognise (e.g. OTP, promo)
    }

    // MARK: - Email credit advice (v0.13.8)

    /// Multi-line email credit advice with an account number, amount, value date and payment detail.
    /// The body is collapsed to one line; the value-date is date-only (→ midnight Muscat). The detail
    /// block's payload is captured as a reference (e.g. BMCT…) or a counterparty name when present.
    private func extractEmailAlert(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // PERF-120: fold normalize + whitespace-collapse into one scalar pass (was two full-string
        // rebuilds: `collapseWhitespace(normalize(...))`). Output is identical; downstream calls already
        // pass `alreadyNormalized: true`.
        let text = TemplateRegex.normalizeCollapsingWhitespace(rawMessage)
        guard TemplateRegex.contains(text, pattern: #"has been credited by"#, alreadyNormalized: true),
              TemplateRegex.contains(text, pattern: #"value date"#, alreadyNormalized: true),
              // MA-06: widen to `amountBody` and report padding (was already using `amountBody`, but a
              // plain `money(...)` — switch to the padding-reporting variant so a 1-2 digit fraction is
              // demoted to review instead of trusted at high confidence).
              let amountResult = TemplateRegex.moneyReportingPadding(
                in: text, pattern: #"credited by\s+OMR\s+\#(TemplateRegex.amountBody)"#,
                currency: Self.currency, alreadyNormalized: true)
        else { return nil }
        let amount = amountResult.money

        let account = TemplateRegex.lastFourDigits(
            TemplateRegex.firstGroup(in: text, pattern: #"account\s+([0-9xX]+)\s+with"#, alreadyNormalized: true))
        // Preserve the entire year. A two-digit prefix of a four-digit year can itself parse.
        let date = TemplateRegex.firstGroup(
            in: text, pattern: #"value date\s+(\d{2}/\d{2}/\d{2}(?:\d{2})?)\b"#, alreadyNormalized: true
        ).flatMap { token in
            TemplateRegex.parseDate(token, formats: [token.count == 8 ? "MM/dd/yy" : "MM/dd/yyyy"],
                                    alreadyNormalized: true)
        }
        // Reference (e.g. "BMCT013362223852") or, for a transfer, the counterparty name.
        let detail = TemplateRegex.firstGroup(in: text, patterns: [
            #"\b([A-Z]{2,}\d{6,})\b"#,
            #"Transfer\s+([A-Z][A-Za-z ]+?)\s+(?:Kind regards|Kind regard|To unsubscribe)"#
        ], alreadyNormalized: true)

        let result = ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: source,
            amount: required(amount),
            direction: required(TransactionDirection.credit),
            date: required(date),
            merchant: optional(detail),
            accountRef: optional(account))
        return amountResult.fractionWasPadded ? BankMuscatTemplate.demotedToReview(result) : result
    }

    // MARK: - Real credit / reversal / deposit (v0.13.8)

    /// Meethaq's real **English credit / reversal** ("OMR … has been credited to your a/c …" /
    /// "fund transfer of OMR … has been reversed and credited …") and **Arabic deposit** ("تم إيداع …
    /// إلى حسابك رقم … رصيدك الحالي في الحساب هو …"). A reversal is a credit carrying `status: .reversed`
    /// so the UI can distinguish a refunded/undone transfer from ordinary income.
    private func extractMeethaqReal(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // English credit / reversal — both end with "New Available Balance is OMR …".
        if TemplateRegex.contains(rawMessage, pattern: #"has been (?:credited|reversed)"#),
           TemplateRegex.contains(rawMessage, pattern: #"a/c"#),
           // MA-06: report padding so a 1-2 digit fraction is demoted to review.
           let amountResult = TemplateRegex.moneyReportingPadding(in: rawMessage, patterns: [
                #"OMR\s+\#(TemplateRegex.amountBody)\s+has been credited"#,
                #"of\s+OMR\s+\#(TemplateRegex.amountBody)\s+has been reversed"#
           ], currency: Self.currency) {
            let amount = amountResult.money
            // PERF-111: fold once here and use `isReversal(folded:)`, mirroring `isReversal(in:)`'s own
            // `foldArabicForMatch(normalize(...))` (identical result), so the reversal stamp routes
            // through the shared folded overload rather than re-normalizing+folding inside the call.
            let folded = TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(rawMessage))
            let account = TemplateRegex.firstGroup(in: rawMessage, pattern: #"a/c\s+[\dXx\*]*(\d{4})"#)
            let date = TemplateRegex.date(in: rawMessage,
                pattern: #"on\s+(\d{2}/\d{2}/\d{4}\s+\d{2}:\d{2}(?::\d{2})?)"#,
                formats: ["dd/MM/yyyy HH:mm:ss", "dd/MM/yyyy HH:mm"])
            let balance = TemplateRegex.money(in: rawMessage,
                pattern: #"New Available Balance is\s+OMR\s+\#(TemplateRegex.amountBody)"#, currency: Self.currency)
            // The credit's source/counterparty ("by SPF", "from bank muscat CDM"); absent on a reversal.
            // P-10: terminate on the date-introducing " on <digit>", not the bare "on", so a
            // counterparty containing "on" as a word isn't truncated (PARSE-16 parity).
            let counterparty = TemplateRegex.firstGroup(in: rawMessage, patterns: [#"\bby\s+(.+?)\s+on\s+\d"#, #"\bfrom\s+(.+?)\s+on\s+\d"#])
            let result = ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: required(amount),
                direction: required(TransactionDirection.credit),
                date: required(date),
                merchant: optional(counterparty),
                accountRef: optional(account),
                balance: optional(balance),
                status: HeuristicParser.isReversal(folded: folded) ? .reversed : .posted)
            return amountResult.fractionWasPadded ? BankMuscatTemplate.demotedToReview(result) : result
        }

        // Arabic deposit ("تم إيداع … رصيدك الحالي في الحساب هو …"). The account number is sometimes glued
        // to "بتاريخ" with no space, so the last-4 capture stops before it.
        if TemplateRegex.contains(rawMessage, pattern: #"تم إيداع"#),
           TemplateRegex.contains(rawMessage, pattern: #"رصيدك الحالي"#),
           let amountResult = arabicDepositAmount(in: rawMessage) {
            let amount = amountResult.money
            let account = TemplateRegex.firstGroup(in: rawMessage, pattern: #"حسابك رقم\s+[\dXx\*]*(\d{4})"#)
            let date = TemplateRegex.date(in: rawMessage,
                pattern: #"بتاريخ\s*(\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2})"#, formats: ["yyyy/MM/dd HH:mm:ss"])
            let balance = TemplateRegex.money(in: rawMessage,
                pattern: #"رصيدك الحالي(?:\s+في الحساب)?\s+هو\s+\#(TemplateRegex.amountBody)"#, currency: Self.currency)
            let result = ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: required(amount),
                direction: required(TransactionDirection.credit),
                date: required(date),
                accountRef: optional(account),
                balance: optional(balance))
            return amount.currency != .omr || amountResult.fractionWasPadded
                ? BankMuscatTemplate.demotedToReview(result) : result
        }
        return nil
    }
}
