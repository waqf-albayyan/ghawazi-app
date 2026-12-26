// Regex template for Bank Nizwa SMS formats.
import Foundation

/// Bank Nizwa deterministic SMS template.
///
/// Covers purchase, credit, balance and Arabic debit message formats.
///
/// Recognised shapes (synthetic) — `spent/received` direction verbs, masked `card *NNNN`, and a
/// dotted `dd.MM.yyyy` date:
///   - debit:   `Bank Nizwa: OMR 15.000 spent via card *3456 at MERCHANT on dd.MM.yyyy HH:mm. Avail bal OMR …`
///   - credit:  `Bank Nizwa: OMR 500.000 received in card *3456 from SOURCE on dd.MM.yyyy HH:mm. Avail bal OMR …`
///   - balance: `Bank Nizwa: Card *3456 balance OMR 220.500 on dd.MM.yyyy HH:mm`
public struct BankNizwaTemplate: BankTemplate {

    public let bankId = "bank-nizwa"
    public let displayName = "Bank Nizwa"
    // P-15: "نزوى  - بطاقة مال" ("Nizwa - Mal Card") is the real fixture sender for the English debit
    // alert family — its normalized key ("نزوىبطاقةمال", non-alphanumerics stripped) doesn't match plain
    // "نزوى", so without this alias the sender fell through to unknown-sender content routing instead
    // of this template's authoritative sender-routed path.
    public let senderIds = ["BankNizwa", "Bank Nizwa", "Nizwa", "نزوى", "بنك نزوى", "نزوى  - بطاقة مال"]

    public init() {}

    private static let currency = Currency.omr

