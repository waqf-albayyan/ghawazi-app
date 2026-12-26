// Regex template for Alizz Islamic Bank SMS formats.
import Foundation

/// Alizz Islamic Bank deterministic SMS template.
///
/// Covers purchase, credit, balance and account debit message formats.
///
/// Recognised shapes (synthetic) — Alizz phrasing differs from Bank Muscat (`Purchase/Credit of`,
/// `card ending`, `dd-MM-yyyy`), which is exactly why each bank gets its own template:
///   - debit:   `Alizz: Purchase of OMR 12.750 on card ending 5678 at MERCHANT on dd-MM-yyyy HH:mm. Available balance OMR …`
///   - credit:  `Alizz: Credit of OMR 250.000 to card ending 5678 from SOURCE on dd-MM-yyyy HH:mm. Available balance OMR …`
///   - balance: `Alizz: Balance for card ending 5678 is OMR 845.200 on dd-MM-yyyy HH:mm`
public struct AlizzTemplate: BankTemplate {

    public let bankId = "alizz"
    public let displayName = "Alizz Islamic Bank"
    public let senderIds = ["Alizz", "AlizzBank", "Alizz Islamic"]

    public init() {}

    private static let currency = Currency.omr

    public func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // PERF-112: normalize the message ONCE and thread `alreadyNormalized: true` into every helper
        // that re-folds (firstGroup/contains/money/currency), instead of each call re-normalizing the
        // same string. `normalize` is idempotent, so captured values are identical — only cheaper.
        let normalized = TemplateRegex.normalize(rawMessage)

        // Real format (v0.0.3): the "<amount> has been debited from your account" alert. Tried before
        // the synthetic scaffold.
        if let real = extractRealAccountAlert(rawMessage: rawMessage, normalized: normalized,
                                              senderId: senderId, source: source) {
            return real
        }

