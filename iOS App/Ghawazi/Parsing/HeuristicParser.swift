// Format-agnostic positional/keyword fallback parser — sits between the rigid bank templates and AI.
import Foundation

/// A deterministic, **format-agnostic** parser that runs when no bank `BankTemplate` recognised a
/// message, **before** the (premium) AI extractor. Where a template knows one bank's exact layout,
/// this knows none — it extracts each field by a positional/keyword heuristic that holds across most
/// Oman bank SMS, so a drifted or not-yet-templated message still becomes a (reviewable) transaction
/// without spending an AI call. Pure, offline, stateless — part of the deterministic tier.
///
/// Heuristics (applied to the `TemplateRegex.normalize`d text — so Arabic-Indic digits, `ر.ع`, RTL
/// marks are already folded):
///   - **direction** — keyword scan: سحب/خصم/`debited`/`transferred to`/`withdrawn` → debit;
///     إيداع/`credited`/`transferred from`/`deposited` → credit; a refund/reversal — predicative forms
///     only (`refunded`/`refund of`/`reversed`/`reversal of`/تم استرداد/تم عكس, A-1) — → credit even when
///     the wording echoes "debit" (ACC-10); a bare تحويل/`transferred`
///     resolved by word-bounded directional context (`transferred from`/`من حساب` →credit vs
///     `transferred to`/`إلى حساب` →debit, ACC-15), with `to your account`/`الى حسابك` (the possessive)
///     read as an incoming credit; when every verb tier stays silent, **secondary** word-bounded cues
///     (`purchase`/`withdrawal`/`charged`/`Debit Alert`/شراء/سداد → debit;
///     `received`/`salary`/`deposit`/`Credit Alert`/راتب/استلام → credit) resolve the sign last. A
///     declined/failed marker ⇒ `nil` (not money that moved). No keyword ⇒ not a transaction ⇒ `nil`.
///   - **amount** — a **labelled** amount first (`Amount: 5.500`/`المبلغ: 5.000` — the bank's own label
///     beats position), else the **first** decimal number (`25.500`), else a currency-/keyword-adjacent
///     whole number when the message carries none (`OMR 50 debited`, ACC-01).
///   - **balance** — the **last** decimal number (when there is more than one).
///   - **date** — the **first** numeric slash/dash date (Omani `dd/MM/yyyy` / `dd-MM-yyyy`), ISO
///     `yyyy-MM-dd`, or month-name date (`16 JUN 2026`, `16-Jun-26`, `JUN 16, 2026`, year-less
///     `16 JUN` re-anchored to the current era), combined with…
///   - **time** — the **first** colon time (`HH:mm[:ss]`).
///   - **account/card** — a number preceded by `a/c`/`account`/`card`/`حساب`/`بطاقة`, else a masked
///     digit run (the kind that is none of the above styles).
///   - **merchant** — text after `at`/`by`/`in`/`في`, else the longest ALL-CAPS run.
///
/// LP-6: the parse is `nil` only when **neither** an amount **nor** a direction could be recovered —
/// everything else (a missing date, merchant, account, or balance) still becomes a `ParseResult` with
/// `missingFields` populated, so a message this weak is a reviewable partial, not a silent drop
/// (docs/Plans/2026-07-27-layered-parser-spec.md §4, L4). Direction/amount/date are still the three
/// fields `ParsedFieldKind.required` names (the same trio a template must produce) — `hasRequiredFields`
/// is `false` until all three are present — but their absence here routes to review, not to AI. Results
/// are emitted at **medium** confidence or lower (never above a known template's), so the pipeline
/// always keeps a heuristic guess inspectable.
public struct HeuristicParser: Sendable {

    public init() {}

    /// Heuristic results are medium confidence: good enough to record and query, but always inspectable
    /// (a heuristic is a structural guess, not a known layout).
    static let confidence = Confidence(level: .medium, score: 0.6)

    public func parse(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
        let text = TemplateRegex.normalize(rawMessage)
        // Fold the whole message **once** (PERF-13) for every keyword scan instead of re-folding it per
        // keyword inside `contains`. `direction`/`isDeclined` take the pre-folded text.
        let folded = TemplateRegex.foldArabicForMatch(text)
        return parse(rawMessage: rawMessage, senderId: senderId, source: source,
                     normalizedText: text, foldedText: folded)
    }

    /// PERF-7/PERF-110: parse from a **pre-computed** normalized + folded context. When the generic tier
    /// runs first and then declines, it already normalized + folded the same message; this entry point
    /// lets it (and any future caller) hand that context in so the heuristic doesn't re-normalize,
    /// re-fold, and re-blank the dates a second time. `normalizedText` must be `TemplateRegex.normalize`d
    /// and `foldedText` its `foldArabicForMatch`, so results are byte-for-byte identical to the
    /// self-contained `parse` above.
    ///
    /// LP-6: the layered path (L1–L4, docs/Plans/2026-07-27-layered-parser-spec.md) is now the only
    /// parse path — the pre-layered flat pass (`parseLegacy`) and the `layeredParser` feature flag that
    /// used to choose between them were removed once the parity harness proved the layered rewrite a
    /// safe, strictly-better replacement (spec §9, step 6). **Both of these two public signatures are
    /// frozen** — the spec's §7.1/§10 promise that no caller of `HeuristicParser.parse` needs to change.
    public func parse(rawMessage: String, senderId: String?, source: ImportSource,
                      normalizedText text: String, foldedText folded: String) -> ParseResult? {
        parseLayered(rawMessage: rawMessage, senderId: senderId, source: source,
                    normalizedText: text, foldedText: folded)
    }

