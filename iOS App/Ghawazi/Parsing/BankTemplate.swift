// Describes one bank's message format and extraction logic.
import Foundation

/// The contract every bank template conforms to.
///
/// Templates are pure value types: stateless, no network, no storage.
/// Each template claims a set of SMS sender IDs and produces a `ParseResult`
/// from messages that arrive from those senders.
///
/// Per-field confidence convention (expressed via `ParsedField.confidence`):
///   - Required field (amount / direction / date) matched by a reliable pattern → score 0.95
///   - Optional field (merchant / balance / accountRef) matched               → score 0.80
///   - Any required field not matched                                         → score 0.0
///     → `ParseResult.overallConfidence` becomes .low → message enters review queue
public protocol BankTemplate: Sendable {

    /// Stable kebab-case identifier, e.g. `"bank-muscat"`, `"bank-nizwa"`.
    /// Used as the `bankId` in `ParseResult` and in test fixture folder names.
    var bankId: String { get }

    /// Human-readable name, used in logs and the audit UI.
    var displayName: String { get }

    /// SMS originating addresses / sender names this template handles.
    /// Matched case-insensitively by `SenderResolver`.
    var senderIds: [String] { get }

    /// Attempt to extract structured fields from `rawMessage`.
    ///
    /// Returns `nil` when the message does not match this template's patterns —
    /// not an error; it means "not my message, try another template".
    /// Throws only for programmer-level faults (e.g. malformed regex at init time).
    func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult?
}

// MARK: - Shared confidence constants

/// The numeric scores the per-field confidence presets use, exposed as plain constants so non-template
/// code (e.g. `ParsingEngine`'s saturated-match early-exit, PERF-05) can reference the saturated
/// required-field score without owning a `BankTemplate` instance.
enum BankTemplateConfidence {
    /// Score of a required field matched by a reliable pattern — the saturated high preset (0.95).
    static let requiredFieldScore = 0.95
}

// MARK: - Sender normalization (drift-tolerant routing, v0.12.2)

/// Normalizes an SMS sender id for drift-tolerant comparison: uppercased with every non-alphanumeric
/// character removed, so separators/case/whitespace differences collapse ("Bank-Muscat" == "Bank Muscat"
/// == "bankmuscat"). Used by `BankTemplate.recognises` and `SenderResolver`.
enum BankTemplateSender {
    static func normalizedKey(_ senderId: String) -> String {
        String(senderId.uppercased().filter { $0.isLetter || $0.isNumber })
    }
}

// MARK: - Default helpers

extension BankTemplate {

    /// True when `senderId` is one of this template's known senders.
    ///
    /// **Drift-tolerant (v0.12.2).** Real SMS sender ids vary in separators/casing/spacing between
    /// carriers and forwards — "Bank Muscat", "Bank-Muscat", and "BankMuscat" are the same sender. We
    /// compare a normalized key (uppercased, non-alphanumerics stripped) so that whole class of drift
    /// routes correctly. This only collapses separators/case/whitespace — it is **not** fuzzy or
    /// substring matching, so "Bank" still never matches "BankMuscat" and two distinct senders never
    /// collide. Genuinely different sender strings (e.g. an alias the bank actually uses) are still
    /// added to `senderIds` as the pilot reveals them.
    public func recognises(senderId: String) -> Bool {
        let key = BankTemplateSender.normalizedKey(senderId)
        guard !key.isEmpty else { return false }
        return senderIds.contains { BankTemplateSender.normalizedKey($0) == key }
    }

    // MARK: Confidence presets (used by conforming types)

    /// Confidence for a required field successfully extracted by a deterministic pattern.
    public static var requiredFieldConfidence: Confidence {
        Confidence(level: .high, score: BankTemplateConfidence.requiredFieldScore)
    }

    /// Confidence for an optional field (merchant, balance, accountRef) successfully extracted.
    public static var optionalFieldConfidence: Confidence {
        Confidence(level: .high, score: 0.80)
    }

    /// Confidence when a required field could not be extracted.
    public static var missingRequiredConfidence: Confidence {
        Confidence(level: .low, score: 0.0)
    }

    /// Confidence when an optional field could not be extracted.
    public static var missingOptionalConfidence: Confidence {
        Confidence(level: .low, score: 0.0)
    }