        let accountRef = TemplateRegex.firstGroup(in: normalized, pattern: #"card ending\s+(\d{3,4})"#,
                                                  alreadyNormalized: true)
        // ACC-03: tolerate SMS drift across HH:mm / HH:mm:ss / 12-hour, and (D4) accept the "/" separator
        // alongside the documented "-", instead of one rigid format that silently nils a good parse.
        //
        // …and a **time-less** date as the second pattern, matching `BankMuscatTemplate`'s ACC-03 pair.
        // The single time-bearing pattern this used to carry meant a message whose date printed without a
        // clock time ("… on 16-06-2026.") lost its date entirely and was stored at the receipt time — a
        // silent data error on a field the message plainly carried. The time-bearing pattern is still
        // tried first, so a normal Alizz alert parses to the exact same instant as before; only the
        // drifted, time-less shape gains a date (at midnight, the same convention `TemplateRegex.parseDate`
        // already applies elsewhere for a date with no time).
        let dateValue  = TemplateRegex.date(in: rawMessage,
                                            patterns: [#"on\s+(\d{2}[-/]\d{2}[-/]\d{4}\s+\d{2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?)"#,
                                                       #"on\s+(\d{2}[-/]\d{2}[-/]\d{4})"#],
                                            formats: ["dd-MM-yyyy HH:mm", "dd-MM-yyyy HH:mm:ss",
                                                      "dd/MM/yyyy HH:mm", "dd/MM/yyyy HH:mm:ss",
                                                      "dd-MM-yyyy hh:mm a", "dd/MM/yyyy hh:mm a",
                                                      "dd-MM-yyyy", "dd/MM/yyyy"])

        // "Purchase of" = debit, "Credit of" = credit. Presence of either marks a transaction.
        // PERF-112: all reads below run over the once-normalized text.
        if let keyword = TemplateRegex.firstGroup(in: normalized, pattern: #"\b(Purchase|Credit)\s+of\b"#,
                                                  alreadyNormalized: true),
           claimsThisMessage(normalized: normalized, senderId: senderId) {
            let direction: TransactionDirection = keyword.lowercased() == "credit" ? .credit : .debit

            guard let amount = TemplateRegex.money(
                in: normalized,
                pattern: #"(?:Purchase|Credit)\s+of\s+OMR\s+([\d,]+\.\d{3})"#,
                currency: Self.currency,
                alreadyNormalized: true
            ) else {
                return nil // direction present but no amount we understand → decline
            }

            let balance  = TemplateRegex.money(in: normalized,
                                               pattern: #"Available balance\s+OMR\s+([\d,]+\.\d{3})"#,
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
        // Anchored to Alizz's "Balance for card ending NNNN is OMR" lead-in so a bare `is OMR` substring
        // can't cross-claim another bank's balance notice under sender-less content routing.
        if let balance = TemplateRegex.money(in: normalized,    // PERF-112: once-normalized text
                                             pattern: #"balance for card ending\s+\d{3,4}\s+is\s+OMR\s+([\d,]+\.\d{3})"#,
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

        return nil // not an Alizz shape we recognise (e.g. OTP, promo)
    }

    // MARK: - Honest attribution under sender-less content routing

    /// Whether this template may claim a `Purchase of` / `Credit of` message as **Alizz's**.
    ///
    /// `Purchase of OMR 12.750` is generic English bank phrasing, not an Alizz signature. On the
    /// **sender-less** path — a pasted message, a share-in, a Shortcuts forward that puts the sender in
    /// the body — `ParsingEngine.parseDeterministically` offers the message to every template, so this
    /// branch used to claim any message carrying that phrase and stamp `bankId = "alizz"` on it. Two
    /// costs: the transaction is mis-attributed to a bank that never sent it, and (worse) a *precise*
    /// template match short-circuits the generic + heuristic tiers, so fields those tiers would have
    /// recovered — most visibly the date, whose Alizz-shaped pattern the foreign message doesn't
    /// match — are silently lost. `SenderResolver`'s own doc states the rule this restores: never guess
    /// a bank from content, because a wrong guess silently corrupts the user's data.
    ///
    /// So: a **known Alizz sender** is authoritative and stays fully permissive (that is the engine's
    /// existing routing policy, and the drift tolerance a real bank's wording changes depend on).
    /// Otherwise the message must carry a marker from Alizz's own documented layout — the card
    /// reference or the balance trailer. This is the identical guard the balance-only branch below
    /// already carries for the same reason ("so a bare `is OMR` substring can't cross-claim another
    /// bank's balance notice under sender-less content routing"); the transaction branch simply never
    /// got it.
    private func claimsThisMessage(normalized: String, senderId: String?) -> Bool {
        if let senderId, recognises(senderId: senderId) { return true }
        return Self.layoutMarkers.contains {
            TemplateRegex.contains(normalized, pattern: $0, alreadyNormalized: true)
        }
    }

    /// Markers unique to Alizz's documented `Purchase/Credit of` layout: the `card ending NNNN`
    /// reference and the `Available balance OMR …` trailer. Every synthetic shape this template accepts
    /// carries both, so requiring *either* can never drop a message the template was written for.
    private static let layoutMarkers = [
        #"card ending\s+\d{3,4}"#,
        #"available balance\s+\#(currencyToken)"#
    ]

    /// Account debit with an amount, masked account, timestamp and available balance.
    /// The amount **precedes** the verb, the date is ISO `yyyy-MM-dd HH:mm:ss`, and the balance can be a
    /// bare whole number (`OMR 0`) — which is why `amountBody` allows 0 decimals. The "has been
    /// debited/credited from your account" + "Your available balance is" framing keeps it from claiming
    /// the card-processor "Card of a/c … used for" alert.
    private func extractRealAccountAlert(rawMessage: String, normalized: String,
                                         senderId: String?, source: ImportSource) -> ParseResult? {
        // ACC-11: detect the currency token from the message instead of forcing OMR. Real Oman banks
        // send foreign-currency alerts (USD/AED/EUR …) in the same layout; forcing .omr would store
        // "USD 25.99" as 25.990 OMR (a 10x scale error). The amount-token alternation accepts the
        // launch OMR spellings AND the foreign ISO codes so a foreign alert still matches and is then
        // parsed with its real scale.
        // PERF-112: currency + amount + balance + the gate reads all run over the once-normalized text
        // (this path used to re-fold the same message 3–5×: currency, then money for amount and balance).
        let detectedCurrency = HeuristicParser.currency(in: normalized, alreadyNormalized: true)
        let isForeign = detectedCurrency.code != Currency.omr.code

        guard let verb = TemplateRegex.firstGroup(in: normalized, pattern: #"has been (debited|credited)\b"#,
                                                  alreadyNormalized: true),
              TemplateRegex.contains(normalized, pattern: #"from your account"#, alreadyNormalized: true),
              let amountResult = TemplateRegex.moneyReportingPadding(
                in: normalized,
                pattern: #"\#(Self.currencyToken)\s+\#(TemplateRegex.amountBody)\s+has been (?:debited|credited)"#,
                currency: detectedCurrency,
                alreadyNormalized: true)
        else { return nil }
        let amount = amountResult.money

        let direction: TransactionDirection = verb.lowercased() == "credited" ? .credit : .debit
        let accountRef = TemplateRegex.firstGroup(in: normalized, pattern: #"your account\s+[\dXx\*]*(\d{4})"#,
                                                  alreadyNormalized: true)
        // ACC-03, same pairing as the scaffold branch above: the time-bearing ISO form first (every real
        // corpus sample carries it, so those parse to the identical instant), then a bare `yyyy-MM-dd`
        // so a drifted time-less variant keeps the date the message actually states instead of silently
        // falling back to the receipt time.
        let date = TemplateRegex.date(
            in: rawMessage,
            patterns: [#"\bon\s+(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}(?::\d{2})?)"#,
                       #"\bon\s+(\d{4}-\d{2}-\d{2})"#],
            formats: ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"]
        )
        // Balance shares the message's currency.
        let balance = TemplateRegex.money(
            in: normalized,
            pattern: #"available balance is\s+\#(Self.currencyToken)\s+\#(TemplateRegex.amountBody)"#,
            currency: detectedCurrency,
            alreadyNormalized: true)

        let result = ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: source,
            amount: required(amount),
            direction: required(direction),
            date: required(date),
            accountRef: optional(accountRef),
            balance: optional(balance)
        )
        // ACC-11: a foreign-currency amount differs from the account's home currency — keep the amount
        // but demote required fields to review so the user verifies before it counts as home-currency spend.
        // ACC-13: likewise when the captured amount carried a partial fraction (`OMR 25.5` → padded to
        // 25.500), so a possibly-truncated amount is verified rather than stored at high confidence.
        return (isForeign || amountResult.fractionWasPadded) ? Self.demotedToReview(result) : result
    }

    /// ACC-11: the OMR spellings the launch banks use, plus the foreign ISO codes a real Oman alert can
    /// carry (overseas card use). Non-capturing so group 1 stays the amount. The concrete currency is
    /// resolved by `HeuristicParser.currency(in:)`, which also reads symbols (€ £ $) and Arabic marks.
    static let currencyToken = TemplateRegex.currencyOrSymbol

    /// Copy of `result` with the three required fields demoted to review (low-band) confidence, values
    /// preserved — used when a foreign currency is detected so attribution is never silently trusted.
    ///
    /// Score must land at/under `Confidence.reviewCeiling` (0.49), not the old `.medium` (0.5): `.medium`
    /// is stored-but-quiet and never reaches the review queue (`ReviewQueueView`'s
    /// `maxConfidenceLevel: .low`) — see `docs/Reviews/2026-07-27-medium-band-audit.md`. `0.45` matches
    /// `BankTemplate.reviewRequiredConfidence`, the shared ACC-11/ACC-13 review score.
    static func demotedToReview(_ result: ParseResult) -> ParseResult {
        let reviewConfidence = Confidence(level: .low, score: 0.45)
        return result.replacingRequiredFields(
            amount:    ParsedField(value: result.amount.value,    confidence: reviewConfidence),
            direction: ParsedField(value: result.direction.value, confidence: reviewConfidence),
            date:      ParsedField(value: result.date.value,      confidence: reviewConfidence)
        )
    }
}