    // PERF-114: hoist the Muscat calendar so `parseYearlessDate` doesn't allocate a `Calendar` +
    // `TimeZone(identifier:)` on every call (it can run twice per Nizwa alert). The calendar is read-only
    // here (`.component`/`.date(byAdding:)`), so a shared instance yields identical results.
    private static let muscatCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .gmt
        return calendar
    }()

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // Real formats (v0.0.3 / v0.13.8), tried before the synthetic scaffold so production wins.
        if let arabic = extractArabicDebitAlert(rawMessage: rawMessage, senderId: senderId, source: source) {
            return arabic
        }
        // PERF-119: strip the trailing promo/URL footer ONCE and share it across the Arabic-credit and
        // English-alert paths (each previously ran the 2-pass strip itself). Identical input to both.
        let stripped = TemplateRegex.stripTrailingNoise(rawMessage)
        if let arabicCredit = extractArabicCredit(rawMessage: rawMessage, stripped: stripped, senderId: senderId, source: source) {
            return arabicCredit
        }
        if let english = extractEnglishAlert(rawMessage: rawMessage, stripped: stripped, senderId: senderId, source: source) {
            return english
        }

        // PERF-09: normalize ONCE for the whole generic path and reuse a precomputed full NSRange across
        // every `firstGroup`/`money`/`contains` call (`range:`/`alreadyNormalized:` overloads), instead of
        // each helper re-folding + re-walking the UTF-16 view. `normalize` is idempotent so values are
        // identical. (The multi-format `date(in:pattern:formats:)` has no already-normalized overload; it
        // receives the normalized string and re-normalizes it idempotently — same result.)
        let normalized = TemplateRegex.normalize(rawMessage)
        let range = TemplateRegex.fullRange(of: normalized)

        let accountRef = TemplateRegex.firstGroup(in: normalized, range: range, pattern: #"card\s+\*?(\d{3,4})"#)
        // ACC-03: tolerate SMS drift across HH:mm / HH:mm:ss / 12-hour, and (D4) accept "/" and "-"
        // separators alongside the documented ".", instead of one rigid format that nils a good parse.
        let dateValue  = TemplateRegex.date(in: normalized,
                                            pattern: #"on\s+(\d{2}[./-]\d{2}[./-]\d{4}\s+\d{2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?)"#,
                                            formats: ["dd.MM.yyyy HH:mm", "dd.MM.yyyy HH:mm:ss",
                                                      "dd/MM/yyyy HH:mm", "dd/MM/yyyy HH:mm:ss",
                                                      "dd-MM-yyyy HH:mm", "dd-MM-yyyy HH:mm:ss",
                                                      "dd.MM.yyyy hh:mm a", "dd/MM/yyyy hh:mm a", "dd-MM-yyyy hh:mm a"])

        // "spent" = debit, "received" = credit. Presence of either marks a transaction.
        if let keyword = TemplateRegex.firstGroup(in: normalized, range: range, pattern: #"\b(spent|received)\b"#) {
            let direction: TransactionDirection = keyword.lowercased() == "received" ? .credit : .debit

            // Amount precedes the verb ("OMR 15.000 spent"), not the trailing "Avail bal" figure.
            guard let amount = TemplateRegex.money(
                in: normalized,
                pattern: #"OMR\s+([\d,]+\.\d{3})\s+(?:spent|received)"#,
                currency: Self.currency,
                alreadyNormalized: true
            ) else {
                return nil // direction present but no amount we understand → decline
            }

            let balance  = TemplateRegex.money(in: normalized,
                                               pattern: #"Avail bal\s+OMR\s+([\d,]+\.\d{3})"#,
                                               currency: Self.currency,
                                               alreadyNormalized: true)
            let merchant = TemplateRegex.firstGroup(
                in: normalized, range: range,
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
        // Anchored to Nizwa's own "card *NNNN balance OMR" lead-in so a bare `balance OMR` substring
        // (shared with other banks' notices) can't be mis-claimed under sender-less content routing.
        if let balance = TemplateRegex.money(in: normalized,
                                             pattern: #"card\s+\*?\d{3,4}\s+balance\s+OMR\s+([\d,]+\.\d{3})"#,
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

        return nil // not a Bank Nizwa shape we recognise (e.g. OTP, promo)
    }

    /// Arabic debit. The token (`ر.ع`) precedes the amount. The timestamp omits the year (day-month +
    /// time → assume the current year), and the balance follows "الرصيد المتوفر هو". That balance
    /// label and the `ر.ع` token distinguish it from Bank Muscat's Arabic alert ("رصيدك الحالي" / "OMR").
    private func extractArabicDebitAlert(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        guard TemplateRegex.contains(rawMessage, pattern: #"الرصيد المتوفر"#),
              let amountResult = TemplateRegex.moneyReportingPadding(
                in: rawMessage,
                pattern: #"تم خصم\s+\#(TemplateRegex.omr)\s+\#(TemplateRegex.amountBody)"#,
                currency: .omr)
        else { return nil }
        let amount = amountResult.money

        // ACC-04: capture the account reference from the "حسابك رقم …NNNN" group (last 4 digits),
        // matching the Bank Muscat Arabic extractor. Without it, AccountMapper.key falls back to the
        // bank alone and every Nizwa Arabic transaction collapses onto a single account.
        let accountRef = TemplateRegex.firstGroup(in: rawMessage, pattern: #"حسابك رقم\s+[\dXx\*]*(\d{4})"#)

        // ACC-12: `رقم` is the Arabic word for "number" (the account-number label), NOT a merchant
        // lead-in, so the old `رقم\s+(.+?)\s+في` captured the masked account number as the merchant.
        // Anchor the merchant on a real POS cue (`لدى`) when present, else on the segment that sits
        // between the masked account number and the `في <date>` tail.
        // bug-51: the masked-account run is optional (`*` not `+`) — the template's own
        // "حسابك رقم OmanOil App" sample has a non-numeric token right after رقم, which a required
        // masked run would skip, dropping the merchant. With `*` the segment between رقم and the
        // `في <date>` tail is still captured whether or not a masked account precedes it.
        let merchant = TemplateRegex.firstGroup(in: rawMessage, pattern: #"لدى\s+(.+?)\s+في\b"#)
            ?? TemplateRegex.firstGroup(in: rawMessage, pattern: #"حسابك رقم\s+[\dXx\*]*\s*(.+?)\s+في\b"#)
        // Balance: tolerate the currency token appearing before OR after the figure (it is "ر.ع" after,
        // here, but the debit line writes it before — mirror that tolerance).
        let balance  = TemplateRegex.money(
            in: rawMessage,
            pattern: #"الرصيد المتوفر هو\s+(?:\#(TemplateRegex.omr)\s+)?\#(TemplateRegex.amountBody)"#,
            currency: .omr)

        let date = Self.parseYearlessDate(in: rawMessage)

        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: source,
            // ACC-13: a partial-fraction amount (`ر.ع 7.0` → padded to 7.000) is routed to review.
            amount: amountField(amount, fractionWasPadded: amountResult.fractionWasPadded),
            direction: required(TransactionDirection.debit),
            date: required(date),
            merchant: optional(merchant),
            accountRef: optional(accountRef),
            balance: optional(balance)
        )
    }

    /// ACC-13: build the required `amount` field, demoting it to review confidence when the captured
    /// amount carried a **partial** fraction that `Money` right-padded to the OMR scale (`7.0` → 7.000),
    /// so a possibly-truncated value is verified rather than stored at high confidence. Otherwise the
    /// normal high required-field confidence stands (same as `required`).
    private func amountField(_ amount: Money, fractionWasPadded: Bool) -> ParsedField<Money> {
        ParsedField(value: amount,
                    confidence: fractionWasPadded ? Self.reviewRequiredConfidence : Self.requiredFieldConfidence)
    }

    /// Parse Bank Nizwa's **year-less** Arabic timestamp. Day-month and time
    /// are captured in **one anchored match** so the time can't be hijacked by an earlier colon token,
    /// then the Muscat year is injected (the SMS omits it). Guard: a December alert processed in January
    /// (or vice-versa) is closer to a neighbouring year, so pick the year among {current−1, current,
    /// current+1} that puts the timestamp nearest to `now` — rather than a one-sided 24h future threshold
    /// that would wrongly roll a slightly-late forward back a full year (PARSE-15).
    private static func parseYearlessDate(in rawMessage: String, now: Date = Date()) -> Date? {
        // The day-month and time follow Arabic "في" or English "on". Capture only HH:mm[:ss]
        // so trailing terminal noise stays outside the time value.
        guard let parts = TemplateRegex.groups(
            in: rawMessage,
            pattern: #"(?:\bفي|\bon)\s+(\d{1,2}-[A-Za-z]{3})\s*,?\s*(\d{1,2}:\d{2}(?::\d{2})?)"#
        ), parts.count == 2 else { return nil }

        let currentYear = muscatCalendar.component(.year, from: now)

        // Try the current year and its two neighbours; keep whichever parses closest to `now` in absolute
        // time. Ties (unlikely) resolve to the earlier candidate, which keeps the current-year default when
        // the timestamp is already near `now`.
        var best: Date?
        var bestDistance = TimeInterval.greatestFiniteMagnitude
        for year in [currentYear - 1, currentYear, currentYear + 1] {
            guard let candidate = TemplateRegex.parseDate(
                "\(parts[0])-\(year) \(parts[1])",
                formats: ["dd-MMM-yyyy HH:mm:ss", "dd-MMM-yyyy HH:mm"]
            ) else { continue }
            let distance = abs(candidate.timeIntervalSince(now))
            if distance < bestDistance {
                bestDistance = distance
                best = candidate
            }
        }
        return best
    }

    // MARK: - Arabic credit family (v0.13.8)

    /// Bank Nizwa's **Arabic credit/deposit** family — transfer-in with a counterparty name, internal /
    /// CDM / local transfers (carrying a reference number), and salary. In this bank's format these
    /// alerts carry an amount and the "الرصيد المتوفر" balance label but commonly **no date/time**, so
    /// `date` is left absent — `IngestionService` then stamps the receipt time and routes the deposit to
    /// review (v0.13.8). The trailing app-download footer is stripped first so it can't be captured as a
    /// counterparty/merchant.
    private func extractArabicCredit(rawMessage: String, stripped: String, senderId: String?, source: ImportSource) -> ParseResult? {
        let raw = stripped // PERF-119: footer stripped once in `extract`, shared across sub-extractors.
        // Gate on an Arabic deposit verb + Nizwa's own "الرصيد المتوفر" balance label (distinguishes it
        // from other banks' Arabic credits, e.g. Meethaq's "رصيدك الحالي").
        guard TemplateRegex.contains(raw, pattern: #"تم\s+(?:ال)?[إا]يداع"#),
              TemplateRegex.contains(raw, pattern: #"الرصيد المتوفر"#),
              let amountResult = arabicDepositAmount(in: raw)
        else { return nil }
        let amount = amountResult.money

        // Account: the masked "حساب رقم …NNNN" run → last 4 digits (mirrors the Arabic debit extractor).
        let accountRef = Self.lastFourMaskedDigits(
            TemplateRegex.firstGroup(in: raw, patterns: [
                #"حساب(?:ك)? رقم\s+([\d#Xx\*\s]{4,}?)(?:\s+(?:من|عن طريق)|\.)"#,
                #"حساب(?:ك)? رقم\s+([\d#Xx\*\s]{4,})"#
            ]))

        // Counterparty: a **Latin** name after "من" ("من SAMPLE PAYER NAME …"); the Arabic sources
        // ("من جهاز الصرف الآلي", "عن طريق التحويل الداخلي") are not people, so a Latin-anchored capture
        // skips them. Falls back to the reference number when there's no name, so the row isn't blank.
        let counterparty = TemplateRegex.firstGroup(in: raw, pattern: #"من\s+([A-Z][A-Za-z'’\-]+(?:\s+[A-Z][A-Za-z'’\-]+)*)"#)
        let reference = TemplateRegex.firstGroup(in: raw, pattern: #"الرقم المرجعي(?:\s+هو)?\s*\.?\s*([A-Za-z0-9]{4,})"#)

        let balance = TemplateRegex.money(
            in: raw,
            pattern: #"الرصيد المتوفر هو\s+(?:\#(TemplateRegex.omr)\s+)?\#(TemplateRegex.amountBody)"#,
            currency: .omr)

        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: source,
            // ACC-13: demote the amount to review when a partial fraction was padded to the OMR scale.
            amount: amountField(amount, fractionWasPadded: amountResult.fractionWasPadded),
            direction: required(TransactionDirection.credit),
            date: required(Date?.none),          // dateless → ingestion stamps receipt time + review
            merchant: optional(counterparty ?? reference),
            accountRef: optional(accountRef),
            balance: optional(balance)
        )
    }

    // MARK: - English family (v0.13.8)

    /// Bank Nizwa's **English** real alerts: a card/account debit ("OMR … has been debited from your ACC
    /// at … on 19-JUN , …"), a salary credit ("Monthly Salary of OMR… credited in to your A/C …"), a
    /// mobile payment ("mobile payment for … was accepted for OMR …"), and a reference-only credit
    /// ("A payment with reference … was credited"). Each is anchored on its own wording; the salary,
    /// mobile-payment, and reference shapes carry no date (→ receipt time + review).
    private func extractEnglishAlert(rawMessage: String, stripped: String, senderId: String?, source: ImportSource) -> ParseResult? {
        let raw = stripped // PERF-119: footer stripped once in `extract`, shared across sub-extractors.

        // 1) Account/card debit with a yearless "on DD-MON , HH:mm:ss" date + "Available Balance is OMR".
        if TemplateRegex.contains(raw, pattern: #"has been debited from your ACC"#),
           let amountResult = TemplateRegex.moneyReportingPadding(in: raw,
                pattern: #"\#(TemplateRegex.omr)\s+\#(TemplateRegex.amountBody)\s+has been debited"#, currency: .omr) {
            // PARSE-16: terminate on the date-introducing " on <digit>", not the first bare "on",
            // so a merchant containing "ON" as a word ("ADD ON STORE") is not truncated.
            let merchant = TemplateRegex.firstGroup(in: raw, pattern: #"\bat\s+(.+?)\s+on\s+\d"#)
            let balance  = TemplateRegex.money(in: raw, pattern: #"Available Balance is\s+\#(TemplateRegex.omr)\s+\#(TemplateRegex.amountBody)"#, currency: .omr)
            return ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: amountField(amountResult.money, fractionWasPadded: amountResult.fractionWasPadded),  // ACC-13
                direction: required(TransactionDirection.debit),
                date: required(Self.parseYearlessDate(in: raw)),
                merchant: optional(merchant), accountRef: optional(nil), balance: optional(balance))
        }

        // 2) Monthly salary credit (no date) → receipt time + review.
        if TemplateRegex.contains(raw, pattern: #"Monthly Salary"#),
           let amountResult = TemplateRegex.moneyReportingPadding(in: raw,
                pattern: #"Monthly Salary of\s+\#(TemplateRegex.omr)\s*\#(TemplateRegex.amountBody)"#, currency: .omr) {
            let accountRef = Self.lastFourMaskedDigits(TemplateRegex.firstGroup(in: raw, pattern: #"A/C\s+([0-9#Xx\*]{4,})"#))
            let balance = TemplateRegex.money(in: raw, pattern: #"Available Balance is\s+\#(TemplateRegex.omr)\s+\#(TemplateRegex.amountBody)"#, currency: .omr)
            return ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: amountField(amountResult.money, fractionWasPadded: amountResult.fractionWasPadded),  // ACC-13
                direction: required(TransactionDirection.credit),
                date: required(Date?.none),
                merchant: optional(nil), accountRef: optional(accountRef), balance: optional(balance))
        }

        // 3) Mobile payment (debit), date with a tolerated trailing junk char ("07:45x"), no balance.
        if TemplateRegex.contains(raw, pattern: #"mobile payment for"#),
           let amountResult = TemplateRegex.moneyReportingPadding(in: raw,
                pattern: #"accepted for\s+\#(TemplateRegex.omr)\s*\#(TemplateRegex.amountBody)"#, currency: .omr) {
            let merchant = TemplateRegex.firstGroup(in: raw, pattern: #"mobile payment for\s+(.+?)\s+was accepted"#)
            // ISO date; capture only up to HH:mm so a trailing terminal char ("07:45x") is excluded.
            let date = TemplateRegex.date(in: raw, pattern: #"on\s+(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2})"#,
                                          formats: ["yyyy-MM-dd HH:mm"])
            return ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: amountField(amountResult.money, fractionWasPadded: amountResult.fractionWasPadded),  // ACC-13
                direction: required(TransactionDirection.debit),
                date: required(date),
                merchant: optional(merchant), accountRef: optional(nil), balance: optional(nil))
        }

        // 4) Reference-only credit (no account, no date, no balance).
        if TemplateRegex.contains(raw, pattern: #"A payment with reference"#),
           let amountResult = TemplateRegex.moneyReportingPadding(in: raw,
                pattern: #"of\s+\#(TemplateRegex.amountBody)\s+\#(TemplateRegex.omr)\s+was credited"#, currency: .omr) {
            let reference = TemplateRegex.firstGroup(in: raw, pattern: #"reference\s+([A-Za-z0-9]{4,})"#)
            return ParseResult(
                rawMessage: rawMessage, senderId: senderId, bankId: bankId, importSource: source,
                amount: amountField(amountResult.money, fractionWasPadded: amountResult.fractionWasPadded),  // ACC-13
                direction: required(TransactionDirection.credit),
                date: required(Date?.none),
                merchant: optional(reference), accountRef: optional(nil), balance: optional(nil))
        }

        return nil
    }

    /// Last four digits of a masked account run (e.g. "001 ###### 00410" → "0410"), or nil if none.
    /// PERF-118: delegate to the shared `TemplateRegex.lastFourDigits` (reverse-scan of the ≤4 trailing
    /// digits) instead of allocating a full filtered String + `suffix` — collapsing the duplicate copy.
    /// Identical result: the last up-to-four numeric characters, in order.
    static func lastFourMaskedDigits(_ token: String?) -> String? {
        TemplateRegex.lastFourDigits(token)
    }
}
