// NF-020: deterministic template for the Oman utility / government bill-payment SMS family.
import Foundation

/// OmanNet / مدفوعات bill-payment SMS template (NF-020).
///
/// Oman has a distinct, frequently-seen SMS *family* that the launch bank templates do **not** cover:
/// utility and government **bill-payment confirmations** — paid water, electricity, the ROP traffic
/// fine, Diwan / OIFC dues, and the OmanNet («مدفوعات») aggregator that fronts them. These are real
/// money movements (an outgoing debit) but are worded as a *bill paid* rather than a *card used*, so
/// they previously fell through every bank template to the generic heuristic and lost their structure.
///
/// This template recognizes that family deterministically (Arabic + English) and produces a categorized
/// **debit** carrying the biller, reference / bill number, date and (when stated) the remaining balance.
///
/// ### Why it cannot collide with the shared card-processor extractor
/// Bank Muscat / Meethaq emit a byte-identical card alert (`Card of a/c … used for … Avl Bal …`) handled
/// by `extractOmanCardProcessorAlert`. This template **never** claims that shape: it requires an explicit
/// *bill-payment* marker (`bill paid` / `payment of` / «تم دفع» / «فاتورة» / «سداد» / «مدفوعات») **and**
/// hard-excludes the card-processor framing (`Card of a/c` / `used for` / `Avl Bal`). So a card purchase
/// stays with the card-processor extractor and only a genuine bill confirmation lands here — preserving
/// deterministic-first routing and the "shared extractor owns its shape" boundary the note calls out.
///
/// Recognised shapes (representative, redacted):
///   - EN utility:  `OmanNet: Bill paid OMR 12.500 to Electricity (EDC) ref 880012345 on 16/06/2026. Bal OMR 40.000`
///   - EN ROP fine: `ROP: Payment of OMR 50.000 for traffic fine 7788123 received on 16/06/2026.`
///   - AR water:    `مدفوعات: تم دفع فاتورة المياه بمبلغ 9.250 ر.ع للمرجع 5567 بتاريخ 16/06/2026. الرصيد 31.000 ر.ع`
public struct OmanNetBillTemplate: BankTemplate {

    public let bankId = "omannet-bill"
    public let displayName = "OmanNet / مدفوعات"

    // Sender-routed (deterministic): the aggregator and the government / utility billers that issue these
    // confirmations. Email From-domains are included so a forwarded bill email routes authoritatively
    // (NF-023) — full-address / domain entries are matched exactly by `SenderResolver`, never as a substring.
    public let senderIds = [
        "OmanNet", "Oman Net", "مدفوعات", "Madfooat",
        "ROP", "شرطة عمان", "شرطة عمان السلطانية",
        "Diwan", "الديوان", "OIFC",
        "EDC", "Mazoon", "Majan", "Nama", "نماء",  // electricity distribution / Nama group
        "Diam", "هيئة المياه", "الهيئة العامة للمياه",  // water (Diam / OWWSC)
        "billing@omannet.om", "noreply@rop.gov.om"
    ]

    public init() {}

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // PERF parity: normalize once and reuse the precomputed full range across every pattern below.
        let text  = TemplateRegex.normalize(rawMessage)
        let range = TemplateRegex.fullRange(of: text)

