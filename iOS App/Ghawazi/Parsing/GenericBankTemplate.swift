// Anchored, bank-agnostic content extractor — the structured generic tier between the precise bank
// templates and the positional HeuristicParser.
import Foundation

/// A **bank-agnostic** extractor that runs after the precise (sender-routed) bank templates and the
/// OTP/promo classifier, but **before** the positional `HeuristicParser`. Where a `BankTemplate` knows
/// one bank's exact layout, this knows the cross-bank *shape families* the corpus shares — a
/// currency-anchored amount, a direction verb, a labelled balance — so a drifted or not-yet-templated
/// message still becomes a transaction without an AI call.
///
/// Two properties keep a content-only tier safe:
///   - **Always reviewable.** Every field is capped at *medium* confidence — never high — so a
///     content-only match is stored-but-inspectable, never auto-accepted. This is what lets it run ahead
///     of the false-positive-sensitive launch gate without risking silent mis-attribution.
///   - **Honest attribution.** `bankId` is stamped only for *known-sender drift* (a real bank whose
///     precise template missed — we still know who sent it, passed in as `bankId`); for an unknown or
///     forwarded sender it stays `nil`. It never guesses a bank from content (preserving the Bank
///     Muscat/Meethaq invariant that identical messages are distinguishable only by sender).
///
/// It is *anchored* (amount must sit next to a currency token; balance next to a balance label),
/// which is what makes it more precise than — and complementary to — the looser positional heuristic.
public struct GenericBankTemplate: Sendable {

    public init() {}

    /// Content-only matches are never trusted as much as an exact layout, so they cap at medium → the
    /// pipeline keeps them inspectable / routes them to review.
    static let confidence = Confidence(level: .medium, score: 0.6)

    /// Extract a transaction from `rawMessage`, or `nil` when no shared shape is present.
    /// - Parameter bankId: the resolved bank for a **known** sender (drift attribution), else `nil`.
    public func parse(rawMessage: String, senderId: String?, source: ImportSource, bankId: String?) -> ParseResult? {
        let text = TemplateRegex.stripTrailingNoise(TemplateRegex.normalize(rawMessage))
        let folded = TemplateRegex.foldArabicForMatch(text)

        // A declined / failed attempt moved no money — never record it.
        if HeuristicParser.isDeclined(folded: folded) { return nil }

        // Required: a direction keyword + a currency-anchored amount. (Date may be absent — ingestion
        // stamps the receipt time and routes to review, v0.13.8.)
        guard let direction = HeuristicParser.direction(folded: folded) else { return nil }
        let currency = HeuristicParser.currency(in: text, alreadyNormalized: true)   // PERF-12/116: text is normalized
        guard let amount = anchoredAmount(in: text, currency: currency) else { return nil }

        // PERF-116: `text` is already `normalize`d (stripped of trailing noise), so the heuristic field
        // helpers reuse it instead of re-normalizing the same string each.
        let decimals = HeuristicParser.decimalNumbers(in: text, alreadyNormalized: true)
        let balance  = HeuristicParser.balance(in: text, decimals: decimals, currency: currency,
                                               alreadyNormalized: true)
        // P-09/ACC-33: a balance-first layout ("Balance OMR 100.000 ... 5.000 spent") can make the
        // currency-anchored `anchoredAmount` capture land on the labelled balance instead of the real
        // transaction figure. When the two coincide, refuse the parse rather than booking the balance
        // as a debit (mirrors `CustomTemplate`'s own ACC-33 guard).
        guard amount != balance else { return nil }
        let date     = HeuristicParser.date(in: text, alreadyNormalized: true)
        let merchant = HeuristicParser.merchant(in: text, alreadyNormalized: true)
        let account  = HeuristicParser.account(in: text, alreadyNormalized: true)
        // PERF-111: reuse the `folded` text already in hand instead of normalizing + folding the raw
        // message a third time just to check for a reversal marker.
        let status: TransactionStatus = HeuristicParser.isReversal(folded: folded) ? .reversed : .posted

        let c = Self.confidence
        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,                       // known-sender drift → the bank; unknown → nil (never guessed)
            importSource: source,
            amount: ParsedField(value: amount, confidence: c),
            direction: ParsedField(value: direction, confidence: c),
            date: ParsedField(value: date, confidence: date == nil ? Confidence(level: .low, score: 0) : c),
            merchant: optionalField(merchant),
            accountRef: optionalField(account),
            balance: optionalField(balance),
            status: status
        )
    }

    /// An amount **anchored to a currency token** (either side) or to the bank's own **amount label**
    /// ("Amount: 5.500" / "المبلغ: 5.000"), so it is the real transaction figure rather than any stray
    /// decimal — the key precision difference from the positional heuristic. The first anchored number
    /// in the message is the amount (it precedes the trailing balance). The label anchor extends this
    /// tier to label-structured alerts that print no currency token next to the figure, which
    /// previously fell through to the looser positional heuristic (or dropped entirely).
    private func anchoredAmount(in text: String, currency: Currency) -> Money? {
        let cur = TemplateRegex.currencyOrSymbol
        return TemplateRegex.money(in: text, patterns: [
            HeuristicParser.amountLabelPattern,            // "Amount: 5.500", "المبلغ: 5.000" — the bank's
                                                           // own label is the most precise anchor, so it
                                                           // is consulted before plain currency adjacency
                                                           // (which could hit a balance figure first)
            #"\#(cur)\s*\#(TemplateRegex.amountBody)"#,   // "OMR 12.500", "USD 52.50", "ر.ع 7.000"
            #"\#(TemplateRegex.amountBody)\s*\#(cur)"#     // "12.500 OMR", "7.000 ر.ع"
        ], currency: currency, alreadyNormalized: true)
    }

    private func optionalField<T: Codable & Hashable & Sendable>(_ value: T?) -> ParsedField<T> {
        ParsedField(value: value, confidence: value == nil ? Confidence(level: .low, score: 0) : Self.confidence)
    }
}
