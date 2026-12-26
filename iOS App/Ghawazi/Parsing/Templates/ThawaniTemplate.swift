// Regex template for Thawani / ThawaniPay card alerts.
import Foundation

/// Thawani deterministic SMS template (v0.13.8).
///
/// Thawani is a Muscat payment app (its card is "موجب" / Mojab), **not** one of the 6 frozen launch
/// Distinguishes switch and direct card purchases from decline notices.
/// Accepts both "used at" and "used successfully for" amount prefixes and
/// both "available balance" variants.
public struct ThawaniTemplate: BankTemplate {

    public let bankId = "thawani"
    public let displayName = "Thawani"
    public let senderIds = ["Thawani", "ثواني"]

    public init() {}

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // A declined attempt ("تم رفض … رصيدك غير كاف") moved no money — suppress it, carrying the
        // `.declined` signal, so it never becomes a phantom debit. Checked first so the purchase
        // wording embedded in a decline can't be booked as a real purchase.
        if HeuristicParser.isDeclined(in: rawMessage) {
            // Only claim it as ours if it is a Mojab/Thawani card message (avoid claiming a stray decline).
            if TemplateRegex.contains(rawMessage, pattern: #"(?:بطاقة موجب|Mojab Card|موجب|Thawani)"#) {
                return declinedResult(rawMessage: rawMessage, senderId: senderId, source: source)
            }
            return nil
        }

        // PERF-112: normalize the message ONCE here and thread `alreadyNormalized: true` into every
        // downstream helper that supports it (currency, amount, account, merchant, balance), instead of
        // each call re-folding `rawMessage`. `normalize` is idempotent (PERF-09), so captures are
        // byte-identical — only cheaper. `ParseResult.rawMessage` still stores the original raw text.
        let normalized = TemplateRegex.normalize(rawMessage)

        // PERF-117: the two purchase shapes are mutually exclusive single-language wordings (Arabic uses
        // "بطاقة موجب"/"موجب", English uses "Mojab Card"). Decide once with a single discriminator
        // `contains` so each field runs only its matching pattern, rather than firing both AR+EN variants
        // (8 `firstMatch` calls) before any can match. For the coherent single-language corpus this is
        // identical to the old AR-first chain — an Arabic message hits the AR branch, an English message
        // the EN branch — preserving the AR-first precedence the chains encoded.
        let isArabicShape = TemplateRegex.contains(normalized, pattern: #"موجب"#, alreadyNormalized: true)

        // Both purchase shapes are card debits. The currency token can be OMR or a foreign ISO code
        // (an overseas purchase), so detect it rather than forcing OMR (ACC-11 parity).
        let currency = HeuristicParser.currency(in: normalized, alreadyNormalized: true)

        // Amount follows the purchase prefix in either card alert format.
        let amountPattern = isArabicShape
            ? #"لدفع مبلغ\s+\#(TemplateRegex.amountBody)"#
            : #"used successfully for\s+\#(TemplateRegex.amountBody)"#
        guard let amountResult = TemplateRegex.moneyReportingPadding(in: normalized, pattern: amountPattern,
                                                                     currency: currency, alreadyNormalized: true) else {
            return nil // not a Thawani purchase shape we recognise (e.g. OTP, promo)
        }
        let amount = amountResult.money

        let accountRef = TemplateRegex.firstGroup(
            in: normalized,
            pattern: isArabicShape
                ? #"بطاقة موجب[^0-9]*رقم\s+[\dXx\*]*(\d{4})"#
                : #"Mojab Card\s+[\dXx\*]*(\d{4})"#,
            alreadyNormalized: true)

        // Merchant — Arabic "إلى MERCHANT بتاريخ" or English "at MERCHANT on". P-10: terminate on
        // `on\s+\d` (the date-introducing "on"), not a bare `on\b`, so a merchant containing "ON" as a
        // word ("ADD ON STORE") is not truncated (PARSE-16 parity).
        let merchant = TemplateRegex.firstGroup(
            in: normalized,
            pattern: isArabicShape ? #"إلى\s+(.+?)\s+بتاريخ"# : #"\bat\s+(.+?)\s+on\s+\d"#,
            alreadyNormalized: true)

        // Date — both shapes use dd/MM/yyyy (the Arabic one after "بتاريخ", the English after "on").
        // PERF-112: the `date(in:pattern:formats:)` helper has no `alreadyNormalized:` overload, so it
        // re-normalizes internally — left on `normalized` (still idempotent, same Date); not deferred,
        // just the one call this template can't yet thread without a missing Core overload.
        let date = TemplateRegex.date(
            in: normalized,
            pattern: isArabicShape ? #"بتاريخ\s+(\d{2}/\d{2}/\d{4})"# : #"\bon\s+(\d{2}/\d{2}/\d{4})"#,
            formats: ["dd/MM/yyyy"])

        // Balance follows the available balance label near the end of the alert.
        let balance = TemplateRegex.money(
            in: normalized,
            pattern: isArabicShape
                ? #"الرصيد المتاح لديك هو\s+\#(TemplateRegex.amountBody)"#
                : #"available balance is\s+\#(TemplateRegex.amountBody)"#,
            currency: currency, alreadyNormalized: true)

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
        // A foreign-currency purchase differs from the home currency — verify it before counting as
        // home-currency spend (ACC-11 parity with the bank templates). ACC-13: a partial-fraction amount
        // (`25.9 OMR` → padded to 25.900) is likewise routed to review rather than trusted.
        let needsReview = currency.code != Currency.omr.code || amountResult.fractionWasPadded
        return needsReview ? BankMuscatTemplate.demotedToReview(result) : result
    }
}