        // --- Collision guard (NF-020 note) -----------------------------------------------------------
        // Never claim the shared card-processor shape — that belongs to `extractOmanCardProcessorAlert`.
        // A bill confirmation does not use this framing; if we see it, defer (return nil) so the card
        // extractor owns the message.
        if TemplateRegex.contains(text, pattern: #"Card of a/c"#, alreadyNormalized: true)
            || TemplateRegex.contains(text, pattern: #"\bused for\b"#, alreadyNormalized: true)
            || TemplateRegex.contains(text, pattern: #"\bAvl Bal\b"#, alreadyNormalized: true) {
            return nil
        }

        // A declined / failed bill attempt moved no money — suppress it (carry `.declined`) so it never
        // becomes a phantom debit, but only claim it as ours if it actually reads as a bill payment.
        if HeuristicParser.isDeclined(in: rawMessage) {
            return Self.looksLikeBillPayment(text) ? declinedResult(rawMessage: rawMessage, senderId: senderId, source: source) : nil
        }

        // --- Bill-payment gate -----------------------------------------------------------------------
        // Require an explicit bill-payment marker. Without one this is not our family (OTP, promo, a
        // balance-only notice) → return nil and let another template / the heuristic try.
        guard Self.looksLikeBillPayment(text) else { return nil }

        // Currency can be OMR or, rarely, a foreign code on a cross-border service charge.
        let currency = HeuristicParser.currency(in: text, alreadyNormalized: true)

        // Amount — the figure adjacent to a payment verb. Anchored to the payment wording so a trailing
        // balance figure is never mistaken for the paid amount. MA-06: report padding (ACC-13 parity) so
        // a 1-2 digit fraction is demoted to review instead of trusted at high confidence.
        guard let amountResult = TemplateRegex.moneyReportingPadding(
            in: text,
            patterns: [
                // EN: "Bill paid OMR 12.500" / "Payment of OMR 50.000" / "paid OMR 9.250"
                #"(?:bill\s+paid|payment\s+of|paid|amount)\s+(?:\#(Self.anyCurrencyToken)\s+)?\#(TemplateRegex.amountBody)"#,
                // AR: "تم دفع … بمبلغ 9.250" / "سداد … 9.250" / "دفع فاتورة … 9.250 ر.ع"
                #"(?:بمبلغ|دفع|سداد)\s+(?:\#(Self.anyCurrencyToken)\s+)?\#(TemplateRegex.amountBody)"#
            ],
            currency: currency,
            alreadyNormalized: true
        ) else {
            return nil // recognized as a bill family message but no amount we trust → not bookable here
        }
        let amount = amountResult.money

        // Biller / merchant — what the payment was *to* / *for*. EN "to <Biller>" / "for <thing>",
        // AR "فاتورة <X>" / "لـ <Biller>". Kept short and terminated before the ref/date clause.
        let merchant = TemplateRegex.firstGroup(in: text, range: range, pattern:
            #"(?:\bto\b|\bfor\b|فاتورة|لصالح|لـ)\s+(.+?)\s*(?:\bref\b|\bon\b|\breceived\b|للمرجع|المرجع|بتاريخ|\.|\d{2}/\d{2}/\d{4})"#)
            ?? Self.billerHint(for: text)

        // Reference / bill / fine number — biller-side identifier, not a card PAN. Captured as-is
        // (digits, sometimes alphanumeric); not last-4-masked because it is a public bill reference.
        let reference = TemplateRegex.firstGroup(in: text, patterns: [
            #"(?:\bref\b\.?|reference|fine|invoice|bill\s*no\.?)\s*[:#]?\s*([A-Za-z0-9]{3,})"#,
            #"(?:للمرجع|المرجع|رقم\s+الفاتورة|رقم\s+المخالفة)\s*[:#]?\s*([A-Za-z0-9]{3,})"#
        ], alreadyNormalized: true)

        // Date — dd/MM/yyyy (with or without a time), anchored to the payment/received wording. P-06:
        // the old second pattern was an anchor-less bare-date fallback (`(\d{2}/\d{2}/\d{4}...)` with no
        // "on"/"بتاريخ"/"received on" lead-in) — for a message that also states an unrelated date (e.g. a
        // due date elsewhere in the same text), it could capture that figure as the transaction's own
        // date instead of leaving it absent. Deleted: an unanchored date is no longer trusted; a message
        // without an anchored date phrase now goes dateless (→ receipt-time stamped + review), which is
        // safer than a wrong booked date.
        let date = TemplateRegex.date(in: text, patterns: [
            #"(?:\bon\b|بتاريخ|received\s+on)\s+(\d{2}/\d{2}/\d{4}(?:\s+\d{2}:\d{2}(?::\d{2})?)?)"#
        ], formats: ["dd/MM/yyyy HH:mm:ss", "dd/MM/yyyy HH:mm", "dd/MM/yyyy"])

        // Remaining balance, when the confirmation states one ("Bal OMR 40.000" / "الرصيد 31.000 ر.ع").
        // Balance tokens are word-bounded (`\bBal\b` / `\bAvl\b`) so a stray substring can't anchor the
        // capture, and a same-value guard below drops a "balance" that is really the paid amount echoed
        // back (a bill family with no explicit balance must not re-book the amount as the remaining balance).
        let balance = TemplateRegex.money(in: text, patterns: [
            #"(?:\bBal\b|\bBalance\b|\bAvl\b\.?)\s+(?:\#(Self.anyCurrencyToken)\s+)?\#(TemplateRegex.amountBody)"#,
            #"(?:الرصيد|رصيدك)\s+(?:\#(Self.anyCurrencyToken)\s+)?\#(TemplateRegex.amountBody)"#
        ], currency: currency, alreadyNormalized: true)
        // Guard: never let the paid amount masquerade as the remaining balance for this family.
        let safeBalance = (balance == amount) ? nil : balance

        let result = ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: senderId == nil ? nil : bankId,   // attribution follows the sender, not the text
            importSource: source,
            amount: required(amount),
            direction: required(TransactionDirection.debit),
            date: required(date),
            merchant: optional(merchant),
            accountRef: optional(reference),
            balance: optional(safeBalance)
        )

        // A foreign-currency bill charge differs from home-currency spend — demote it to review (ACC-11
        // parity with the bank/Thawani templates) rather than trusting a possibly mis-scaled amount.
        // MA-06: likewise for a partial-fraction amount (padded to the currency scale).
        let needsReview = currency.code != Currency.omr.code || amountResult.fractionWasPadded
        return needsReview ? BankMuscatTemplate.demotedToReview(result) : result
    }

    // MARK: - Bill-payment family recognition

    /// P-06: **perfective / completed** bill-payment wording only. The old marker set included bare
    /// nouns ("فاتورة" = bill, "مخالفة" = fine, bare "سداد") that a *reminder* ("يرجى سداد بمبلغ 50.000
    /// قبل تاريخ الاستحقاق" = "please pay 50.000 before the due date") carries just as readily as a
    /// completed payment confirmation — so a reminder was booked as a completed debit. Requires an
    /// explicit completed-payment verb/phrase (paid / received / تم دفع / تم سداد), not a bare noun.
    static let billPaymentMarker = #"(?:bill\s+paid|paid\s+bill|payment\s+of|has\s+been\s+paid|received|تم\s+دفع|تم\s+سداد|تم\s+الدفع|تم\s+السداد)"#

    /// P-06: prospective/reminder markers — a bill *due* / reminder message, never a completed payment.
    /// Hard-excluded even when a payment word also appears (a reminder often echoes "pay"/"سداد" in the
    /// imperative alongside the due-date framing).
    static let billReminderMarker = #"(?:يرجى|قبل\s+تاريخ|تاريخ\s+الاستحقاق|due\s+date|pay\s+before|last\s+date|please\s+pay|is\s+due\b|reminder|تذكير)"#

    /// True when the (normalized) text reads as a **completed** bill-payment confirmation from this
    /// family — a perfective payment marker present, and no prospective/reminder marker (P-06).
    static func looksLikeBillPayment(_ normalizedText: String) -> Bool {
        TemplateRegex.contains(normalizedText, pattern: billPaymentMarker, alreadyNormalized: true)
            && !TemplateRegex.contains(normalizedText, pattern: billReminderMarker, alreadyNormalized: true)
    }

    // MARK: - Deterministic category hint (NF-020 "categorized debit")

    /// The bill domains this family covers. A deterministic hint derived from the biller wording — it is
    /// **not** an AI guess and **not** a category UUID (templates can't reach the category store; mapping
    /// a hint → the user's category id is wired where the store is available, see `hubNeeds`). The
    /// `categoryKey` is a stable slug a categorizer / seeding step can map to a real category.
    public enum BillCategory: String, Hashable, Sendable, CaseIterable {
        case electricity
        case water
        case trafficFine
        case government
        case telecom
        case utilityOther

        /// Stable category slug for downstream mapping (no localized text here).
        public var categoryKey: String {
            switch self {
            case .electricity:  return "bills.electricity"
            case .water:        return "bills.water"
            case .trafficFine:  return "bills.trafficFine"
            case .government:   return "bills.government"
            case .telecom:      return "bills.telecom"
            case .utilityOther: return "bills.utility"
            }
        }
    }

    /// Deterministically classify a bill-payment message into a `BillCategory` from its wording. Returns
    /// `nil` when the domain isn't clear (the debit is still produced — only the category hint is absent).
    /// Order matters: more specific markers (traffic fine) are checked before the generic ones.
    public func billCategory(in rawMessage: String) -> BillCategory? {
        let text = TemplateRegex.normalize(rawMessage)
        func has(_ pattern: String) -> Bool { TemplateRegex.contains(text, pattern: pattern, alreadyNormalized: true) }

        if has(#"(?:traffic\s+fine|\bROP\b|fine\b|مخالفة|شرطة\s+عمان)"#)              { return .trafficFine }
        if has(#"(?:electricity|\bEDC\b|Mazoon|Majan|Nama|كهرباء|نماء)"#)             { return .electricity }
        if has(#"(?:\bwater\b|Diam|OWWSC|مياه|المياه)"#)                              { return .water }
        if has(#"(?:Diwan|الديوان|OIFC|government|govt|حكوم)"#)                       { return .government }
        if has(#"(?:Omantel|Ooredoo|telecom|اتصالات|عمانتل|أوريدو)"#)                  { return .telecom }
        if Self.looksLikeBillPayment(text)                                            { return .utilityOther }
        return nil
    }

    /// A short, deterministic biller label derived from the sender / wording, used as the merchant when
    /// the message body doesn't spell one out (e.g. a terse `Payment of OMR 50.000 received`). Returns a
    /// stable English label so the row isn't blank; not localized (a display layer can localize the key).
    static func billerHint(for normalizedText: String) -> String? {
        func has(_ pattern: String) -> Bool { TemplateRegex.contains(normalizedText, pattern: pattern, alreadyNormalized: true) }
        if has(#"(?:traffic\s+fine|\bROP\b|مخالفة|شرطة\s+عمان)"#)        { return "Traffic Fine (ROP)" }
        if has(#"(?:electricity|\bEDC\b|Mazoon|Majan|Nama|كهرباء|نماء)"#) { return "Electricity" }
        if has(#"(?:\bwater\b|Diam|مياه|المياه)"#)                       { return "Water" }
        if has(#"(?:Diwan|الديوان|OIFC|حكوم)"#)                          { return "Government Service" }
        return nil
    }
}
