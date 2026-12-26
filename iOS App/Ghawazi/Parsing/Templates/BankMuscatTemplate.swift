// Regex template for Bank Muscat SMS formats.
import Foundation

/// Bank Muscat deterministic SMS template.
///
/// Covers purchase, credit, balance, internal transfer and card email formats.
///
/// Recognised shapes (synthetic):
///   - debit:   `… account XXXXXX1234 has been debited OMR 25.500 at MERCHANT on dd/MM/yyyy HH:mm. Avl Bal OMR …`
///   - credit:  `… account XXXXXX1234 has been credited OMR 1,500.000 from SOURCE on dd/MM/yyyy HH:mm. Avl Bal OMR …`
///   - balance: `… available balance for account XXXXXX1234 is OMR 1,234.560 on dd/MM/yyyy HH:mm`
///
/// Shared regex/field mechanics live in `TemplateRegex` and the `BankTemplate` extension; only the
/// Bank-Muscat-specific patterns live here.
public struct BankMuscatTemplate: BankTemplate {

    public let bankId = "bank-muscat"
    public let displayName = "Bank Muscat"
    public let senderIds = ["BankMuscat", "Bank Muscat", "BkMuscat", "مسقط", "بنك مسقط",
                            "Noreply@bankmuscat.com"]   // email alerts route by full From address (v0.13.8)

    public init() {}

    private static let currency = Currency.omr

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // Multi-line EMAIL alert (v0.13.8), tried first when the source is email.
        if source == .email, let email = extractEmailAlert(rawMessage: rawMessage, senderId: senderId, source: source) {
            return email
        }
        // Real formats (v0.0.3, redacted corpus): the shared English card alert, then the Arabic
        // debit alert. Tried before the synthetic scaffold so production messages win.
        if let mobile = extractOmanMobilePayment(rawMessage: rawMessage, senderId: senderId, source: source) {
            return mobile
        }
        if let real = extractOmanCardProcessorAlert(rawMessage: rawMessage, senderId: senderId, source: source) {
            return real
        }
        if let arabic = extractArabicDebitAlert(rawMessage: rawMessage, senderId: senderId, source: source) {
            return arabic
        }
        if let transfer = extractArabicInternalTransfer(rawMessage: rawMessage, senderId: senderId, source: source) {
            return transfer
        }

