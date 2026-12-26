// On-device, user-taught regex templates — learned from a confirmed example in the parse test-drive.
import Foundation

/// A regex template the **user's own device** learned from one confirmed message (v0.7.9, the test-
/// drive). When the deterministic parser gets a message wrong and AI (or the user) supplies the right
/// fields, `learned(…)` turns that single example into an anchored regex that re-extracts the same
/// shape next time — so a repeat of that template parses deterministically, with no AI call. Stored
/// locally only (`CustomTemplateStore`), never uploaded.
///
/// It learns the two fields a positional heuristic most often gets wrong — the **amount** and the
/// **balance** (anchored on the literal word before each) — plus the **direction** keyword, and reuses
/// the format-agnostic heuristic for date / merchant / account. Tried **before** the built-in bank
/// templates (a per-device override is the most specific signal we have) and emitted at high confidence
/// because the user vouched for it.
public struct CustomTemplate: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    /// When set, the template only applies to messages from this sender (drift-tolerant match).
    public var senderId: String?
    /// Capturing pattern (group 1) for the amount — the learned, distinctive part.
    public var amountPattern: String
    /// Optional capturing pattern (group 1) for the post-transaction balance.
    public var balancePattern: String?
    /// Optional capturing pattern (group 1) for the date, learned from the example's date **format**
    /// (so a `yyyyMMdd` or `dd MMM yyyy` template parses without the heuristic's slash-date assumption).
    /// `dateFormats` are the ordered `DateFormatter` formats to try on the captured token. Both optional
    /// so templates saved before this field still decode.
    public var datePattern: String?
    public var dateFormats: [String]?
    /// Literal keyword whose presence marks the direction (whichever the example used).
    public var debitKeyword: String?
    public var creditKeyword: String?
    /// When the example carried no recognised direction keyword (e.g. a "Card … used for" purchase
    /// alert), the confirmed direction is stored here as the template's constant — most templates only
    /// ever carry one direction. Optional so older saved templates still decode.
    public var defaultDirection: TransactionDirection?
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, senderId: String? = nil, amountPattern: String,
                balancePattern: String? = nil, datePattern: String? = nil, dateFormats: [String]? = nil,
                debitKeyword: String? = nil, creditKeyword: String? = nil,
                defaultDirection: TransactionDirection? = nil, createdAt: Date = Date()) {
        self.id = id; self.name = name; self.senderId = senderId
        self.amountPattern = amountPattern; self.balancePattern = balancePattern
        self.datePattern = datePattern; self.dateFormats = dateFormats
        self.debitKeyword = debitKeyword; self.creditKeyword = creditKeyword
        self.defaultDirection = defaultDirection; self.createdAt = createdAt
    }

    // MARK: - SEC-334/335: bound user-authored regex

    /// Max length of any single user-authored pattern. Learned/anchored patterns are short; a very long
    /// hand-authored pattern is the main lever for a catastrophic-backtracking (ReDoS) blow-up.
    public static let maxPatternLength = 400

    /// Max input length any custom pattern is ever run against (defense-in-depth, mirrors ParsingEngine's
    /// SEC-332 cap so the sandbox path — which calls `extract` directly — is bounded too).
    static let maxExtractInputLength = 20_000

    /// Heuristic guard against the classic ReDoS shape: a quantified group whose body is itself quantified
    /// (e.g. `(a+)+`, `(\d*)*`, `(x+)*`). Not a full analyzer, but it catches the constructs that turn a
    /// linear match into exponential backtracking. Combined with the length + input caps this bounds cost.
    ///
    /// P-04: extended with two more nested-quantifier shapes beyond the original `+`/`*` body check:
    ///   - **braced-quantifier nesting** — `(x{2,}){3,}`, `(\d{1,}){2,}` — the same exponential shape
    ///     spelled with `{n,}` instead of `+`/`*`;
    ///   - **quantified alternation** — `(a|aa)+`, `(x|xx)*` — overlapping alternatives quantified
    ///     outside. Full overlap analysis is out of scope for a heuristic; a learned/user-authored
    ///     amount/balance/date pattern never legitimately needs a quantified alternation group, so any
    ///     such group is conservatively flagged.
    static func looksCatastrophic(_ pattern: String) -> Bool {
        // A ')' immediately (optionally via a group-close) followed by a quantifier, where the group body
        // contained a quantifier. Match `([...]*|+...)` then `+`/`*`/`{...}` right after the ')'.
        let nestedQuantifier = try? NSRegularExpression(pattern: #"\([^()]*[+*][^()]*\)\s*[+*{]"#)
        // P-04: a quantified group whose body contains an open-ended brace quantifier.
        let bracedQuantifier = try? NSRegularExpression(pattern: #"\([^()]*\{\d*,\d*\}[^()]*\)\s*[+*{]"#)
        // P-04: an alternation group quantified outside.
        let quantifiedAlternation = try? NSRegularExpression(pattern: #"\([^()]*\|[^()]*\)\s*[+*{]"#)
        let range = NSRange(pattern.startIndex..., in: pattern)
        for redos in [nestedQuantifier, bracedQuantifier, quantifiedAlternation] {
            if redos?.firstMatch(in: pattern, range: range) != nil { return true }
        }
        return false
    }

    /// True when a single pattern is safe to compile + run: non-empty, within the length cap, and free of
    /// the catastrophic nested-quantifier shape.
    public static func isPatternSafe(_ pattern: String?) -> Bool {
        guard let pattern, !pattern.isEmpty else { return true }   // nil/absent optional patterns are fine
        guard pattern.count <= maxPatternLength else { return false }
        return !looksCatastrophic(pattern)
    }

    /// True when every user-authored pattern on this template passes `isPatternSafe`. The store refuses to
    /// persist a template that fails this, and the sandbox refuses to run one, so an unsafe pattern never
    /// reaches the parsing hot path.
    public var hasSafePatterns: Bool {
        Self.isPatternSafe(amountPattern)
            && Self.isPatternSafe(balancePattern)
            && Self.isPatternSafe(datePattern)
    }

    /// The fields a user/AI confirmed for an example message — the input the learner generalizes from.
    public struct Confirmed: Equatable, Sendable {
        public var amountText: String          // the amount as it appears, e.g. "6.325"
        public var direction: TransactionDirection
        public var balanceText: String?        // the balance as it appears, e.g. "98.475"
        public init(amountText: String, direction: TransactionDirection, balanceText: String? = nil) {
            self.amountText = amountText; self.direction = direction; self.balanceText = balanceText
        }
    }

    // MARK: - Learning

    /// Build a template from one confirmed example: anchor the amount (and balance) on the literal word
    /// before it so the same layout re-extracts next time. Returns `nil` if the amount can't be located.
    public static func learned(name: String, senderId: String?, rawMessage: String, confirmed: Confirmed) -> CustomTemplate? {
        let text = TemplateRegex.normalize(rawMessage)
        guard let amountPattern = anchoredAmountPattern(forValue: confirmed.amountText, in: text) else { return nil }
        let learnedDate = learnedDatePattern(in: text)   // auto-detect the example's date format
        let keyword = directionKeyword(in: text, for: confirmed.direction)
        // Drop a balance pattern that came out identical to the amount's (no anchor on either) so a
        // learned balance can never silently mirror the amount.
        let learnedBalance = confirmed.balanceText.flatMap { anchoredAmountPattern(forValue: $0, in: text) }
        return CustomTemplate(
            name: name,
            senderId: senderId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            amountPattern: amountPattern,
            balancePattern: learnedBalance == amountPattern ? nil : learnedBalance,
            datePattern: learnedDate?.pattern,
            dateFormats: learnedDate?.formats,
            debitKeyword: confirmed.direction == .debit ? keyword : nil,
            creditKeyword: confirmed.direction == .credit ? keyword : nil,
            // No recognised keyword in the example → fix the direction to the confirmed one.
            defaultDirection: keyword == nil ? confirmed.direction : nil
        )
    }

    /// Date shapes, most-specific first, paired with the `DateFormatter` formats to parse them. The
    /// learner auto-detects which shape the example used and stores it, so a repeat of that template
    /// parses its date without assuming the heuristic's slash format.
    static let dateShapes: [(body: String, formats: [String])] = [
        (#"\d{1,2}/\d{1,2}/\d{2,4}\s+\d{1,2}:\d{2}:\d{2}"#, ["d/M/yyyy H:mm:ss", "d/M/yy H:mm:ss"]),
        (#"\d{1,2}/\d{1,2}/\d{2,4}\s+\d{1,2}:\d{2}"#,       ["d/M/yyyy H:mm", "d/M/yy H:mm"]),
        (#"\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}"#,         ["yyyy-MM-dd HH:mm:ss"]),
        (#"\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}"#,               ["yyyy-MM-dd HH:mm"]),
        (#"\d{1,2}\s+[A-Za-z]{3}\s+\d{4}\s+\d{1,2}:\d{2}"#, ["d MMM yyyy H:mm"]),
        (#"\d{1,2}-[A-Za-z]{3}-\d{4}\s+\d{1,2}:\d{2}"#,     ["dd-MMM-yyyy HH:mm"]),
        (#"\d{1,2}[-.]\d{1,2}[-.]\d{2,4}\s+\d{1,2}:\d{2}(?::\d{2})?"#,
                                                            ["dd-MM-yyyy HH:mm:ss", "dd-MM-yyyy HH:mm", "dd.MM.yyyy HH:mm:ss", "dd.MM.yyyy HH:mm"]),
        (#"\d{1,2}/\d{1,2}/\d{2,4}"#,                       ["d/M/yyyy", "d/M/yy"]),
        (#"\d{4}-\d{2}-\d{2}"#,                             ["yyyy-MM-dd"]),
        (#"\d{1,2}\s+[A-Za-z]{3}\s+\d{4}"#,                 ["d MMM yyyy"]),
        (#"\d{1,2}-[A-Za-z]{3}-\d{4}"#,                     ["dd-MMM-yyyy"]),
        (#"\d{1,2}[-.]\d{1,2}[-.]\d{2,4}"#,                 ["dd-MM-yyyy", "dd.MM.yyyy"]),
        (#"\d{8}"#,                                         ["yyyyMMdd"])
    ]

    /// Detect the example's date token and build an anchored capture for it (`<word>\D{0,10}?(<shape>)`),
    /// or `nil` if no known shape is present (extraction then falls back to the heuristic slash date).
    static func learnedDatePattern(in text: String) -> (pattern: String, formats: [String])? {
        for shape in dateShapes {
            guard let token = TemplateRegex.firstGroup(in: text, pattern: "(\(shape.body))") else { continue }
            guard let range = text.range(of: token) else { return ("(\(shape.body))", shape.formats) }
            let anchor = text[..<range.lowerBound].reversed()
                .drop(while: { !$0.isLetter }).prefix(while: { $0.isLetter }).reversed()
            if anchor.count >= 2 {
                return ("\(NSRegularExpression.escapedPattern(for: String(anchor)))\\D{0,10}?(\(shape.body))", shape.formats)
            }
            // A bare 8-digit run is too ambiguous to treat as yyyyMMdd without a label (it could be an
            // account/reference number); skip it rather than risk a mis-detected date.
            if shape.body == #"\d{8}"# { continue }
            return ("(\(shape.body))", shape.formats)
        }
        return nil
    }

    /// Anchor a decimal value on the nearest **semantic** word before it: `<word>\D{0,10}?([\d,]+\.\d{1,3})`.
    /// Currency tokens (OMR/RO/ر.ع) are skipped so the anchor is a real label (`used for`, `Bal`, `خصم`)
    /// — otherwise the amount and balance would both anchor on "OMR" and capture the same number. With no
    /// usable label, fall back to the first decimal by shape.
    static func anchoredAmountPattern(forValue value: String, in text: String) -> String? {
        let shape = #"[\d,]+\.\d{1,3}"#
        guard let range = text.range(of: value) else { return "(\(shape))" }
        var head = Substring(text[..<range.lowerBound])
        for _ in 0..<4 {   // walk back a few words, skipping currency tokens
            let word = String(head.reversed().drop(while: { !$0.isLetter }).prefix(while: { $0.isLetter }).reversed())
            guard word.count >= 2 else { break }
            if !isCurrencyToken(word) {
                return "\(NSRegularExpression.escapedPattern(for: word))\\D{0,10}?(\(shape))"
            }
            guard let wordRange = head.range(of: word, options: .backwards) else { break }
            head = head[..<wordRange.lowerBound]
        }
        return "(\(shape))"
    }

    static func isCurrencyToken(_ word: String) -> Bool {
        ["OMR", "RO", "R", "O", "ر", "ع", "رع"].contains(word.uppercased())
    }

    /// The first direction keyword of the wanted polarity that appears in the message (so the learned
    /// template keys on the exact wording this bank used).
    static func directionKeyword(in text: String, for direction: TransactionDirection) -> String? {
        let keywords = direction == .debit
            ? ["debited", "withdrawn", "سحب", "خصم", "transferred to"]
            : ["credited", "deposited", "إيداع", "transferred from"]
        // PERF-115: match via a folded `contains` (one fold of the text, then plain substring checks)
        // instead of an ICU `range(of:options:.caseInsensitive)` per keyword, which bypasses the
        // compiled-regex cache and does a localized scan each call. The returned keyword is still the
        // original literal (stored on the template); folding only affects *matching* — case-insensitive
        // for Latin (as before) and tolerant of the Arabic letter-variants the message may spell.
        let foldedText = TemplateRegex.foldArabicForMatch(text)
        return keywords.first { foldedText.contains(TemplateRegex.foldArabicForMatch($0)) }
    }

    // MARK: - Extraction

    /// Apply the learned template: the anchored amount + the learned direction keyword (the distinctive
    /// parts), and the format-agnostic heuristic for date / merchant / account. Sender-gated when the
    /// template names a sender.
    ///
    /// - Parameter deadline: P-04 — when supplied, the three user-authored pattern matches (amount /
    ///   balance / date) run through `TemplateRegex.firstGroupBounded`, an interruptible matcher, instead
    ///   of the ordinary uninterruptible one — a hard backstop for a pathological pattern that slipped
    ///   past `looksCatastrophic`. `nil` (the default) preserves the exact prior behaviour; only the
    ///   sandbox (`RegexSandbox`, which re-runs `extract` over up to hundreds of stored messages) opts in.
    public func extract(rawMessage: String, senderId: String?, source: ImportSource, deadline: Date? = nil) -> ParseResult? {
        // SEC-334/335: never run a user-authored pattern that looks catastrophic, and bound the input
        // length before any regex runs (defense-in-depth; also covers the sandbox's direct calls).
        guard hasSafePatterns else { return nil }
        let normalized = TemplateRegex.normalize(rawMessage)
        let text = normalized.count > Self.maxExtractInputLength
            ? String(normalized.prefix(Self.maxExtractInputLength))
            : normalized
        // Only enforce the sender gate when the forward actually carried a sender — a sender-less
        // Shortcut forward is content-matched (like the bank templates), not blocked.
        if let want = self.senderId, let incoming = senderId, !sendersMatch(want, incoming) { return nil }

        // P-04: route through the bounded matcher when a deadline was supplied.
        func firstGroup(_ pattern: String) -> String? {
            if let deadline {
                return TemplateRegex.firstGroupBounded(in: text, pattern: pattern, deadline: deadline, alreadyNormalized: true)
            }
            return TemplateRegex.firstGroup(in: text, pattern: pattern, alreadyNormalized: true)
        }

        // Prefer the learned, anchored amount; only fall back to the bare first-decimal shape if the
        // anchor drifted. Track whether the fallback fired so the amount can be demoted (ACC-33).
        let anchoredAmountText = firstGroup(amountPattern)
        let usedBareFallback = anchoredAmountText == nil
        let bareAmountText = usedBareFallback ? firstGroup(#"([\d,]+\.\d{1,3})"#) : nil
        let amountText = anchoredAmountText ?? bareAmountText

        let balanceText = balancePattern.flatMap { firstGroup($0) }

        // PERF-040: fold the (already-`normalize`d) message **once** here and thread it into direction
        // classification. Previously `direction(in:)` folded `text`, and the `HeuristicParser.direction`
        // fallback inside it folded it a *second* time — so a matched custom template paid two Arabic
        // folds per message on top of the normalize fold. The shared `foldedText` removes both.
        // PERF-116: `text` is already `normalize`d, so the heuristic helpers reuse it (no re-normalize).
        let foldedText = TemplateRegex.foldArabicForMatch(text)
        // P-05: the anchored learned amount didn't match, so this is really the bare-decimal fallback —
        // a heuristic guess, not the precise per-device match this tier is normally trusted for. Refuse
        // it for an OTP/promo so a stray decimal + the template's fixed default direction can't book a
        // marketing message as a transaction just because it arrived from this template's sender.
        if usedBareFallback, MessageClassifier.isLikelyNonTransaction(folded: foldedText) {
            return nil
        }
        // PARSE-26: detect the currency from the message (like the bank templates) instead of hardcoding
        // OMR — a learned template on a foreign-currency merchant otherwise mis-scales the amount 1000x.
        let currency = TemplateRegex.detectCurrency(in: text, alreadyNormalized: true)
        guard let direction = direction(in: text, folded: foldedText),
              let amount = money(amountText, currency: currency),
              let date = learnedDate(in: text, deadline: deadline) ?? HeuristicParser.date(in: text, alreadyNormalized: true) else { return nil }

        // The bare-shape fallback captures the *first* decimal, which in "Bal OMR 100.000 ... 5.000
        // spent" layouts is the balance — recording amount == balance with a phantom large spend
        // (ACC-33). When the fallback's captured token equals the balance token, the amount is
        // unresolved → route to review (the learner already guarded this at save time).
        if usedBareFallback, let balanceText, amountText == balanceText {
            return nil
        }
        // PARSE-18: the guard above only fires when the template carries a learned `balancePattern`.
        // A learned template with no balance pattern can still drift to the bare fallback and grab the
        // *labelled* balance ("Bal OMR 100.000") as the amount — the same ACC-33 hazard, unguarded.
        // When no balance pattern exists, source the balance from the heuristic's labelled-balance
        // capture (empty `decimals` → labelled match only, never a positional last-decimal guess) and
        // reject the parse if the bare-fallback amount equals it.
        if usedBareFallback, balancePattern == nil,
           let labelledBalance = HeuristicParser.balance(in: text, decimals: [], currency: currency,
                                                         alreadyNormalized: true),
           amount == labelledBalance {
            return nil
        }

        let balance = balanceText.flatMap { money($0, currency: currency) }
        // PARSE-10: a partial fraction (fewer fractional digits than the currency's scale, e.g. "OMR 25.5"
        // for a 3-decimal currency) is silently right-padded by `Money` and must route to review — the
        // per-bank/custom template previously bypassed the card-processor's `hasPartialFraction` demotion.
        let partialFraction = amountText.map { TemplateRegex.hasPartialFraction($0, currency: currency) } ?? false
        // High because the user vouched for this template — but only when the learned anchor matched. A
        // drifted anchor that fell back to the bare shape (or a partial-fraction amount) is demoted to
        // medium so it routes to review rather than being trusted at high confidence (ACC-33 / PARSE-10).
        let confidence = (usedBareFallback || partialFraction)
            ? Confidence(level: .medium, score: 0.6)
            : Confidence(level: .high, score: 0.9)

        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: nil,
            importSource: source,
            amount: ParsedField(value: amount, confidence: confidence),
            direction: ParsedField(value: direction, confidence: confidence),
            date: ParsedField(value: date, confidence: confidence),
            merchant: optional(HeuristicParser.merchant(in: text, alreadyNormalized: true)),    // PERF-116
            accountRef: optional(HeuristicParser.account(in: text, alreadyNormalized: true)),   // PERF-116
            balance: optional(balance)
        )
    }

    /// The date via the learned format (if any): capture the token, parse with the learned formats.
    /// P-04: routes through the bounded matcher when `deadline` is supplied (see `extract(...)`).
    private func learnedDate(in text: String, deadline: Date? = nil) -> Date? {
        guard let datePattern, let dateFormats, !dateFormats.isEmpty else { return nil }
        let token: String?
        if let deadline {
            token = TemplateRegex.firstGroupBounded(in: text, pattern: datePattern, deadline: deadline, alreadyNormalized: true)
        } else {
            token = TemplateRegex.firstGroup(in: text, pattern: datePattern, alreadyNormalized: true)
        }
        guard let token else { return nil }
        // PARSE-19: the token is captured from the already-normalized `text`, so skip the redundant
        // re-normalize in `parseDate`. (Every learnable `dateFormats` in `dateShapes` carries a year
        // token, so the year-less/year-2000 fill described in the finding is not reachable here — the
        // learner never stores a year-less format. The generic year-2000 fill for year-less inputs
        // lives in `TemplateRegex.parseDate` and is out of scope for this file.)
        return TemplateRegex.parseDate(token, formats: dateFormats, alreadyNormalized: true)
    }

    private func direction(in text: String) -> TransactionDirection? {
        // PERF-115/PERF-040: fold once, then classify against the shared folded form.
        direction(in: text, folded: TemplateRegex.foldArabicForMatch(text))
    }

    /// PERF-040: classify direction reusing a folded form the caller (`extract`) already computed, so a
    /// matched custom template folds the message **once** rather than here and again in the
    /// `HeuristicParser.direction` fallback. `text` is the normalized message (still needed for the
    /// transfer-context regex probes inside the heuristic); `folded` is `foldArabicForMatch(text)`.
    private func direction(in text: String, folded foldedText: String) -> TransactionDirection? {
        // PERF-115: folded `contains` instead of an ICU case-insensitive `range(of:)` per keyword. Fold
        // the text once; the stored keyword (a learned literal) is folded the same way, so the match is
        // case-insensitive for Latin (unchanged) without the localized ICU scan.
        if let k = debitKeyword, foldedText.contains(TemplateRegex.foldArabicForMatch(k)) { return .debit }
        if let k = creditKeyword, foldedText.contains(TemplateRegex.foldArabicForMatch(k)) { return .credit }
        // Prefer the message's own signal (incl. transfer to/from) over the template's fixed default, so
        // a dual-polarity template doesn't lock every message to one sign. PERF-040: pass the already
        // folded text so the heuristic doesn't re-fold (its `direction(folded:)` overload exists for
        // exactly this case).
        if let viaMessage = HeuristicParser.direction(folded: foldedText) { return viaMessage }
        return defaultDirection
    }

    /// MA-05: gate the comma strip on `commaGroupingIsUnambiguous` — an ambiguous comma is rejected
    /// (`nil`) rather than silently stripped into a 100×-wrong value (SEC-339 parity).
    private func money(_ raw: String?, currency: Currency) -> Money? {
        raw.flatMap { value -> Money? in
            guard TemplateRegex.commaGroupingIsUnambiguous(value) else { return nil }
            return try? Money(decimalString: value.replacingOccurrences(of: ",", with: ""), currency: currency)
        }
    }

    private func optional<T: Codable & Hashable & Sendable>(_ value: T?) -> ParsedField<T> {
        ParsedField(value: value, confidence: value == nil ? Confidence(level: .low, score: 0) : Confidence(level: .high, score: 0.8))
    }

    private func sendersMatch(_ a: String, _ b: String?) -> Bool {
        guard let b else { return false }
        return BankTemplateSender.normalizedKey(a) == BankTemplateSender.normalizedKey(b)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