    // MARK: Field builders (shared by all templates)

    /// Wrap a required field's value (amount / direction / date). A present value earns the
    /// high required-field confidence; an absent one earns score 0.0 so `overallConfidence`
    /// drops to `.low` and the message is routed to review rather than trusted as a transaction.
    func required<T: Codable & Hashable & Sendable>(_ value: T?) -> ParsedField<T> {
        ParsedField(value: value,
                    confidence: value == nil ? Self.missingRequiredConfidence : Self.requiredFieldConfidence)
    }

    /// Wrap an optional field's value (merchant / accountRef / balance). Absence is fine — these
    /// do not gate transaction validity — so a missing optional does not by itself lower the
    /// overall confidence (which is derived only from the required fields).
    func optional<T: Codable & Hashable & Sendable>(_ value: T?) -> ParsedField<T> {
        ParsedField(value: value,
                    confidence: value == nil ? Self.missingOptionalConfidence : Self.optionalFieldConfidence)
    }

    // MARK: Declined-attempt suppression (v0.13.8)

    /// A non-transaction result recording that the message was recognized as a **declined** attempt —
    /// money did *not* move (e.g. "تم رفض … رصيدك غير كاف", "transaction declined"). The required fields
    /// are left absent so `IngestionService.makeTransaction` returns `nil` → the message is suppressed
    /// (no stored row, no phantom debit), while `status: .declined` is carried so a test/audit can tell a
    /// recognized decline from a plain parse miss. `bankId` follows the sender (known → this bank).
    func declinedResult(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult {
        ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: senderId == nil ? nil : bankId,
            importSource: source,
            amount: required(Money?.none),
            direction: required(TransactionDirection?.none),
            date: required(Date?.none),
            status: .declined
        )
    }

    // MARK: Shared real-format extractor (v0.0.3)