        // PARSE-32: require 4 digits for the masked account/card ref (the masked-ref convention used
        // elsewhere). A 3-digit run yields a too-short, ambiguous key that collides across accounts.
        let accountRef = TemplateRegex.firstGroup(in: rawMessage, pattern: #"account\s+[X\*x]*(\d{4})"#)
        // ACC-03: tolerate SMS drift — accept single- or double-digit hours and an optional AM/PM suffix
        // (e.g. "3:30 PM"), not just the canonical 24-hour "HH:mm".
        let dateValue  = TemplateRegex.date(
            in: rawMessage,
            patterns: [#"on\s+(\d{2}/\d{2}/\d{4}\s+\d{1,2}:\d{2}(?::\d{2})?\s?(?:[AaPp][Mm])?)"#,
                       #"on\s+(\d{2}/\d{2}/\d{4})"#],
            formats: ["dd/MM/yyyy HH:mm:ss", "dd/MM/yyyy HH:mm",
                      "dd/MM/yyyy h:mm:ss a", "dd/MM/yyyy h:mm a",
                      "dd/MM/yyyy hh:mm:ss a", "dd/MM/yyyy hh:mm a",
                      "dd/MM/yyyy"])

        // Direction keyword distinguishes a transaction from a balance-only notice.
        if let keyword = TemplateRegex.firstGroup(in: rawMessage, pattern: #"\b(debited|credited)\b"#) {
            let direction: TransactionDirection = keyword.lowercased() == "credited" ? .credit : .debit

            // Amount sits immediately after the direction keyword (not the "Avl Bal" figure).
            guard let amount = TemplateRegex.money(
                in: rawMessage,
                pattern: #"(?:debited|credited)\s+OMR\s+([\d,]+\.\d{3})"#,
                currency: Self.currency
            ) else {
                return nil // direction present but no amount we understand → decline
            }

            let balance  = TemplateRegex.money(in: rawMessage,
                                               pattern: #"Avl Bal\s+OMR\s+([\d,]+\.\d{3})"#,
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

        // Balance-only notice: no direction, no transaction amount — just the balance figure.
        // Required fields stay absent so `overallConfidence` is .low (it is not a transaction).
        // Anchored to Bank Muscat's "available balance for account NNNN is OMR" lead-in: a bare
        // `is OMR` substring also appears in other banks' balance notices, so under sender-less content
        // routing an unanchored match would cross-claim them.
        if let balance = TemplateRegex.money(in: rawMessage,
                                             pattern: #"available balance for account\s+[X\*x]*\d{3,4}\s+is\s+OMR\s+([\d,]+\.\d{3})"#,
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

        return nil // not a Bank Muscat shape we recognise (e.g. OTP, promo)
    }

    /// Arabic card debit with an amount, account suffix, merchant, date and balance.
    /// The amount **precedes** the currency token; the date is bare `yyyyMMdd`; the balance follows
    /// "رصيدك الحالي هو". It requires the distinctive "بطاقة الخصم المباشر"/"رصيدك الحالي" framing so
    /// it never claims Bank Nizwa's Arabic alert (which uses "الرصيد المتوفر هو" / "ر.ع").
    private func extractArabicDebitAlert(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // Gate on the genuinely Bank-Muscat-distinctive "بطاقة الخصم المباشر" (direct-debit-card)
        // framing. "رصيدك الحالي" is a generic balance label (used below to read the balance value) and
        // too weak to route on — it must not be a routing discriminator.
        // ACC-11: detect the currency token rather than forcing OMR — a foreign-currency Bank Muscat
        // alert (overseas card use, USD/EUR/AED) uses the same Arabic framing, and forcing .omr would
        // store "USD 25.99" as 25.990 OMR (a 10x scale error). The token alternation accepts the OMR
        // spellings AND foreign ISO codes/symbols; `HeuristicParser.currency` resolves the concrete one.
        // PERF-112: normalize once here, then thread `alreadyNormalized: true` so the currency probe,
        // the amount/balance money reads, and the gate/field captures don't re-fold the same message 3–5×.
        let text = TemplateRegex.normalize(rawMessage)
        let detectedCurrency = HeuristicParser.currency(in: text, alreadyNormalized: true)
        let isForeign = detectedCurrency.code != Currency.omr.code

        guard TemplateRegex.contains(text, pattern: #"بطاقة الخصم المباشر"#, alreadyNormalized: true),
              let amountResult = TemplateRegex.moneyReportingPadding(
                in: text,
                pattern: #"تم خصم\s+\#(TemplateRegex.amountBody)\s*\#(Self.currencyToken)"#,
                currency: detectedCurrency,
                alreadyNormalized: true)
        else { return nil }
        let amount = amountResult.money

        let accountRef = TemplateRegex.firstGroup(in: text, pattern: #"رقم\s+[\dXx\*]*(\d{4})"#, alreadyNormalized: true)
        let merchant   = TemplateRegex.firstGroup(in: text, pattern: #"في\s+(.+?)\s+بتاريخ"#, alreadyNormalized: true)
        // P-13: the capture allows 6-8 digits, but only "yyyyMMdd" was in the format list — a genuine
        // 6-digit drift ("yyMMdd") silently failed to parse, dropping an otherwise-perfect debit's
        // required date and demoting it to review. Try the 8-digit form first (so an 8-digit token
        // isn't mis-parsed as a truncated 6-digit one), then fall back to "yyMMdd".
        let date       = TemplateRegex.date(in: text, pattern: #"بتاريخ\s+(\d{6,8})"#, formats: ["yyyyMMdd", "yyMMdd"])
        let balance    = TemplateRegex.money(
            in: text,
            pattern: #"رصيدك الحالي هو\s+\#(TemplateRegex.amountBody)\s*\#(Self.currencyToken)"#,
            currency: detectedCurrency,
            alreadyNormalized: true)

        let result = ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: source,
            amount: required(amount),
            direction: required(TransactionDirection.debit),
            date: required(date),
            merchant: optional(merchant),
            accountRef: optional(accountRef),
            balance: optional(balance)
        )
        // ACC-11: a foreign currency differs from the account's home currency — keep the amount but
        // demote required fields to review so it is verified before counting as home-currency spend.
        // ACC-13: same for a partial-fraction amount (`8.71 OMR` → padded to 8.710), so a possibly-
        // truncated value is verified rather than stored at high confidence.
        return (isForeign || amountResult.fractionWasPadded) ? Self.demotedToReview(result) : result
    }

    /// Email debit with Account number, Description, Amount, Date/Time and Transaction Country labels.
    /// The body is collapsed to one line so the anchored label patterns span the original line breaks. A
    /// non-Oman transaction country is folded into the foreign-currency review demotion.
    private func extractEmailAlert(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // PERF-120: one scalar pass (normalize + whitespace-collapse) instead of two full-string rebuilds.
        let text = TemplateRegex.normalizeCollapsingWhitespace(rawMessage)
        guard TemplateRegex.contains(text, pattern: #"Account number\s*:"#, alreadyNormalized: true),
              TemplateRegex.contains(text, pattern: #"Amount\s*:"#, alreadyNormalized: true) else { return nil }

        let currency = HeuristicParser.currency(in: text, alreadyNormalized: true)  // PERF-112: text already normalized (line above)
        guard let amountResult = TemplateRegex.moneyReportingPadding(
            in: text, pattern: #"Amount\s*:\s*\#(Self.currencyToken)\s*\#(TemplateRegex.amountBody)"#,
            currency: currency, alreadyNormalized: true) else { return nil }
        let amount = amountResult.money

        let account = TemplateRegex.lastFourDigits(
            TemplateRegex.firstGroup(in: text, pattern: #"Account number\s*:\s*([0-9*\s]+?)\s*(?:Description|Amount)"#, alreadyNormalized: true))
        let card = TemplateRegex.lastFourDigits(
            TemplateRegex.firstGroup(in: text, pattern: #"Debit card number\s+([0-9*\s]+?)\s*(?:has been|Account)"#, alreadyNormalized: true))
        let merchant = TemplateRegex.firstGroup(in: text, pattern: #"Description\s*:\s*(.+?)\s*Amount\s*:"#, alreadyNormalized: true)
        let date = TemplateRegex.date(in: text, pattern: #"Date/Time\s*:\s*(.+?)\s*Transaction Country"#,
                                      formats: ["dd MMM yyyy HH:mm", "dd MMM yyyy HH:mm:ss", "dd MMM yyyy"])
        let country = TemplateRegex.firstGroup(in: text, pattern: #"Transaction Country\s*:\s*([A-Za-z ]+?)\s*(?:Kind|This|To unsubscribe|$)"#, alreadyNormalized: true)

        let result = ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: source,
            amount: required(amount),
            direction: required(TransactionDirection.debit),
            date: required(date),
            merchant: optional(merchant),
            accountRef: optional(account ?? card))
        // A foreign currency OR a non-Oman transaction country → verify before counting as home spend.
        // ACC-13: a partial-fraction amount (padded to the currency scale) is likewise routed to review.
        let foreign = currency.code != Currency.omr.code
            || (country.map { !$0.lowercased().contains("oman") } ?? false)
        return (foreign || amountResult.fractionWasPadded) ? Self.demotedToReview(result) : result
    }

    /// Arabic own-account internal transfer, with both source and destination account references.
    /// Money leaves the source account, so it is stored as a **debit** keyed to the source account; the
    /// destination account is not separately modelled. There is no balance figure. Distinguished by the
    /// "وإيداعه في حسابك" (and-deposited-into-your-account) phrase that the card debit never carries.
    private func extractArabicInternalTransfer(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // MA-12: detect the matched currency token (mirrors `extractArabicDebitAlert`) instead of
        // hardcoding OMR — an internal transfer stated in a foreign currency must not be parsed at
        // OMR's 3-decimal scale (a mis-scale) nor silently trusted as home-currency spend.
        let text = TemplateRegex.normalize(rawMessage)
        let detectedCurrency = HeuristicParser.currency(in: text, alreadyNormalized: true)
        let isForeign = detectedCurrency.code != Currency.omr.code

        guard TemplateRegex.contains(text, pattern: #"وإيداعه في حسابك"#, alreadyNormalized: true),
              let amountResult = TemplateRegex.moneyReportingPadding(
                in: text,
                pattern: #"تم خصم\s+(?:\#(Self.currencyToken)\s+)?\#(TemplateRegex.amountBody)"#,
                currency: detectedCurrency,
                alreadyNormalized: true)
        else { return nil }
        let amount = amountResult.money

        // Source account (the one debited) → last 4 digits.
        let fromAccount = TemplateRegex.firstGroup(in: text, pattern: #"من حسابك\s+[\dXx\*]*(\d{4})"#, alreadyNormalized: true)
        let date = TemplateRegex.date(in: rawMessage,
                                      pattern: #"في\s+(\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2})"#,
                                      formats: ["yyyy/MM/dd HH:mm:ss"])
        let result = ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: source,
            amount: required(amount),
            direction: required(TransactionDirection.debit),
            date: required(date),
            accountRef: optional(fromAccount)
        )
        // ACC-13/MA-12: a partial-fraction amount (`OMR 10.5` → padded to 10.500), or a foreign
        // currency, is routed to review rather than trusted/mis-scaled.
        return (isForeign || amountResult.fractionWasPadded) ? Self.demotedToReview(result) : result
    }

    /// ACC-11: the OMR spellings Bank Muscat uses, plus the foreign ISO codes/symbols a real alert can
    /// carry (overseas card use). Non-capturing so group 1 stays the amount; the concrete currency is
    /// resolved by `HeuristicParser.currency(in:)`.
    static let currencyToken = TemplateRegex.currencyOrSymbol

    /// Copy of `result` with the three required fields demoted to review (low-band) confidence, values
    /// preserved — used when a foreign currency is detected so attribution is never silently trusted.
    ///
    /// Score must land at/under `Confidence.reviewCeiling` (0.49), not the old `.medium` (0.5): `.medium`
    /// is stored-but-quiet and never reaches the review queue (`ReviewQueueView`'s
    /// `maxConfidenceLevel: .low`) — see `docs/Reviews/2026-07-27-medium-band-audit.md`. `0.45` matches
    /// `BankTemplate.reviewRequiredConfidence`, the shared ACC-11/ACC-13 review score. Also used by
    /// DhofarTemplate, MeethaqTemplate, OmanNetBillTemplate, SoharInternationalTemplate, and
    /// ThawaniTemplate, all of which call this shared helper directly rather than duplicating it.
    static func demotedToReview(_ result: ParseResult) -> ParseResult {
        let reviewConfidence = Confidence(level: .low, score: 0.45)
        return result.replacingRequiredFields(
            amount:    ParsedField(value: result.amount.value,    confidence: reviewConfidence),
            direction: ParsedField(value: result.direction.value, confidence: reviewConfidence),
            date:      ParsedField(value: result.date.value,      confidence: reviewConfidence)
        )
    }
}