    /// LP-5: the layered path — L1 (`AnchoredLayer`), L2 (`KeywordLayer`), L3 (`PositionalLayer`), and
    /// L4 (`SalvageLayer`) run in that order, each only filling a field the ones before it left empty
    /// (`LayeredParse.fill…`'s never-overwrite invariant). L4's contract (spec §4): the whole parse is
    /// `nil` **only** when neither an amount nor a direction was recovered by any layer — everything else,
    /// however partial, becomes a `ParseResult` with `missingFields` populated, so a message the classifier
    /// accepted always produces either a transaction or a reviewable partial, never a silent drop.
    ///
    /// LP-6 false-positive fix: `ParsingEngine.parseBeforeAIFallback` already gates every fuzzy tier
    /// (including this one) on `MessageClassifier.isLikelyNonTransaction` before it ever calls in here —
    /// but `HeuristicParser.parse` is a public entry point callable directly (as this file's own doc
    /// comment on `parse` notes), bypassing that upstream gate entirely. L4's contract below is loose
    /// (amount OR direction, no date requirement), so a promo message with no genuine transaction can
    /// still resolve a secondary-debit cue (e.g. شراء) and a bare figure into a reviewable "transaction"
    /// out of pure marketing copy: "اربح حتى 5.000 ر.ع عند الشراء" ("win up to 5.000 OMR when you
    /// purchase"). Re-run the same classifier defensively here so this parser is safe to call standalone,
    /// not merely safe behind `ParsingEngine`'s gate.
    private func parseLayered(rawMessage: String, senderId: String?, source: ImportSource,
                              normalizedText text: String, foldedText folded: String) -> ParseResult? {
        if MessageClassifier.isLikelyNonTransaction(folded: folded) { return nil }

        let dateBlanked = Self.dateBlanked(text)
        let context = ParseContext(raw: rawMessage, normalized: text, folded: folded,
                                   dateBlanked: dateBlanked, senderId: senderId,
                                   resolvedBankId: nil)   // HeuristicParser has no SenderResolver of its own

        var parse = LayeredParse()
        AnchoredLayer().apply(to: &parse, context: context)
        KeywordLayer().apply(to: &parse, context: context)

        // A-2: a decline cue adjacent to the resolved verb is still a hard stop — `KeywordLayer` signals
        // this by deliberately withholding `direction` rather than filling it. Intercept it here, BEFORE
        // L3/L4 run, so they can't silently resurrect a direction this layer refused to give it.
        if parse.direction == nil {
            if KeywordLayer.declineSuppressesDirection(folded: folded) { return nil }
            // LP-5: no verb existed for the adjacency check above to even run against (so it can never
            // fire), but the message still carries an unconditional decline/failed marker somewhere.
            // Conservative fail-safe for the "no resolvable verb" shape: a directionless "declined" alert
            // must never fall through to L3/L4 and be booked as a reviewable partial when we can't even
            // tell which way the money would have moved. Once `KeywordLayer` DOES resolve a real verb,
            // this branch is skipped and the A-2 adjacency rule above is the sole authority (a distant
            // decline elsewhere becomes `needsDeclineConfirmation`, not a silent drop — spec §4, L2).
            if Self.isDeclined(folded: folded) { return nil }
        }

        PositionalLayer().apply(to: &parse, context: context)
        SalvageLayer().apply(to: &parse, context: context)

        // L4's contract, applied once here after every layer has had its turn.
        guard parse.amount != nil || parse.direction != nil else { return nil }

        // P-09/ACC-33: an amount/balance coincidence (one figure read as both) softens to dropping just
        // the ambiguous balance rather than a hard reject, since L4 must not silently vanish a message
        // that DOES carry a genuine amount or direction merely because one possibly-mislabeled figure
        // happened to equal another.
        var balance = parse.balance
        var missingFields = parse.missingFields
        if let amountValue = parse.amount?.value, let balanceValue = balance?.value, amountValue == balanceValue {
            balance = nil
            missingFields.insert(.balance)
        }

        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: parse.institution?.value,
            importSource: source,
            amount: optionalLayeredField(parse.amount),
            direction: optionalLayeredField(parse.direction),
            date: optionalLayeredField(parse.date),
            merchant: optionalLayeredField(parse.merchant),
            accountRef: optionalLayeredField(parse.accountRef),
            balance: optionalLayeredField(balance),
            // FIX 7(a): `parse.isReversal` (set by `KeywordLayer` on a predicative refund/reversal cue,
            // A-1) previously never reached `ParseResult` — a heuristic-tier refund was stored as an
            // ordinary posted credit instead of a reversal. Mirrors every template's own
            // `isReversal ? .reversed : .posted` (see `GenericBankTemplate.parse`, `BankTemplate.swift`,
            // `MeethaqTemplate`) so the heuristic tier agrees with the precise tiers on reversal semantics.
            status: parse.isReversal ? .reversed : .posted,
            missingFields: missingFields,
            // FIX 7(b): a decline cue seen elsewhere in the message (not adjacent to the resolved verb,
            // which would have withheld direction outright via `declineSuppressesDirection` above) — wire
            // it onto the result so `IngestionService` can route this to review instead of silently
            // trusting a "declined" alert as an ordinary settled transaction (spec §4, L2).
            needsDeclineConfirmation: parse.needsDeclineConfirmation
        )
    }

    // MARK: - Optional-field wrapper (mirrors BankTemplate's, kept local so this stays self-contained)

    /// LP-4: a `parseLayered` field's confidence. `ParseLayer.confidence` is right for L1/L2 (a genuinely
    /// higher-precision layer earned its higher score), but `.positional` is pinned to `Self.confidence`
    /// (0.6, medium) rather than `ParseLayer.positional.score` (0.50).
    ///
    /// LP-5 confirmed (not merely inherited) this is still the right call, not a stale LP-4 placeholder:
    /// `HeuristicParser` has no L1/L2 counterpart for DATE — only L3 (`PositionalLayer`) and L4
    /// (`SalvageLayer`) ever fill it — so on the overwhelming majority of real messages (any with a plain
    /// numeric/ISO **or month-name** date — LP-6 extended L3 to the latter, see `PositionalLayer`'s header
    /// comment) the layered path's REQUIRED date field is `.positional`. `overallConfidence` is the
    /// MIN across the three required fields, so dropping this override to the spec's bare 0.50 would pull
    /// `overallConfidence` for nearly every real fixture below 0.6 (the score every field held under the
    /// pre-LP-6 flat pass, and the floor the now-removed parity harness asserted the layered path must
    /// never drop below — spec §9.2). A side effect: `IngestionService.fieldProvenanceSource`'s
    /// `.positional` case (design decision B) is therefore currently unreachable for a REQUIRED field — a
    /// `.positional`-sourced amount/direction/date shows in the provenance snapshot as the coarser
    /// `"heuristic"` bucket, not `"positional"`, until a future task revisits how review routing scores L3
    /// vs. L2 (out of THIS task's scope: it would change shipped confidence/review-routing behaviour, not
    /// just a display label).
    private func layeredParsedField<T: Codable & Hashable & Sendable>(_ field: LayeredField<T>) -> ParsedField<T> {
        let confidence = field.layer == .positional ? Self.confidence : field.layer.confidence
        return ParsedField(value: field.value, confidence: confidence)
    }

    /// LP-4: an absent `parseLayered` field becomes a `ParsedField` with `value: nil` at zero confidence;
    /// a present one defers to `layeredParsedField(_:)` for how the score is chosen.
    private func optionalLayeredField<T: Codable & Hashable & Sendable>(_ field: LayeredField<T>?) -> ParsedField<T> {
        field.map(layeredParsedField) ?? ParsedField(value: nil, confidence: Confidence(level: .low, score: 0))
    }

    // MARK: - Direction (keyword classification)

    /// Money-in / money-out cues, **word-bounded regex** (M-1) — not bare substrings — so a cue only
    /// matches a real, standalone occurrence of the word, never a fragment inside an unrelated longer
    /// word. Arabic prefixed particles attach to the next word with **no space**
    /// ("والخصم"/"الخصم" = و/ال + خصم), so ICU's `\b` alone would either miss the attached form or (with
    /// a bare substring) match too eagerly; the credit/debit roots tolerate the attached `ال` (the)
    /// proclitic explicitly (`(?:ال)?خصم`) — the one prefix real bank wording actually glues onto these
    /// roots — rather than dropping word-boundary discipline altogether. A message that trips *both* (or
    /// neither) side is ambiguous and yields `nil` — better no guess than a wrong sign.
    // Internal (not private), matching `standingOrderKeywords`, so `CueMatchingDisciplineTests` (M-1) can
    // enumerate every list directly and assert none of them matches inside a longer, unrelated word.
    static let creditPatterns = [
        #"\bcredited\b"#, #"\btransferred\s+from\b"#, #"\bdeposited\b"#, #"\b(?:ال)?إيداع\b"#
    ].map(TemplateRegex.foldArabicForMatch)
    static let debitPatterns = [
        #"\bdebited\b"#, #"\btransferred\s+to\b"#, #"\bwithdrawn\b"#,
        #"\b(?:ال)?سحب\b"#, #"\b(?:ال)?خصم\b"#
    ].map(TemplateRegex.foldArabicForMatch)

    /// The **primary** movement verbs — the ones a bank prints to state the direction of *this* alert.
    /// Precedence over the softer "transferred to/from" phrases (PARSE-07): a debit alert that names the
    /// *source* account ("debited … transferred from your salary account") carries both a debit verb and
    /// the credit phrase "transferred from"; without this split the two cancel to `nil` and the parse
    /// drops. Only a clash of two *primary* verbs is genuinely ambiguous.
    static let primaryCreditPatterns = [
        #"\bcredited\b"#, #"\bdeposited\b"#, #"\b(?:ال)?إيداع\b"#
    ].map(TemplateRegex.foldArabicForMatch)
    static let primaryDebitPatterns = [
        #"\bdebited\b"#, #"\bwithdrawn\b"#, #"\b(?:ال)?سحب\b"#, #"\b(?:ال)?خصم\b"#
    ].map(TemplateRegex.foldArabicForMatch)

    /// Refund / reversal cues (ACC-10) — money flowing **back** to the account (a credit). A-1: kept to
    /// strictly **predicative** forms ("was refunded", "refund of <amount>", "was reversed") — never the
    /// bare noun "refund"/"استرداد" alone, which is also the header of an unrelated marketing footer
    /// ("Refund policy: 14 days", "Non-refundable booking") or a fee description ("رسوم الاسترداد" — a
    /// refund *fee*, i.e. a debit, not the refund itself) and would otherwise flip a plain debit's sign.
    static let refundPatterns = [
        #"\brefunded\b"#, #"\brefund\s+of\b"#, #"\breversed\b"#, #"\breversal\s+of\b"#,
        #"(?:و)?تم\s*(?:ال)?استرداد"#, #"(?:ال)?استرداد\s*(?:ال)?مبلغ"#,
        #"(?:و)?تم\s*(?:ال)?عكس"#, #"(?:ال)?عكس\s*(?:ال)?عملي"#
    ].map(TemplateRegex.foldArabicForMatch)

    /// Declined / failed / cancelled markers (ACC-10 / A-2): word-bounded (M-1), and guarded against the
    /// two shapes that turned a routine word into a false positive — a merchant **name** that happens to
    /// contain the word ("at CANCELLED FLIGHTS LTD") and a generic noun phrase in a footer instruction
    /// ("To report **a failed** transaction call …") rather than this message's own status ("your
    /// transaction **failed**"/"was **declined**"). Both read as the word directly following
    /// "at"/"by"/"in" (a merchant marker) or "a"/"an" (a generic-noun article) — excluded via negative
    /// lookbehind rather than scanned for anywhere in the message. The Arabic "لم يتم" ("has not been")
    /// is likewise narrowed to the specific transaction-failure verbs it needs to be paired with — bare
    /// "لم يتم" is a routine sentence opener ("لم يتم استلام كشف حسابك؟" — "have you not received your
    /// statement?") with no bearing on this message's own transaction.
    private static let declineGuard = #"(?<!\bat\s)(?<!\bby\s)(?<!\bin\s)(?<!\ba\s)(?<!\ban\s)"#
    static let declinedPatterns: [String] = ([
        #"\bdeclined\b"#, #"\bfailed\b"#, #"\bunsuccessful\b"#,
        #"\bcancelled\b"#, #"\bcanceled\b"#, #"\brejected\b"#
    ].map { declineGuard + $0 } + [
        #"\bفشل\b"#, #"\bرفض\b"#, #"\bملغي\b"#,
        #"لم\s*يتم\s*(?:تنفيذ|إتمام|اتمام|قبول|إكمال|اكمال)"#
    ]).map(TemplateRegex.foldArabicForMatch)

    /// Bare-transfer lead-in markers, pre-folded (PERF-13).
    private static let transferMarkers = ["تحويل", "transferred"].map(TemplateRegex.foldArabicForMatch)
    /// Directional-context probes for a bare transfer, pre-folded so the literal Arabic matches the
    /// folded message (ACC-15). Word-bounded so a bare من/to substring can't flip the sign.
    private static let transferToPatterns = [#"transferred\s+to\b"#, #"\bto\s+(?:a/c|account|card)\b"#,
                                             TemplateRegex.foldArabicForMatch("إلى حساب"),
                                             TemplateRegex.foldArabicForMatch("الى حساب")]
    private static let transferFromPatterns = [#"transferred\s+from\b"#, #"\bfrom\s+(?:a/c|account|card)\b"#,
                                               TemplateRegex.foldArabicForMatch("من حساب")]
    /// A transfer whose destination is **the user's own account** is an incoming credit, not an outgoing
    /// debit — "salary transferred to your account" / "تم تحويل ... الى حسابك". Checked *before* the
    /// generic to-context so the possessive ("your"/حسابك with the ك suffix) overrides the bare
    /// `transferred to` → debit reading, which is only right when the destination is a third party.
    private static let transferToOwnAccountPatterns = [
        #"\bto\s+your\s+(?:a/c|acct|account|card)\b"#,
        TemplateRegex.foldArabicForMatch("إلى حسابك"),
        TemplateRegex.foldArabicForMatch("الى حسابك"),
        TemplateRegex.foldArabicForMatch("لحسابك")
    ]

    /// **Secondary** direction cues — consulted only when no primary verb, no full-set keyword, and no
    /// transfer context resolved the sign. These are softer than the movement verbs (a noun like
    /// "purchase" or a label like "Debit Alert" rather than a verb stating money moved), so they rank
    /// last; but a message that carries *only* them ("POS purchase of OMR 5.000 at SHOP",
    /// "ATM withdrawal", "Debit Alert. Amount: …", "سداد فاتورة") is still a real transaction that the
    /// keyword tiers above silently dropped. Word-bounded regex patterns (not bare substrings) so
    /// "deposit" can never trip `\bpos\b`, and matched over the folded text like every other cue.
    /// The same both-sides-clash ⇒ `nil` policy applies — softer signal, same refusal to guess.
    private static let secondaryDebitPatterns = [
        #"\bpurchase\b"#, #"\bpos\b"#, #"\bspent\b"#, #"\bcharged\b"#, #"\bwithdrawal\b"#,
        #"\bpaid\s+(?:to|at|for)\b"#, #"\bpayment\s+(?:of|to|at)\b"#,
        // 2026-07-31 audit: "used successfully for" is the card-processor wording THREE of the precise
        // templates already trust as an authoritative debit signal (Bank Muscat/Meethaq's shared
        // card-processor alert's "used for", Dhofar's FX-debit-card "has been used at", Thawani's real
        // "used successfully for") — but it was absent from this fallback list, so an unlisted/drifted
        // bank using the same common phrasing silently lost its direction (amount recovered, direction
        // not — never bookable per `IngestionService.makeTransaction`'s amount-AND-direction gate).
        // Scoped to the "successfully" qualifier (not a bare "used at/for") so a restriction/policy
        // notice ("cannot be used for purchases over OMR 500") can't be misread as a debit.
        #"\bused\s+successfully\s+for\b"#,
        // Bare "debit" (e.g. "Debit Alert") — a debit signal on its own, but NOT "debit card" (A-4),
        // which merely names the instrument of a spend and must not itself signal direction (mirrors the
        // `\bcredit\b(?!\s+card)` guard just below — "debit" lacked the same guard its "credit" sibling
        // already had). When a credit verb is present it never gets here (primary tier already resolved).
        #"\bdebit\b(?!\s+card)"#,
        TemplateRegex.foldArabicForMatch("شراء"),    // purchase
        TemplateRegex.foldArabicForMatch("سداد")     // settlement / bill payment
    ]
    private static let secondaryCreditPatterns = [
        #"\breceived\b"#, #"\bsalary\b"#, #"\bdeposit\b"#,
        // Bare "credit" ("Credit Alert") — but NOT "credit card", which names the instrument of a spend.
        #"\bcredit\b(?!\s+card)"#,
        TemplateRegex.foldArabicForMatch("راتب"),     // salary (also matches الراتب / رواتب)
        TemplateRegex.foldArabicForMatch("استلام"),   // receipt (of funds)
        #"\b"# + TemplateRegex.foldArabicForMatch("أضيف") + #"\b"#,   // "أضيف مبلغ …" (was added)
        #"\b"# + TemplateRegex.foldArabicForMatch("إضافة") + #"\b"#   // "تمت إضافة مبلغ …"
    ]

    /// Public entry kept for external callers (CustomTemplate, AIClient): normalizes (strips bidi marks /
    /// NBSP that would split a keyword) then folds, matching `isDeclined(in:)` and `MessageClassifier`
    /// (PARSE-28), so a bidi/NBSP-laced Arabic keyword still matches instead of dropping the whole parse.
    static func direction(in text: String) -> TransactionDirection? {
        direction(folded: TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(text)))
    }

    /// Classify direction over **already-folded** text (PERF-13). Handles refunds/reversals (ACC-10)
    /// and word-bounded transfer to/from (ACC-15).
    static func direction(folded text: String) -> TransactionDirection? {
        // A refund/reversal moves money back to the account — treat as a credit regardless of any
        // embedded "debit"/"reversal of debit" wording, so a reversal is never echoed as a fresh debit.
        if matchesAny(text, refundPatterns) { return .credit }

        // Primary movement verbs take precedence over the softer "transferred to/from" phrases
        // (PARSE-07). A debit alert that names the *source* account ("debited … transferred from your
        // salary account") carries a primary debit verb *and* the credit phrase "transferred from"; the
        // primary verb decides the sign, so this stays a debit instead of collapsing to ambiguous.
        let hasPrimaryCredit = matchesAny(text, primaryCreditPatterns)
        let hasPrimaryDebit  = matchesAny(text, primaryDebitPatterns)
        if hasPrimaryCredit && !hasPrimaryDebit { return .credit }
        if hasPrimaryDebit && !hasPrimaryCredit { return .debit }
        if hasPrimaryCredit && hasPrimaryDebit { return nil }   // two primary verbs clash — refuse to guess

        // No decisive primary verb. A transfer whose stated destination is the user's OWN account
        // ("transferred to your account" / "الى حسابك") is money arriving — resolve it as a credit
        // *before* the full keyword set, whose "transferred to" entry would misread it as a debit.
        if matchesAny(text, transferToOwnAccountPatterns) { return .credit }

        // Fall back to the full keyword sets (which include the softer "transferred to/from"
        // phrases). Both-or-neither ⇒ nil (review), as before.
        let hasCredit = matchesAny(text, creditPatterns)
        let hasDebit  = matchesAny(text, debitPatterns)
        if hasCredit && !hasDebit { return .credit }
        if hasDebit && !hasCredit { return .debit }
        if hasCredit && hasDebit { return nil }   // contradictory — refuse to guess

        // Bare "transfer" (تحويل / transferred) with no debit/credit verb: resolve by *directional
        // context*, not a bare preposition (ACC-15). من/to alone are too common to trust, so we require
        // "transferred from" / "من حساب" for credit and "transferred to" / "إلى" adjacent to a target
        // for debit. Both-or-neither ⇒ nil (review), matching the contradictory-keyword policy above.
        if transferMarkers.contains(where: { text.contains($0) }) {
            let toContext = matchesAny(text, transferToPatterns)
            let fromContext = matchesAny(text, transferFromPatterns)
            if toContext && !fromContext { return .debit }
            if fromContext && !toContext { return .credit }
            return nil   // ambiguous — route to review rather than guess a sign
        }

        // Last resort: the secondary (softer) cues — transaction nouns and alert labels ("purchase",
        // "withdrawal", "Debit Alert", "سداد", "راتب"). Only reached when every stronger tier stayed
        // silent, and held to the same clash policy: both sides ⇒ nil, refuse to guess.
        let hasSecondaryDebit = matchesAny(text, secondaryDebitPatterns)
        let hasSecondaryCredit = matchesAny(text, secondaryCreditPatterns)
        if hasSecondaryDebit && !hasSecondaryCredit { return .debit }
        if hasSecondaryCredit && !hasSecondaryDebit { return .credit }
        return nil
    }

    /// True when the folded message carries a declined/failed/cancelled marker (ACC-10 / A-2).
    static func isDeclined(folded text: String) -> Bool {
        matchesAny(text, declinedPatterns)
    }

    /// True when `rawMessage` (un-normalized) carries a declined/failed marker. Shared with the bank
    /// templates so a decline is recognized identically on the precise and fuzzy paths — one keyword
    /// source, no drift between them.
    static func isDeclined(in rawMessage: String) -> Bool {
        isDeclined(folded: TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(rawMessage)))
    }

    /// True when `rawMessage` carries a refund/reversal marker (money flowing **back** to the account).
    /// Templates use it to stamp `TransactionStatus.reversed` on the resulting credit (ACC-10).
    static func isReversal(in rawMessage: String) -> Bool {
        isReversal(folded: TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(rawMessage)))
    }

    /// True when **already-folded** text carries a refund/reversal marker (PERF-8/PERF-111) — for a
    /// caller (e.g. `GenericBankTemplate.parse`, the card-processor extractor) that already holds the
    /// folded message, so the message isn't normalized+folded a third time. Mirrors `isDeclined(folded:)`.
    static func isReversal(folded text: String) -> Bool {
        matchesAny(text, refundPatterns)
    }

    /// Regex `contains` over already-normalized/folded text (no re-fold), for the directional-context
    /// probes above.
    private static func matchesAny(_ text: String, _ patterns: [String]) -> Bool {
        patterns.contains { TemplateRegex.contains(text, pattern: $0, alreadyNormalized: true) }
    }

    // MARK: - Amount / balance (decimal numbers)

    /// Every decimal-bearing number, in order, with any labelled-balance figure blanked first (MA-02).
    /// `[\d,]` allows thousands separators; `\.\d+` is the fraction (MA-01: unbounded, so `Money`'s own
    /// >3-decimal rejection sees the whole fraction instead of a regex-truncated prefix). A bare `.`
    /// with no following digit (e.g. "APPLE.COM") is not a number, so merchant tokens are not mistaken
    /// for amounts.
    static func decimalNumbers(in text: String, alreadyNormalized: Bool = false) -> [String] {   // PERF-116
        let normalized = alreadyNormalized ? text : TemplateRegex.normalize(text)
        return decimalsExcludingBalance(dateBlanked: dateBlanked(normalized))
    }

    /// MA-02: decimal numbers over already date-blanked (and normalized) text, with any labelled-balance
    /// match (`balanceLabelPattern`) blanked first — so a whole-number amount message ("debited OMR 50.
    /// Avl Bal OMR 1,234.567") can never have the trailing *balance* picked up as `decimals.first` (and
    /// hence the transaction amount) merely because the amount itself carries no decimal point. Safe when
    /// the label pattern doesn't match (nothing blanked, list unchanged) and when `balance(...)`'s own
    /// label search already found the figure directly (the positional `decimals.last` fallback it might
    /// otherwise have used is never consulted in that case).
    private static func decimalsExcludingBalance(dateBlanked text: String) -> [String] {
        // `.caseInsensitive` matters: the label alternation is lowercase but real SMS print "Avl Bal" /
        // "Balance" — a plain `.regularExpression` replace is case-sensitive, so those labels were never
        // blanked and MA-02's protection silently didn't fire for them.
        let withoutBalance = text.replacingOccurrences(of: balanceLabelPattern, with: " ",
                                                       options: [.regularExpression, .caseInsensitive])
        return TemplateRegex.allMatches(in: withoutBalance, pattern: #"\d[\d,]*\.\d+"#, alreadyNormalized: true)
    }

    /// PERF-9/PERF-108: blank dot- and slash/dash-separated dates **once** so a `dd.MM`/`dd/MM/yyyy`
    /// fragment isn't mistaken for a decimal amount/balance or seed an integer amount candidate
    /// (ACC-01 / D4). Both `decimalNumbers` and the no-decimal branch of `amount` ran these two identical
    /// replacements independently; computing it once and threading it removes the double application.
    ///
    /// FIX 7c: blanks with `TemplateRegex.blankMatches` (a same-length run of spaces), NOT
    /// `replacingOccurrences(with: " ")` (a single space regardless of match length) — so
    /// `dateBlanked(text).count == text.count` always, and index `i` in the result is the SAME character
    /// as index `i` in `text`. `PositionalLayer`/`AnchoredLayer` track a field's offset across this
    /// (dateBlanked-derived) text and `context.normalized` interchangeably to enforce their relative-order
    /// constraint; a length-changing blank silently shifted every offset after the blanked span, which is
    /// exactly the coordinate-space bug this fix addresses. Every OTHER caller of `dateBlanked`
    /// (`HeuristicParser.amount`/`balance`/`account`/`decimalsExcludingBalance`, none of which use
    /// positions) is unaffected — only the *content* they see (spaces instead of a date fragment) matters
    /// to them, and that is unchanged.
    static func dateBlanked(_ text: String) -> String {
        var out = text
        out = TemplateRegex.blankMatches(in: out, pattern: #"\b\d{1,2}\.\d{1,2}\.\d{2,4}\b"#)
        out = TemplateRegex.blankMatches(in: out, pattern: #"\b\d{1,2}[/\-]\d{1,2}[/\-]\d{2,4}\b"#)
        // ISO `yyyy-MM-dd` (and `yyyy/MM/dd`) — Alizz/Nizwa alerts use it; blank so its year/day isn't
        // read as the amount by the no-decimal integer branch (PARSE-05).
        out = TemplateRegex.blankMatches(in: out, pattern: #"\b\d{4}[/\-]\d{1,2}[/\-]\d{1,2}\b"#)
        // Month-name dates (`16 JUN 2026`, `16-Jun-26`, `JUN 16, 2026`, year-less `16 JUN`) — now that
        // `date(in:)` parses them, blank them too so the day/year digits can't seed the integer-amount
        // fallback ("debited … on 16 JUN" must not book 16 as the amount) or a fake account run.
        out = TemplateRegex.blankMatches(in: out,
            pattern: #"(?i)\b\d{1,2}[-\s]+\#(monthStem)[a-z]*\.?(?:[-\s,]+\d{2,4}(?!:))?\b"#)
        out = TemplateRegex.blankMatches(in: out,
            pattern: #"(?i)\b\#(monthStem)[a-z]*\.?\s+\d{1,2}(?:\s*,?\s*\d{2,4}(?!:))?\b"#)
        return out
    }

    /// A-3 follow-up: a **length-collapsing** sibling of `dateBlanked`, for the one caller
    /// (`balance(in:...)`'s label search) that needs the date's physical footprint actually shortened,
    /// not just its content masked. `dateBlanked` preserves length (same-length spaces) so
    /// `PositionalLayer`/`AnchoredLayer` offsets stay aligned — but `balanceLabelPattern`'s short, bounded
    /// gap (`{0,8}?`) still has to physically cross whatever sits between the label and the balance
    /// figure, and a same-length-blanked 10-character date ("12/06/2026") is exactly as far to cross as
    /// the original digits were. Collapsing each date match down to a single space (not removing it
    /// outright, which would fuse two words together, e.g. "on" + "is" -> "onis") shortens a short,
    /// adjacent label's reach ("Available balance on <date> is OMR ...") just enough to recover the real
    /// balance, while a longer label phrase with an extra word ("Balance as of <date>: OMR ...") still
    /// correctly fails closed — the gap bound itself is unchanged, only the date's own footprint shrinks.
    /// No caller needs offsets into THIS string (it exists only to feed the label regex), so collapsing
    /// is safe here in a way it would not be for `dateBlanked`.
    private static func dateCollapsedForBalanceLabel(_ text: String) -> String {
        var out = text
        let patterns = [
            #"\b\d{1,2}\.\d{1,2}\.\d{2,4}\b"#,
            #"\b\d{1,2}[/\-]\d{1,2}[/\-]\d{2,4}\b"#,
            #"\b\d{4}[/\-]\d{1,2}[/\-]\d{1,2}\b"#,
            #"(?i)\b\d{1,2}[-\s]+\#(monthStem)[a-z]*\.?(?:[-\s,]+\d{2,4}(?!:))?\b"#,
            #"(?i)\b\#(monthStem)[a-z]*\.?\s+\d{1,2}(?:\s*,?\s*\d{2,4}(?!:))?\b"#
        ]
        for pattern in patterns {
            out = out.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return out
    }

    /// The transaction amount (ACC-01). Prefer the **first decimal** number (the original heuristic);
    /// when the message carries no decimal at all — a whole-rial alert like "OMR 50 debited" — fall back
    /// to the first **integer** that is adjacent to a currency token or an amount keyword, so a bare
    /// year/account/reference number is never mistaken for the amount. Mirrors `TemplateRegex.amountBody`
    /// (which also allows 0 decimals) so the deterministic fallback stops silently dropping whole amounts.
    /// PERF-9/PERF-108: pass `dateBlanked` when the caller already computed the date-blanked text (it is
    /// the same string `decimalNumbers` built), so the no-decimal branch doesn't re-run the two
    /// date-blanking replacements. Omitting it preserves the old self-contained behaviour exactly.
    static func amount(in text: String, decimals: [String], currency: Currency,
                       dateBlanked: String? = nil) -> Money? {
        // A **labelled** amount ("Amount OMR 5.000", "Amount: 5.500", "المبلغ: 5.000") beats the
        // positional first-decimal: the label is the bank's own statement of which figure is the
        // transaction amount, so a reference/ID decimal earlier in the message ("ref 12.345 …
        // Amount OMR 5.000") can no longer be booked as the amount just for coming first. Searched over
        // the date-blanked text so a `dd.MM.yyyy` fragment after the label can't be captured. Messages
        // with no amount label are untouched — the positional heuristics below behave exactly as before.
        // Blank any *balance*-labelled figure first so "Available amount OMR 100.000" (a balance
        // statement whose gap happens to contain the word "amount") can't be captured as the
        // transaction amount by the label search below.
        let blanked = (dateBlanked ?? Self.dateBlanked(text))
            .replacingOccurrences(of: balanceLabelPattern, with: " ",
                                  options: [.regularExpression, .caseInsensitive])
        if let labeled = TemplateRegex.firstGroup(in: blanked, pattern: amountLabelPattern,
                                                  alreadyNormalized: true) {
            return money(labeled, currency: currency)
        }

        // MA-07: a decimal number IS present but doesn't parse (e.g. rejected by the comma-grouping
        // guard, or genuinely malformed) — don't silently fall through to the integer fallback below,
        // which could misread a different, unrelated number as the amount. Route to review (nil) instead.
        if let first = decimals.first { return money(first, currency: currency) }

        // No decimal present: look for a currency-/keyword-adjacent whole number. The currency token or
        // an amount verb must sit immediately beside the integer so a standalone "...2026..." is ignored.
        // Blank masked account/card runs (any run carrying `X`/`*`) and very-long pure-digit runs (≥7
        // digits — longer than any realistic whole-rial figure, so a PAN/reference isn't read as the
        // amount, PARSE-09) before the integer capture. Short pure-digit runs are left intact so a genuine
        // whole amount ("OMR 50000") still matches.
        let cleaned = (dateBlanked ?? Self.dateBlanked(text))
            .replacingOccurrences(of: #"\b[0-9Xx\*]*[Xx\*][0-9Xx\*]*\b"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\b\d{7,}\b"#, with: " ", options: .regularExpression)
        let cur = TemplateRegex.omr   // OMR spellings; foreign currency whole-number alerts are rare
        let isoCur = TemplateRegex.foreignISO
        // P-09: the last pattern is keyword-anchored, not currency-anchored — the weakest of the four,
        // since a 4-6 digit reference/ID can sit within the 6-char gap after a keyword. Bound it to a
        // plausible whole-rial amount (≤5 digits) so it can't book a reference number as the amount; the
        // three currency-anchored patterns above are unrestricted.
        let keywordOnlyPattern = #"(?:debited|credited|withdrawn|deposited|amount|refund(?:ed)?)\D{0,6}?([\d,]+)\b"#
        let patterns = [
            #"\#(cur)\s+([\d,]+)\b"#, #"\#(isoCur)\s+([\d,]+)\b"#,   // "OMR 50", "USD 50"
            #"([\d,]+)\s+\#(cur)\b"#, #"([\d,]+)\s+\#(isoCur)\b"#,   // "50 OMR"
            keywordOnlyPattern
        ]
        for pattern in patterns {
            guard let raw = TemplateRegex.firstGroup(in: cleaned, pattern: pattern, alreadyNormalized: true) else { continue }
            if pattern == keywordOnlyPattern, raw.filter(\.isNumber).count > 5 { continue }
            if let money = money(raw, currency: currency) { return money }
        }
        return nil
    }

    /// MA-05: gate the comma strip on `commaGroupingIsUnambiguous` — an ambiguous comma (`1,50`, a
    /// locale decimal comma; `1,2345`, mis-grouped digits) must be rejected (`nil`) rather than silently
    /// stripped into a 100×-wrong value (SEC-339 parity with `TemplateRegex.money`).
    private static func money(_ raw: String, currency: Currency = .omr) -> Money? {
        guard TemplateRegex.commaGroupingIsUnambiguous(raw) else { return nil }
        return try? Money(decimalString: raw.replacingOccurrences(of: ",", with: ""), currency: currency)
    }

    // MARK: - Currency detection (v0.13.7)

    /// The message's currency, detected from an ISO code (word-bounded, so SARAH ≠ SAR), a symbol
    /// (€ £ $), or an Arabic currency mark. Defaults to OMR — the launch market — which also covers an
    /// explicit "OMR"/"ر.ع"/"RO". The scale comes from `Currency`'s table, so a 2-decimal currency is
    /// never parsed with OMR's 3 decimals.
    static func currency(in text: String, alreadyNormalized: Bool = false) -> Currency {   // PERF-12/116
        // Delegates to the shared detector (ACC-05/ACC-11) so the heuristic, the bank templates, and the
        // AI fallback all resolve currency identically instead of each hardcoding OMR.
        TemplateRegex.detectCurrency(in: text, alreadyNormalized: alreadyNormalized)
    }

    // MARK: - Balance (labeled, then positional)

    /// The post-transaction balance: first a value anchored on a balance label, else the last decimal
    /// (when there is more than one). Anchoring on the label fixes the common "amount and balance
    /// swapped" error when the balance isn't the last number in the message.
    ///
    /// A-3: searched over **date-blanked** text, like every other field extractor (`amount`,
    /// `decimalsExcludingBalance`) — `balance` was previously the one extractor still searching raw text,
    /// so the label's short gap (`{0,8}?`) could reach across a nearby date ("Bal as on 12/06/2026 is OMR
    /// 250.000") and capture a date fragment (the day-of-month) as the balance instead of refusing the
    /// match; a corrupted balance also poisons `balanceLedger.reconcile(parsedBalance:)`, not just the
    /// display value. `dateBlanked` (the shared, length-preserving pass, passed in when the caller already
    /// computed it — mirrors `amount(...)`) stops the wrong capture, but its same-length spaces are still
    /// exactly as far to physically cross as the original date digits were, so the label search itself
    /// additionally runs over `dateCollapsedForBalanceLabel` (shortened, not just masked) — see that
    /// function's doc for why a shortened-but-not-removed date recovers the real figure for a short label
    /// ("Available balance on <date> is OMR ...") while a longer label phrase still fails closed.
    static func balance(in text: String, decimals: [String], currency: Currency,
                        alreadyNormalized: Bool = false, dateBlanked: String? = nil) -> Money? {   // PERF-116
        let normalized = alreadyNormalized ? text : TemplateRegex.normalize(text)
        // The label search runs over a date-COLLAPSED pass of the ORIGINAL text (not the already
        // same-length-blanked `dateBlanked`, whose spaces no longer contain any date-shaped digits for
        // `dateCollapsedForBalanceLabel`'s own patterns to find and shorten).
        let blanked = dateCollapsedForBalanceLabel(normalized)
        if let labeled = TemplateRegex.firstGroup(in: blanked, pattern: balanceLabelPattern,
                                                  alreadyNormalized: true),
           let money = money(labeled, currency: currency) {
            return money
        }
        return decimals.count > 1 ? money(decimals[decimals.count - 1], currency: currency) : nil
    }

    /// A balance label (Latin word-bounded so "global" can't match "bal") followed, within a short
    /// window, by the balance amount. Covers English + Arabic ("الرصيد"/"رصيد"/"المتاح"/"متاح").
    ///
    /// Tightened (ACC-14): the gap forbids digits (`[^\d…]…`) so a lazy run can no longer skip an
    /// intervening *number* and latch onto an unrelated one, and it requires an optional `:` or a currency
    /// token (OMR/RO/ر.ع) immediately before the amount — the same anchoring the bank templates use for
    /// "Avl Bal OMR" — so the captured number is genuinely the labelled balance.
    ///
    /// A-3: the gap also forbids `/` and `-` — belt-and-suspenders alongside `balance(...)` now searching
    /// date-blanked text: a date fragment that somehow reaches here (a caller bypassing the date-blank,
    /// or a date shape `dateBlanked` doesn't cover) still can't be crossed by the gap, so the match fails
    /// closed (no balance) instead of silently capturing part of the date.
    ///
    /// PARSE-22: the gap no longer forbids `\n`. A wrapped SMS prints the label on one line and the
    /// balance on the next ("رصيد\n1,234.500" / "Available balance\nOMR 100.000"); the old `[^\d\n]` gap
    /// couldn't cross the wrap, so the balance was lost. Re-allowing the newline is safe because the
    /// **digit exclusion** (can't cross an intervening number) and the **`{0,8}?` length bound** (can't
    /// reach a number more than a short window away) still block a lazy run from skipping to an unrelated
    /// number on a later line — those, not the newline ban, are the anti-skip guarantee. On single-line
    /// SMS (no `\n` present) `[^\d/\-]` is byte-for-byte identical to the old `[^\d\n]` minus `/`/`-`, so
    /// anchored same-line captures are unchanged; only genuinely wrapped messages gain a capture.
    static let balanceLabelPattern =
        #"\b(?:bal(?:ance)?|avail(?:able)?|الرصيد|رصيد|المتاح|متاح)\s*:?\s*[^\d/\-]{0,8}?(?:\#(TemplateRegex.omr)\s*)?([\d,]+(?:\.\d{1,3})?)"#

    /// An **amount label** followed (within an optional "of", colon, and currency token) by the figure —
    /// "Amount OMR 5.000", "Amount: 5.500", "amt 2.100", "المبلغ: 5.000", "بمبلغ 7.000 ر.ع". The bank's
    /// own label is a stronger signal than position, so `amount(...)` consults this before the
    /// first-decimal heuristic. The label must sit directly against the number (only of/colon/currency
    /// between) so "amount debited from a/c 1234" can never capture the account digits.
    static let amountLabelPattern =
        #"(?:\bamount\b|\bamt\b|(?:ال)?مبلغ|بمبلغ|(?:ال)?قيمة|بقيمة)\s*(?:of\s+)?:?\s*(?:\#(TemplateRegex.currencyToken)\s*)?([\d,]+(?:\.\d+)?)"#

    // MARK: - Date (first slash/dash date) + time (first colon time)

    /// PERF-116: pass `alreadyNormalized: true` when the caller (e.g. `CustomTemplate.extract`,
    /// `GenericBankTemplate`) already holds a `normalize`d string, so the capture passes here don't
    /// re-normalize it. Default `false` keeps every existing caller's behaviour unchanged.
    ///
    /// Date families accepted, most-common first (the date is a *required* field, so every family a real
    /// bank prints that this method can't read sinks the whole heuristic parse):
    ///   1. Omani numeric `dd/MM/yyyy` / `dd-MM-yyyy` (2- or 4-digit year) — the dominant SMS form;
    ///   2. ISO `yyyy-MM-dd` / `yyyy/MM/dd` — Alizz/Nizwa-style alerts (previously blanked by
    ///      `dateBlanked` so it couldn't be misread as an amount, but never *parsed* here);
    ///   3. Month-name, day-first — `16 JUN 2026`, `16-Jun-26`, `16 June 2026`, and year-less `16 JUN`
    ///      (re-anchored to the nearest current-era year by `parseDate`, PARSE-04);
    ///   4. Month-name, month-first — `JUN 16, 2026`.
    static func date(in text: String, alreadyNormalized: Bool = false) -> Date? {
        let normalized = alreadyNormalized ? text : TemplateRegex.normalize(text)
        // Capture an optional AM/PM suffix so 12-hour times parse too; uppercase it for POSIX (en_US_POSIX
        // expects "AM"/"PM", not "pm"). Captured once — shared by every date family below.
        let time = TemplateRegex.firstGroup(in: normalized, pattern: #"\b(\d{1,2}:\d{2}(?::\d{2})?\s?(?:[AaPp][Mm])?)\b"#,
                                            alreadyNormalized: true)?.uppercased()

        // 1) Numeric day-first: both `/` and `-` separators (D4): `dd/MM/yyyy` AND `dd-MM-yyyy`.
        if let day = TemplateRegex.firstGroup(in: normalized, pattern: #"\b(\d{1,2}[/\-]\d{1,2}[/\-]\d{2,4})\b"#,
                                              alreadyNormalized: true) {
            // The separator the message actually used drives the format string so the DateFormatter matches.
            let separator: Character = day.contains("-") ? "-" : "/"
            // Pick the year format by the captured year's digit count, so "25/05/26" parses as 2026-era,
            // not year 0026 (which a permissive `yyyy` would yield if tried first).
            let yearDigits = day.split(whereSeparator: { $0 == "/" || $0 == "-" }).last?.count ?? 4
            let dayFmt = "d\(separator)M\(separator)" + (yearDigits <= 2 ? "yy" : "yyyy")
            return dateCombiningTime(day, dateFormats: [dayFmt], time: time)
        }

        // 2) ISO year-first. Cannot be confused with family 1: a 4-digit lead can't start a `\d{1,2}`
        //    match mid-digit-run (no word boundary inside digits), so ordering is safe either way.
        if let day = TemplateRegex.firstGroup(in: normalized, pattern: #"\b(\d{4}[/\-]\d{1,2}[/\-]\d{1,2})\b"#,
                                              alreadyNormalized: true) {
            let separator: Character = day.contains("-") ? "-" : "/"
            return dateCombiningTime(day, dateFormats: ["yyyy\(separator)M\(separator)d"], time: time)
        }

        // 3) Month-name, day-first — `16 JUN 2026`, `16-Jun-26`, `16 June 2026`, year-less `16 JUN`.
        //    `[a-z]*` after the 3-letter stem absorbs the full names (June, September, …); the trailing
        //    year is optional so a year-less alert still parses (re-anchored by `parseDate`, PARSE-04).
        if let token = TemplateRegex.firstGroup(
            in: normalized,
            // `(?!:)` after the optional year: a digit run followed by `:` is the TIME's hour
            // ("19 JUN 10:00"), not a year — without the guard it would parse as year 2010.
            pattern: #"\b(\d{1,2}[-\s]+\#(Self.monthStem)[a-z]*\.?(?:[-\s,]+\d{2,4}(?!:))?)\b"#,
            alreadyNormalized: true
        ) {
            let cleaned = token.replacingOccurrences(of: ",", with: " ")
            return dateCombiningTime(cleaned, dateFormats: Self.monthNameFormats(token: cleaned, dayFirst: true),
                                     time: time)
        }

        // 4) Month-name, month-first — `JUN 16, 2026`. Commas are folded to spaces before parsing so a
        //    single comma-free format set covers both `JUN 16 2026` and `JUN 16, 2026`.
        if let token = TemplateRegex.firstGroup(
            in: normalized,
            pattern: #"\b(\#(Self.monthStem)[a-z]*\.?\s+\d{1,2}(?:\s*,?\s*\d{2,4}(?!:))?)\b"#,
            alreadyNormalized: true
        ) {
            let cleaned = token.replacingOccurrences(of: ",", with: " ")
            return dateCombiningTime(cleaned, dateFormats: Self.monthNameFormats(token: cleaned, dayFirst: false),
                                     time: time)
        }
        return nil
    }

    /// The English month-name stem alternation shared by the month-name date captures and
    /// `dateBlanked`'s month-name blanking — one source, no drift between "parse it" and "don't
    /// mistake it for an amount". Not `private` (mirrors `accountLabelPattern`'s reasoning above) so
    /// `PositionalLayer` (L3) can build the identical month-name candidate patterns instead of a second,
    /// driftable copy — LP-6 parity fix: L3 previously modelled only the numeric/ISO date families, so
    /// any month-name-dated message (`19-JUN`, `18-Jun-2026`, …) fell through to `SalvageLayer` for its
    /// REQUIRED date field even though the extraction itself is exactly as reliable as the numeric case.
    static let monthStem = #"(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)"#

    /// Formats for a captured month-name token, chosen by the **year's digit count** (the second digit
    /// run in the token — the first is the day) so `16-Jun-26` parses with `yy` (→ 2026-era), never with
    /// a permissive `yyyy` that would yield year 0026 — the same guard the numeric branch applies.
    /// A token with no year run gets the year-less formats, re-anchored by `parseDate` (PARSE-04).
    /// Not `private` — shared with `PositionalLayer`'s month-name date candidates, same reasoning as
    /// `monthStem` above.
    static func monthNameFormats(token: String, dayFirst: Bool) -> [String] {
        let digitRuns = TemplateRegex.allMatches(in: token, pattern: #"\d+"#, alreadyNormalized: true)
        let yearLen = digitRuns.count >= 2 ? digitRuns[1].count : 0
        if dayFirst {
            if yearLen >= 3 { return ["d MMM yyyy", "d MMMM yyyy", "d-MMM-yyyy", "d-MMMM-yyyy"] }
            if yearLen >= 1 { return ["d MMM yy", "d MMMM yy", "d-MMM-yy", "d-MMMM-yy"] }
            return ["d MMM", "d-MMM", "d MMMM", "d-MMMM"]
        }
        if yearLen >= 3 { return ["MMM d yyyy", "MMMM d yyyy"] }
        if yearLen >= 1 { return ["MMM d yy", "MMMM d yy"] }
        return ["MMM d", "MMMM d"]
    }

    /// Assemble a captured date token with the (optional) captured time and parse it. Each date format
    /// is expanded with the 24-hour and 12-hour time variants when a time is present; without one, the
    /// date-only formats parse directly (midnight fill from the fixed reference — deterministic).
    /// PERF-121: tokens were captured from normalized text, so the assembled string needs no
    /// re-normalize — only the whitespace collapse, which `parseDate` does manually.
    private static func dateCombiningTime(_ dayToken: String, dateFormats: [String], time: String?) -> Date? {
        if let time {
            let withTime = dateFormats.flatMap {
                ["\($0) H:mm:ss", "\($0) H:mm",        // 24-hour (tried first)
                 "\($0) h:mm:ss a", "\($0) h:mm a"]    // 12-hour with AM/PM
            }
            return TemplateRegex.parseDate("\(dayToken) \(time)", formats: withTime, alreadyNormalized: true)
        }
        return TemplateRegex.parseDate(dayToken, formats: dateFormats, alreadyNormalized: true)
    }

    // MARK: - Account / card

    /// A keyword-led account/card number ("a/c 0301…0017", "بطاقة 1234"). Named (not inline) so L1
    /// (`AnchoredLayer`, docs/Plans/2026-07-27-layered-parser-spec.md §4) can reuse the exact pattern
    /// `account(in:)` already searches first, instead of a second, driftable copy.
    static let accountLabelPattern =
        #"(?:a/c|acct|account|card|حساب|بطاقة)\s*(?:no\.?|number|رقم|#)?\s*[:.]?\s*([0-9Xx\*]{3,})"#

    /// Last four digits of the account/card: a keyword-led number first (`a/c 0301…0017` → `0017`),
    /// else a masked digit run (`8306********8306`, `XXXXXX1234`). A masked run is distinctive enough
    /// (amounts/dates/times never contain `X`/`*`) that it won't capture one of those by mistake.
    static func account(in text: String, alreadyNormalized: Bool = false) -> String? {
        if let keyed = TemplateRegex.firstGroup(
            in: text,
            pattern: accountLabelPattern,
            alreadyNormalized: alreadyNormalized
        ) {
            return lastFourDigits(keyed)
        }
        if let masked = TemplateRegex.firstGroup(in: text, pattern: #"\b([0-9Xx\*]*[Xx\*][0-9Xx\*]*\d[0-9Xx\*]*)\b"#,
                                                 alreadyNormalized: alreadyNormalized) {
            return lastFourDigits(masked)
        }
        // Fully-numeric long account/PAN run with no `a/c`/`account` keyword and no mask (PARSE-25), e.g.
        // "account 12345678" split across a line, or a raw statement line. Blank dates and decimal
        // amounts first so a date component or an amount's integer part is never mistaken for the account;
        // ≥6 digits is longer than any date field or plausible whole-rial amount seen bare.
        let blanked = dateBlanked(text)
            .replacingOccurrences(of: #"\d[\d,]*\.\d{1,3}"#, with: " ", options: .regularExpression)
        if let numeric = TemplateRegex.firstGroup(in: blanked, pattern: #"\b(\d{6,})\b"#,
                                                  alreadyNormalized: true) {
            return lastFourDigits(numeric)
        }
        return nil
    }

    private static func lastFourDigits(_ token: String) -> String? {
        let digits = token.filter(\.isNumber)
        guard !digits.isEmpty else { return nil }
        return String(digits.suffix(4))
    }

    // MARK: - Standing-order / scheduled-debit keywords (NF-031)

    /// Explicit standing-order / scheduled-payment markers, **word-bounded regex** (M-1) so a phrase
    /// only matches a standalone occurrence, not a fragment inside a longer word. Kept as **data only**:
    /// the NF-031 `isStandingOrder`/`recurringHint`/`RecurringOriginHint` API that used to sit around this
    /// list had zero callers outside this file (LP-4 audit grep) and was removed; this constant survives
    /// solely because `CueMatchingDisciplineTests` (M-1's regression guard) asserts against it directly —
    /// see docs/Plans/2026-07-27-layered-parser-spec.md §7.1.
    static let standingOrderKeywords: [String] = [
        // English — the printed phrases on a recurring-origin execution alert.
        #"\bstanding order\b"#, #"\bstanding instruction\b"#, #"\bscheduled payment\b"#, #"\bscheduled debit\b"#,
        #"\bscheduled transfer\b"#, #"\bauto debit\b"#, #"\bauto-debit\b"#, #"\bautodebit\b"#, #"\bauto pay\b"#, #"\bautopay\b"#,
        #"\bdirect debit\b"#, #"\brecurring payment\b"#, #"\brecurring debit\b"#, #"\bsubscription payment\b"#,
        #"\binstallment\b"#, #"\binstalment\b"#,
        // Arabic — أمر دائم (standing order), الدفع المجدول/المجدولة (scheduled payment),
        // الخصم التلقائي (auto debit), الخصم المباشر (direct debit), دفعة متكررة (recurring payment),
        // قسط (installment).
        #"\bأمر دائم\b"#, #"\bامر دائم\b"#, #"\bالامر الدائم\b"#, #"\bالأمر الدائم\b"#,
        #"\bدفع مجدول\b"#, #"\bالدفع المجدول\b"#, #"\bدفعة مجدولة\b"#, #"\bمجدول\b"#,
        #"\bخصم تلقائي\b"#, #"\bالخصم التلقائي\b"#, #"\bخصم مباشر\b"#, #"\bالخصم المباشر\b"#,
        #"\bدفعة متكررة\b"#, #"\bاشتراك\b"#, #"\bقسط\b"#, #"\bأقساط\b"#, #"\bاقساط\b"#
    ].map(TemplateRegex.foldArabicForMatch)

    // MARK: - Merchant / beneficiary

    /// Text after `at`/`by`/`in`/`في`, else the longest ALL-CAPS run (which may contain digits/dots),
    /// e.g. `COPPER FERN, LLC GB`, `JUNIPER LOOM ONLINE AE`. The bare currency token `OMR` is
    /// excluded so it is never mistaken for a merchant.
    /// PERF-116: `alreadyNormalized: true` lets a caller holding a `normalize`d string skip the inner
    /// re-normalize. `blankNonMerchant` only replaces tokens with spaces, so its output is still
    /// normalized when its input was — the flag threads safely into the capture passes. Default `false`
    /// preserves every existing caller.
    static func merchant(in text: String, alreadyNormalized: Bool = false) -> String? {
        // PERF-109: blank the message **once** (was blanked twice — once per branch). Both the keyed and
        // keyword-less captures run over the same blanked text.
        let blanked = blankNonMerchant(text)
        // Case-SENSITIVE: the ALL-CAPS shape is the whole signal, so the merchant body must be matched
        // case-sensitively (the `(?i:…)` group keeps only the *keyword* case-insensitive).
        // Run the keyed capture over the blanked text too, so a trailing amount/currency/mask after the
        // merchant ("at MEGA MART OMR 5.000") isn't swallowed into the name.
        if let keyed = TemplateRegex.firstGroup(
            in: blanked,
            pattern: #"(?:\b(?i:at|by|in)\b|في)\s+([A-Z][A-Z0-9 ./&'’,\-]*[A-Z0-9])"#,
            caseSensitive: true,
            alreadyNormalized: alreadyNormalized
        ), hasMerchantLetters(keyed) {
            return keyed.trimmingCharacters(in: .whitespaces)
        }
        // For the keyword-less path, blank out currency tokens, amounts, and masked account/long-digit
        // runs first so an ALL-CAPS currency token ("OMR") can't seed or bridge a run into the amount,
        // then take the longest remaining ALL-CAPS run ("JUNIPER LOOM ONLINE AE").
        let runs = TemplateRegex.allMatches(in: blanked,
                                            pattern: #"[A-Z][A-Z0-9 ./&'’,\-]{2,}[A-Z0-9]"#, caseSensitive: true,
                                            alreadyNormalized: alreadyNormalized)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { hasMerchantLetters($0) }
        return runs.max(by: { $0.count < $1.count })
    }

    /// PERF-109: a candidate captured from `blankNonMerchant`-ed text already has its currency tokens,
    /// amounts, and masked/long-digit runs blanked, so the validity test is a plain letter count — no
    /// need to re-run the 6 blanking regex passes per candidate. (Equivalent to the old `isLikelyMerchant`
    /// because re-blanking already-blanked text is a no-op.)
    private static func hasMerchantLetters(_ candidate: String) -> Bool {
        candidate.filter(\.isLetter).count >= 2
    }

    /// Replace currency tokens, decimal amounts, and masked/long digit runs with spaces — leaving only
    /// the words a merchant name is made of.
    private static func blankNonMerchant(_ text: String) -> String {
        var out = text
        for pattern in [
            #"(?i)\bOMR\b"#, #"(?i)\bRO\.?\b"#, #"(?i)\bR\.?O\.?\b"#, #"ر\.?ع\.?"#,  // currency tokens
            #"\d[\d,]*\.\d{1,3}"#,                                                    // decimal amounts
            #"\b[0-9Xx\*]{4,}\b"#                                                     // masks, long digits, years
        ] {
            out = out.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return out
    }

}