    /// The parent bank and its Islamic window use the same mobile-payment message.
    func extractOmanMobilePayment(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        let text = TemplateRegex.normalize(rawMessage)
        let prefix = #"^\s*(?:Dear Customer,\s*)?You have\s+(sent|received)\s+OMR\s+"#
        let range = TemplateRegex.fullRange(of: text)
        guard let verb = TemplateRegex.firstGroup(in: text, range: range, pattern: prefix),
              TemplateRegex.contains(text, pattern: #"\busing Mobile Payment services\s*\.\s*Txn Id\s+[A-Za-z0-9]+\b"#, alreadyNormalized: true),
              let amount = TemplateRegex.moneyReportingPadding(
                in: text,
                pattern: #"^\s*(?:Dear Customer,\s*)?You have\s+(?:sent|received)\s+OMR\s+\#(TemplateRegex.amountBody)"#,
                currency: .omr, alreadyNormalized: true
              ),
              let accountRef = TemplateRegex.firstGroup(
                in: text, range: range, pattern: #"\b(?:in|from) your a/c\s+[0-9Xx*#]*[Xx*#](\d{4})\b"#
              )
        else { return nil }

        let outgoing = verb.lowercased() == "sent"
        let merchant = TemplateRegex.firstGroup(
            in: text, range: range,
            pattern: outgoing ? #"\s+to\s+(.+?)\s+from your a/c"# : #"\s+from\s+(.+?)\s+in your a/c"#
        )
        let date = TemplateRegex.date(
            in: text,
            pattern: #"\bon\s+(\d{2}/\d{2}/\d{4}\s+\d{2}:\d{2}:\d{2})\s+using Mobile Payment services"#,
            formats: ["dd/MM/yyyy HH:mm:ss"]
        )
        let balance = TemplateRegex.money(
            in: text, pattern: #"\bAvl Bal\s+OMR\s+\#(TemplateRegex.amountBody)"#,
            currency: .omr, alreadyNormalized: true
        )
        let result = ParseResult(
            rawMessage: rawMessage, senderId: senderId,
            bankId: senderId.map(recognises(senderId:)) == true ? bankId : nil,
            importSource: source, amount: required(amount.money),
            direction: required(outgoing ? TransactionDirection.debit : .credit),
            date: required(date), merchant: optional(merchant), accountRef: optional(accountRef), balance: optional(balance)
        )
        return amount.fractionWasPadded ? BankMuscatTemplate.demotedToReview(result) : result
    }

    /// Both Arabic deposit layouts allow an unmarked local amount. Check the deposit's own
    /// prefix/suffix before falling back to OMR, independently of the trailing account balance.
    func arabicDepositAmount(in text: String) -> (money: Money, fractionWasPadded: Bool)? {
        guard let segment = TemplateRegex.firstGroup(
            in: text,
            pattern: #"تم\s+(?:ال)?[إا]يداع\s+(?:راتبك الشهري\s+)?((?:\#(TemplateRegex.currencyToken)\s*)?\#(TemplateRegex.amountBody)(?:\s*\#(TemplateRegex.currencyToken))?)"#
        ) else { return nil }
        let currency = TemplateRegex.detectCurrency(in: segment, alreadyNormalized: true)
        return TemplateRegex.moneyReportingPadding(in: segment, pattern: TemplateRegex.amountBody,
                                                   currency: currency, alreadyNormalized: true)
    }

    /// Parse the **shared Oman card-processor debit alert** that more than one launch bank emits
    /// **byte-for-byte identically** — Bank Muscat and its Islamic window Meethaq both send, e.g.:
    ///
    ///   `Card of a/c 0301XXXXXXXX0017 used for OMR 7.186 at ZENNI OPTICAL on 16 JUN 2026 19:14. Avl Bal OMR 0.364.`
    ///
    /// The shared wording identifies the payment rail. Only a recognized sender identifies the bank.
    ///
    /// Returns `nil` for anything that is not this shape (so a caller can fall through to its own
    /// formats). The distinctive `Card of a/c` + `used for` + `Avl Bal` framing keeps it from claiming
    /// any other bank's message.
    func extractOmanCardProcessorAlert(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        // PERF-113/PERF-122: normalize the message **once** and compute its full `NSRange` once, then run
        // every pattern below against that shared normalized string. Previously each of the ~7 helper
        // calls re-folded the message and rebuilt the UTF-16 range — and Bank Muscat + Meethaq both try
        // this extractor, so up to 14 folds happened before any other format. Captures are identical
        // (`normalize` is idempotent; the captured substrings come from normalized text either way).
        let text = TemplateRegex.normalize(rawMessage)
        let range = TemplateRegex.fullRange(of: text)

        // Detect the currency from the matched amount segment (ACC-11): a real card-processor alert can
        // carry a foreign code ("used for USD 25.99") in this exact layout. Parsing it as OMR would
        // mis-scale it (USD 25.99 stored as OMR 25.990). The amount/balance token is any currency
        // spelling, not just OMR.
        guard TemplateRegex.contains(text, pattern: #"Card of a/c"#, alreadyNormalized: true),
              let parts = TemplateRegex.groups(
                in: text, range: range,
                pattern: #"used for\s+(\#(Self.anyCurrencyToken))\s+\#(TemplateRegex.amountBody)"#),
              parts.count == 2, let currency = Self.currencyForToken(parts[0])
        else { return nil }

        let amountRaw = parts[1]
        // MA-05: an ambiguous comma (`1,50`, a locale decimal comma) must be rejected, not stripped.
        guard TemplateRegex.commaGroupingIsUnambiguous(amountRaw),
              let amount = try? Money(decimalString: amountRaw.replacingOccurrences(of: ",", with: ""),
                                      currency: currency) else { return nil }

        let accountRef = TemplateRegex.firstGroup(in: text, range: range, pattern: #"a/c\s+[\dXx\*]*(\d{4})"#)
        // PARSE-03: terminate the merchant at the actual trailing date — a full date-shaped token followed
        // by `Avl Bal` — not at the first " on <digit>". A merchant containing "on 5" / "on7" would
        // otherwise truncate the name there; anchoring to the same date+`Avl Bal` shape the date token uses
        // means only the genuine trailing date ends the merchant.
        let merchant   = TemplateRegex.firstGroup(
            in: text, range: range,
            pattern: #"\bat\s+(.+?)\s+on\s+\d{1,2}[\s/\-][A-Za-z\d]{2,}[\s/\-]\d{2,4}(?:\s+\d{1,2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?)?\.?\s*Avl Bal\b"#)
        // PERF-113: capture the date token over the shared normalized text, then parse it without a
        // re-normalize (the token already comes from normalized text).
        // BUG-61: constrain the date group to a date-shaped token (day, month name-or-number,
        // year, optional time) instead of arbitrary interior text (`.+?`). A drifted alert with
        // extra text between the date and "Avl Bal" would otherwise be swallowed into the token,
        // making it unparseable and nil-ing the required date (demoting a good transaction to review).
        let dateToken = TemplateRegex.firstGroup(
            in: text, range: range,
            pattern: #"\bon\s+(\d{1,2}[\s/\-][A-Za-z\d]{2,}[\s/\-]\d{2,4}(?:\s+\d{1,2}:\d{2}(?::\d{2})?(?:\s*[AaPp][Mm])?)?)\.?\s*Avl Bal\b"#)
        let date = dateToken.flatMap {
            TemplateRegex.parseDate($0, formats: ["dd MMM yyyy HH:mm", "dd MMM yyyy HH:mm:ss",
                      "dd/MM/yyyy HH:mm:ss", "dd/MM/yyyy HH:mm",
                      "dd-MM-yyyy HH:mm:ss", "dd-MM-yyyy HH:mm",
                      "dd MMM yyyy hh:mm a", "dd/MM/yyyy hh:mm a",
                      "dd-MM-yyyy hh:mm a", "dd MMM yyyy", "dd/MM/yyyy", "dd-MM-yyyy"],
                      alreadyNormalized: true)
        }
        // International purchases often have a domestic account balance.
        let balance = TemplateRegex.groups(
            in: text, range: range,
            pattern: #"Avl Bal\s+(\#(Self.anyCurrencyToken))\s+\#(TemplateRegex.amountBody)"#
        ).flatMap { fields -> Money? in
            guard fields.count == 2, let balanceCurrency = Self.currencyForToken(fields[0]),
                  TemplateRegex.commaGroupingIsUnambiguous(fields[1]) else { return nil }
            return try? Money(decimalString: fields[1].replacingOccurrences(of: ",", with: ""),
                              currency: balanceCurrency)
        }

        // Demote to review when (a) the captured fraction is partial vs the currency scale (ACC-13 —
        // `OMR 25.50` would be silently padded to 25.500), or (b) the amount is in a foreign currency
        // the layout normally states in OMR — so the user verifies an unusual amount rather than the
        // app trusting a possibly mis-read value.
        let needsReview = TemplateRegex.hasPartialFraction(amountRaw, currency: currency)
            || currency.code != Currency.omr.code

        // Sender-less attribution (ACC-34): Bank Muscat and Meethaq emit this alert byte-for-byte
        // identically, so without a sender the bank cannot be told from content. Emit `bankId = nil`
        // (unknown bank) rather than confidently mis-labelling whichever template is tried first; with a
        // sender the resolver routed authoritatively and `bankId` stands.
        let resolvedBankId = senderId.map(recognises(senderId:)) == true ? bankId : nil

        // P-07: the shared format also reports reversals using the original purchase details.
        // Detect the reversal and emit a credit with reversed status to avoid booking another debit.
        let isReversal = HeuristicParser.isReversal(folded: TemplateRegex.foldArabicForMatch(text))

        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: resolvedBankId,
            importSource: source,
            amount: ParsedField(value: amount,
                                confidence: needsReview ? Self.reviewRequiredConfidence : Self.requiredFieldConfidence),
            direction: required(isReversal ? TransactionDirection.credit : TransactionDirection.debit),
            date: required(date),
            merchant: optional(merchant),
            accountRef: optional(accountRef),
            balance: optional(balance),
            status: isReversal ? .reversed : .posted
        )
    }

    /// Any launch-relevant currency spelling for the shared card-processor layout (ACC-11): the OMR
    /// spellings plus the foreign ISO codes a real overseas/online purchase alert carries. Non-capturing
    /// so group 1 stays the amount.
    static var anyCurrencyToken: String {
        TemplateRegex.currencyToken
    }

    /// Confidence for a required field that parsed but should be **verified** (ACC-11/ACC-13): a
    /// low-band score, at/under `Confidence.reviewCeiling` (0.49, itself under the 0.5 `.low`/`.medium`
    /// cut-off — see `ParseResult.deriveOverallConfidence`), so `overallConfidence` actually lands
    /// `.low` and the message enters the review queue (`ReviewQueueView`'s `maxConfidenceLevel: .low`).
    /// The prior `.medium/0.6` here was inert — `.medium` is stored-but-quiet, never fetched into the
    /// review queue (see `docs/Reviews/2026-07-27-medium-band-audit.md` §3.1) — so a field this preset
    /// was meant to flag for review silently never reached the reviewer.
    ///
    /// Pinned as a bare literal, not derived from `ConfidenceThresholds` (Settings Advanced #115):
    /// `BankTemplate` conformers are pure, stateless value types — no network, no storage (see the
    /// protocol doc comment above) — and reading a `UserDefaults`-backed preference from here would
    /// break that. `ConfidenceThresholds.reband` already re-derives the level from this score
    /// downstream, in `IngestionService.makeTransaction`, against whatever thresholds the user has
    /// saved; a user who has deliberately loosened `reviewBelow` toward its floor (0.05) will see a
    /// 0.45-scored field re-band back up to `.medium` post-ingestion, and that is intended — the
    /// re-banding step, not the parser's own score, is the one sanctioned place user preference
    /// overrides what "review-worthy" means.
    public static var reviewRequiredConfidence: Confidence {
        Confidence(level: .low, score: 0.45)
    }
}

// MARK: - NF-027 Declined-attempt surfacing (user-facing half)

/// The user-facing record of a **declined** card attempt — money did *not* move, but the user should
/// still be told their card was refused (low balance, blocked, expired). `declinedResult` already
/// suppresses the phantom debit on the *parsing* side; this is the complementary *surfacing* side: a
/// small, PII-light signal a notifier / quiet log can present.
///
/// **Opt-in (consent-gated).** Nothing is surfaced unless the user has explicitly turned decline
/// surfacing on. With the consent flag off, `DeclinedAttemptSurfacing.signal(...)` returns `nil`, so
/// the default behaviour is unchanged: a recognized decline is still suppressed from the ledger and the
/// user sees nothing extra. No upload — this is a local notification/log payload only.
public struct DeclinedAttemptSignal: Hashable, Sendable {
    /// How the decline surfaces. `.notification` = a one-shot local alert; `.quietLog` = a silent audit
    /// entry the user can review later. Defaults follow user preference; the helper just carries intent.
    public enum Channel: String, Hashable, Sendable, CaseIterable {
        case notification
        case quietLog
    }

    /// The bank that refused, if the message was sender-routed (nil when unknown-sender).
    public let bankId: String?
    /// Last-four account/card reference if the message carried one — never the full PAN.
    public let accountRef: String?
    /// The amount the attempt was *for*, when the declined message stated it. This is **context only** —
    /// it is never stored as a debit (declines move no money); it just lets the surfaced text say
    /// "your card was declined for OMR 25.000" instead of a bare "card declined".
    public let attemptedAmount: Money?
    public let channel: Channel

    public init(bankId: String?, accountRef: String?, attemptedAmount: Money?, channel: Channel) {
        self.bankId = bankId
        self.accountRef = accountRef
        self.attemptedAmount = attemptedAmount
        self.channel = channel
    }

    /// A short, localizable user-facing line. Falls back to the bare "declined" string when no amount
    /// was captured. Missing localization keys render as the key (no compile/runtime break).
    public var localizedSummary: String {
        if attemptedAmount != nil {
            return String(localized: "decline.surfacing.summary.withAmount")
        }
        return String(localized: "decline.surfacing.summary.bare")
    }
}

extension BankTemplate {

    /// Build the **opt-in** user-facing signal for a recognized declined attempt (NF-027).
    ///
    /// Returns `nil` — surfacing nothing — unless `consentEnabled` is `true`, honouring the
    /// consent-gated / default-off rule: the parsing side already suppresses the phantom debit via
    /// `declinedResult`; this only *adds* a user notification/log when the user asked for it. The
    /// `attemptedAmount` is passed through as context and **never** becomes a stored transaction
    /// (declines move no money). `bankId` follows the sender exactly as `declinedResult` does.
    func declinedAttemptSignal(
        from result: ParseResult,
        attemptedAmount: Money? = nil,
        channel: DeclinedAttemptSignal.Channel = .quietLog,
        consentEnabled: Bool
    ) -> DeclinedAttemptSignal? {
        // Default off: no consent → surface nothing (parsing-side suppression still stands).
        guard consentEnabled else { return nil }
        // Only a genuinely-declined parse is surfaced; a plain posted/reversed result must never be
        // reported as a refusal.
        guard result.status == .declined else { return nil }
        return DeclinedAttemptSignal(
            bankId: result.bankId,
            accountRef: result.accountRef.value,
            attemptedAmount: attemptedAmount ?? result.amount.value,
            channel: channel
        )
    }

    /// Detect the **declined attempt amount** from a refusal message without committing it as a debit.
    /// A real decline alert often still names the amount ("declined for OMR 25.000", "رفض … 25.000").
    /// Captured purely so `declinedAttemptSignal` can show it; the returned `Money` is informational and
    /// must not flow into `ParseResult.amount` for a declined status (that field stays absent → suppressed).
    func declinedAttemptAmount(in rawMessage: String, currency: Currency = .omr) -> Money? {
        let text = TemplateRegex.normalize(rawMessage)
        // Look for an amount adjacent to a decline/refusal verb so we don't pick up an unrelated number.
        guard TemplateRegex.contains(text, pattern: Self.declineMarkerPattern, alreadyNormalized: true)
        else { return nil }
        // PARSE-29: capture the currency next to the amount. A decline notice can report an attempted
        // USD charge and an available OMR balance. Whole-message detection could pick the balance
        // currency and assign its scale to the charge.
        guard let groups = TemplateRegex.groups(
            in: text,
            pattern: #"(\#(Self.anyCurrencyToken))\s+\#(TemplateRegex.amountBody)"#,
            alreadyNormalized: true),
              groups.count == 2
        else { return nil }
        let adjacentCurrency = Self.currencyForToken(groups[0]) ?? currency
        // MA-05: ambiguous-comma guard.
        guard TemplateRegex.commaGroupingIsUnambiguous(groups[1]) else { return nil }
        return try? Money(decimalString: groups[1].replacingOccurrences(of: ",", with: ""),
                          currency: adjacentCurrency)
    }

    /// Map a captured `anyCurrencyToken` spelling (`"OMR"`, `"RO"`, `"ر.ع"`, `"USD"`, …) to its
    /// `Currency`. OMR is spelled several ways that are not valid ISO codes, so those fold to `.omr`
    /// explicitly; a foreign ISO code goes through `Currency(validatingCode:)` (which supplies the right scale).
    static func currencyForToken(_ token: String) -> Currency? {
        if TemplateRegex.contains(token, pattern: #"^\#(TemplateRegex.omr)$"#) { return .omr }
        return Currency(validatingCode: token)
    }

    /// English + Arabic refusal markers used to confirm a message is about a *declined* attempt before
    /// reading any amount from it. Deliberately narrow: only explicit refusal wording, never inferred.
    /// Word-bounded (M-1), mirroring `HeuristicParser.declinedPatterns`; "لم يتم" is narrowed to the
    /// specific transaction-failure verbs it needs to be paired with (A-2) — the bare phrase is a routine
    /// sentence opener ("have you not received your statement?") unrelated to a decline.
    static var declineMarkerPattern: String {
        #"(?:\bdeclined\b|\brefused\b|\brejected\b|\bnot\s+approved\b|\binsufficient\b|\bرفض\b|غير\s+كاف|لم\s*يتم\s*(?:تنفيذ|إتمام|اتمام|قبول|إكمال|اكمال)|\bفشل\b)"#
    }
}

// MARK: - NF-032 Auth+fee / multi-amount SMS disambiguation

/// The deterministic decomposition of a card alert that states **two** amounts: the purchase
/// *principal* and a separate *fee / FX markup* ("OMR 25.000 + fee 0.250", "… markup 1.250").
///
/// The principal is what the user spent and what becomes the stored debit; the fee is stashed so the
/// foreign-fee tracker (NF-074 / `ForeignFeeService`) can attribute real, message-stated fees instead of
/// only estimating them. Both are parsed through the same `Money` guard, so OMR's 3-decimal scale is
/// enforced on each (no silent padding). Same-currency only — a fee in a different currency than the
/// principal is left unparsed rather than mixed.
public struct ParsedFeeBreakdown: Hashable, Sendable {
    /// The purchase amount — the figure that should be stored as the transaction debit.
    public let principal: Money
    /// The separately-stated fee / markup, in the same currency as `principal`.
    public let fee: Money

    public init(principal: Money, fee: Money) {
        self.principal = principal
        self.fee = fee
    }

    /// Principal + fee, the total actually charged. Returns `nil` only on `Int64` overflow (guarded,
    /// never traps) — both are same-currency by construction.
    public var totalCharged: Money? {
        try? principal.adding(fee)
    }
}

extension BankTemplate {

    /// Deterministically split a card SMS that carries a **principal + separate fee** into the two
    /// amounts (NF-032). Returns `nil` unless the message states an explicit fee/markup token next to a
    /// second amount — a single-amount message is left to the ordinary one-amount extractors, unchanged.
    ///
    /// Both amounts are parsed through `Money(decimalString:currency:)`, so OMR's 3-decimal scale gates
    /// each (`OMR 25.5` is rejected, not padded). The fee must share the principal's currency; a
    /// cross-currency "fee" is dropped rather than added across currencies (which `Money` forbids).
    func parseFeeBreakdown(in rawMessage: String, principalCurrency: Currency? = nil) -> ParsedFeeBreakdown? {
        let text = TemplateRegex.normalize(rawMessage)
        let range = TemplateRegex.fullRange(of: text)
        let currency = principalCurrency ?? TemplateRegex.detectCurrency(in: text, alreadyNormalized: true)

        // The fee leg must be explicitly labelled (fee / charge / markup / commission / رسوم / عمولة).
        // Without an explicit fee word we do NOT treat a second number as a fee — a balance or a date
        // figure must never be mistaken for one.
        guard let feeRaw = TemplateRegex.firstGroup(
            in: text, range: range,
            pattern: #"\#(Self.feeMarkerPattern)\s*:?\s*(?:\#(Self.anyCurrencyToken)\s+)?\#(TemplateRegex.amountBody)"#)
        else { return nil }

        // The principal is the first currency-tagged amount that is NOT the fee figure. Use the
        // primary "used for / amount" anchors first, then fall back to the first currency amount.
        let principalRaw = TemplateRegex.firstGroup(
            in: text, range: range,
            pattern: #"(?:used for|amount|purchase|spent|بمبلغ|مبلغ)\s+(?:\#(Self.anyCurrencyToken)\s+)?\#(TemplateRegex.amountBody)"#)
            ?? TemplateRegex.firstGroup(
                in: text, range: range,
                pattern: #"\#(Self.anyCurrencyToken)\s+\#(TemplateRegex.amountBody)"#)

        // MA-05: ambiguous-comma guard on both legs before stripping.
        guard let principalRaw,
              TemplateRegex.commaGroupingIsUnambiguous(principalRaw),
              TemplateRegex.commaGroupingIsUnambiguous(feeRaw),
              let principal = try? Money(decimalString: principalRaw.replacingOccurrences(of: ",", with: ""),
                                         currency: currency),
              let fee = try? Money(decimalString: feeRaw.replacingOccurrences(of: ",", with: ""),
                                   currency: currency)
        else { return nil }

        // A zero "fee" or a fee equal to the principal (a mis-parse where the same number was caught
        // twice) is not a meaningful fee split — fall through to the single-amount path.
        guard !fee.isZero, fee.amountMinor != principal.amountMinor else { return nil }

        return ParsedFeeBreakdown(principal: principal, fee: fee)
    }

    /// Explicit fee / markup labels in English and Arabic. Narrow on purpose: only words that genuinely
    /// denote a charge, so an ordinary second amount (balance, instalment count) is never read as a fee.
    static var feeMarkerPattern: String {
        #"(?:\+\s*fee|fee|charge|markup|commission|service\s+charge|رسوم|عمولة|رسم)"#
    }
}
