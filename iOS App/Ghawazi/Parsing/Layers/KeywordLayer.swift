// L2 — keyword-driven direction cascade + decline/reversal signals (docs/Plans/2026-07-27-layered-parser-spec.md §4, L2).
import Foundation

/// Owns direction resolution end-to-end (spec §4, L2) plus the reversal/decline signals threaded onto
/// `LayeredParse`.
///
/// **Deliberately a separate, `arabicCue`-broadened copy** of the cue lists that already live on
/// `HeuristicParser` (`creditPatterns`/`debitPatterns`/`refundPatterns`/…), not a shared reference to
/// them: those statics are a frozen, always-on forwarding shim that seven call sites depend on
/// unconditionally — `GenericBankTemplate`, `CustomTemplate`, `BankTemplate`, three bank templates, and
/// `AIClient` (spec §7.1) — regardless of `HeuristicParser.parse` being invoked at all. Routing every
/// Arabic literal here through `TemplateRegex.arabicCue` (spec §6.1 — tolerates ال/و/ب/ل/ف/ك prefixes, not
/// just the hand-rolled `(?:ال)?` the legacy lists use) genuinely **broadens** what matches; folding that
/// into the shared statics would silently change those seven callers' behaviour too, which must stay
/// byte-identical. This file is where that broadening is scoped to exactly the layered path.
struct KeywordLayer: ParseLayerStage {
    let layer: ParseLayer = .keyword

    func apply(to parse: inout LayeredParse, context: ParseContext) {
        let folded = context.folded

        // A-1: a predicative refund/reversal cue decides direction outright — credit, regardless of any
        // embedded "debit"/"reversal of debit" wording — and is checked before any verb tier.
        if let position = Self.firstMatchPosition(in: folded, patterns: Self.refundPatterns) {
            parse.isReversal = true
            parse.fillDirection(LayeredField(value: .credit, layer: .keyword, position: position))
            return
        }

        guard let verb = Self.resolveDirection(folded: folded) else { return }

        // A-2: a decline cue ADJACENT to the resolved verb (within `declineAdjacencyWindow` chars)
        // withholds direction entirely — mirrors the legacy `isDeclined` gate's silent `nil`. A decline
        // cue found ELSEWHERE in the message only raises `needsDeclineConfirmation`; the parse continues.
        if let declinePosition = Self.nearestMatchPosition(in: folded, patterns: Self.declinedPatterns) {
            if abs(declinePosition - verb.position) <= Self.declineAdjacencyWindow {
                return   // withheld — see `declineSuppressesDirection`, which HeuristicParser consults
            }
            parse.needsDeclineConfirmation = true
        }
        parse.fillDirection(LayeredField(value: verb.direction, layer: .keyword, position: verb.position))
    }

    /// Whether an adjacent decline cue would suppress this message's direction outright (A-2) —
    /// `HeuristicParser.parseLayered` consults this BEFORE its (pre-L4) positional fallback, so that
    /// fallback can't silently resurrect a direction this layer deliberately withheld. Recomputes the same
    /// cascade `apply` runs; kept as a separate pure function (rather than a return value from `apply`,
    /// which the `ParseLayerStage` protocol doesn't have room for) so both call sites share one source of
    /// truth for "near" vs. "elsewhere".
    static func declineSuppressesDirection(folded text: String) -> Bool {
        // A refund/reversal cue always resolves direction on its own (see `apply`), so it can never be
        // "withheld" by a decline — matches `apply`'s early return before the decline check runs at all.
        guard firstMatchPosition(in: text, patterns: refundPatterns) == nil else { return false }
        guard let verb = resolveDirection(folded: text) else { return false }
        guard let declinePosition = nearestMatchPosition(in: text, patterns: declinedPatterns) else { return false }
        return abs(declinePosition - verb.position) <= declineAdjacencyWindow
    }

    /// Match window (characters) within which a decline cue counts as adjacent to the resolved verb
    /// (spec §4, L2 — "within 24 chars").
    private static let declineAdjacencyWindow = 24

    /// Whether ANY direction cue this layer knows about matches somewhere in the text, regardless of
    /// whether `resolveDirection` could reach a clean verdict from it — e.g. a primary-credit AND a
    /// primary-debit cue both present is an ambiguous clash `resolveDirection` correctly refuses, but the
    /// message is still transaction-shaped, just not cleanly directional (the "`debit card` clashes a
    /// salary credit" shape `SalvageLayer`'s header comment describes). Used by L3/L4 to tell a
    /// genuine-but-ambiguous transaction apart from a message with no transaction wording at all (LP-4
    /// parity harness bug: a bare "balance is X" sentence must not be treated as transaction-shaped just
    /// because a number is present).
    static func hasAnyDirectionCue(folded text: String) -> Bool {
        let cues = creditPatterns + debitPatterns + secondaryCreditPatterns + secondaryDebitPatterns
            + refundPatterns + transferMarkers
        return cues.contains { TemplateRegex.contains(text, pattern: $0, alreadyNormalized: true) }
    }

    // MARK: - Direction cascade (mirrors HeuristicParser.direction(folded:) tier-for-tier; Arabic-broadened, position-tracked)

    static func resolveDirection(folded text: String) -> (direction: TransactionDirection, position: Int)? {
        // Primary movement verbs take precedence over the softer "transferred to/from" phrases (PARSE-07).
        let primaryCredit = firstMatchPosition(in: text, patterns: primaryCreditPatterns)
        let primaryDebit = firstMatchPosition(in: text, patterns: primaryDebitPatterns)
        if let c = primaryCredit, primaryDebit == nil { return (.credit, c) }
        if let d = primaryDebit, primaryCredit == nil { return (.debit, d) }
        if primaryCredit != nil, primaryDebit != nil { return nil }   // two primary verbs clash

        // A transfer whose stated destination is the user's OWN account is money arriving — resolved
        // before the full keyword set, whose "transferred to" entry would misread it as a debit.
        if let position = firstMatchPosition(in: text, patterns: transferToOwnAccountPatterns) {
            return (.credit, position)
        }

        let credit = firstMatchPosition(in: text, patterns: creditPatterns)
        let debit = firstMatchPosition(in: text, patterns: debitPatterns)
        if let c = credit, debit == nil { return (.credit, c) }
        if let d = debit, credit == nil { return (.debit, d) }
        if credit != nil, debit != nil { return nil }

        // Bare "transfer" (تحويل / transferred) with no debit/credit verb: resolve by directional context
        // (ACC-15), not a bare preposition. A-11: "from a/c" is a SOURCE marker, not a direction cue, when
        // a "to <beneficiary>" phrase precedes it — i.e. when a `to`-context is ALSO present, the `to`
        // reading wins even though `from` also matched, rather than the two cancelling to ambiguous.
        if let transferPosition = firstMatchPosition(in: text, patterns: transferMarkers) {
            let toContext = firstMatchPosition(in: text, patterns: transferToPatterns)
            let fromContext = firstMatchPosition(in: text, patterns: transferFromPatterns)
            if toContext != nil { return (.debit, transferPosition) }   // A-11: to-context always wins
            if fromContext != nil { return (.credit, transferPosition) }
            return nil
        }

        // Last resort: the secondary (softer) cues — transaction nouns and alert labels.
        let secondaryDebit = firstMatchPosition(in: text, patterns: secondaryDebitPatterns)
        let secondaryCredit = firstMatchPosition(in: text, patterns: secondaryCreditPatterns)
        if let d = secondaryDebit, secondaryCredit == nil { return (.debit, d) }
        if let c = secondaryCredit, secondaryDebit == nil { return (.credit, c) }
        return nil
    }

    // MARK: - Cue lists (Arabic literals routed through TemplateRegex.arabicCue, spec §6.1)

    static let creditPatterns = [
        #"\bcredited\b"#, #"\btransferred\s+from\b"#, #"\bdeposited\b"#, TemplateRegex.arabicCue("إيداع")
    ].map(TemplateRegex.foldArabicForMatch)
    static let debitPatterns = [
        #"\bdebited\b"#, #"\btransferred\s+to\b"#, #"\bwithdrawn\b"#,
        TemplateRegex.arabicCue("سحب"), TemplateRegex.arabicCue("خصم")
    ].map(TemplateRegex.foldArabicForMatch)

    static let primaryCreditPatterns = [
        #"\bcredited\b"#, #"\bdeposited\b"#, TemplateRegex.arabicCue("إيداع")
    ].map(TemplateRegex.foldArabicForMatch)
    static let primaryDebitPatterns = [
        #"\bdebited\b"#, #"\bwithdrawn\b"#, TemplateRegex.arabicCue("سحب"), TemplateRegex.arabicCue("خصم")
    ].map(TemplateRegex.foldArabicForMatch)

    static let refundPatterns = [
        #"\brefunded\b"#, #"\brefund\s+of\b"#, #"\breversed\b"#, #"\breversal\s+of\b"#,
        TemplateRegex.arabicCue("تم") + #"\s*"# + TemplateRegex.arabicCue("استرداد"),
        TemplateRegex.arabicCue("استرداد") + #"\s*"# + TemplateRegex.arabicCue("مبلغ"),
        TemplateRegex.arabicCue("تم") + #"\s*"# + TemplateRegex.arabicCue("عكس"),
        TemplateRegex.arabicCue("عكس") + #"\s*"# + TemplateRegex.arabicCue("عملي")
    ].map(TemplateRegex.foldArabicForMatch)

    private static let declineGuard = #"(?<!\bat\s)(?<!\bby\s)(?<!\bin\s)(?<!\ba\s)(?<!\ban\s)"#
    static let declinedPatterns: [String] = ([
        #"\bdeclined\b"#, #"\bfailed\b"#, #"\bunsuccessful\b"#,
        #"\bcancelled\b"#, #"\bcanceled\b"#, #"\brejected\b"#
    ].map { declineGuard + $0 } + [
        TemplateRegex.arabicCue("فشل"), TemplateRegex.arabicCue("رفض"), TemplateRegex.arabicCue("ملغي"),
        #"لم\s*يتم\s*(?:تنفيذ|إتمام|اتمام|قبول|إكمال|اكمال)"#
    ]).map(TemplateRegex.foldArabicForMatch)

    static let transferMarkers = [
        #"\btransferred\b"#, TemplateRegex.arabicCue("تحويل")
    ].map(TemplateRegex.foldArabicForMatch)
    static let transferToPatterns = [
        #"transferred\s+to\b"#, #"\bto\s+(?:a/c|account|card)\b"#,
        #"الى\s*"# + TemplateRegex.arabicCue("حساب"), #"إلى\s*"# + TemplateRegex.arabicCue("حساب")
    ].map(TemplateRegex.foldArabicForMatch)
    static let transferFromPatterns = [
        #"transferred\s+from\b"#, #"\bfrom\s+(?:a/c|account|card)\b"#,
        #"من\s*"# + TemplateRegex.arabicCue("حساب")
    ].map(TemplateRegex.foldArabicForMatch)
    static let transferToOwnAccountPatterns = [
        #"\bto\s+your\s+(?:a/c|acct|account|card)\b"#,
        "إلى حسابك", "الى حسابك", "لحسابك"
    ].map(TemplateRegex.foldArabicForMatch)

    static let secondaryDebitPatterns = [
        #"\bpurchase\b"#, #"\bpos\b"#, #"\bspent\b"#, #"\bcharged\b"#, #"\bwithdrawal\b"#,
        #"\bpaid\s+(?:to|at|for)\b"#, #"\bpayment\s+(?:of|to|at)\b"#,
        #"\bdebit\b(?!\s+card)"#,
        TemplateRegex.arabicCue("شراء"), TemplateRegex.arabicCue("سداد")
    ].map(TemplateRegex.foldArabicForMatch)
    static let secondaryCreditPatterns = [
        #"\breceived\b"#, #"\bsalary\b"#, #"\bdeposit\b"#, #"\bcredit\b(?!\s+card)"#,
        TemplateRegex.arabicCue("راتب"), TemplateRegex.arabicCue("استلام"),
        TemplateRegex.arabicCue("أضيف"), TemplateRegex.arabicCue("إضافة")
    ].map(TemplateRegex.foldArabicForMatch)

    // MARK: - Position-tracking match helpers (TemplateRegex has boolean `contains`, no position)

    /// The EARLIEST match position across every pattern in `patterns`, or `nil` if none match. Used for
    /// both a single tier's own probe (find the earliest of its several synonyms) and the decline scan.
    private static func firstMatchPosition(in text: String, patterns: [String]) -> Int? {
        var best: Int?
        for pattern in patterns {
            guard let position = matchPosition(in: text, pattern: pattern) else { continue }
            if best == nil || position < best! { best = position }
        }
        return best
    }

    /// Alias kept for call-site clarity where "nearest" (vs. some other reference point) is the intent —
    /// identical to `firstMatchPosition`, since "earliest in the string" is the only ordering `NSRegularExpression` gives us cheaply.
    private static func nearestMatchPosition(in text: String, patterns: [String]) -> Int? {
        firstMatchPosition(in: text, patterns: patterns)
    }

    private static func matchPosition(in text: String, pattern: String) -> Int? {
        guard let regex = TemplateRegex.compiled(pattern, caseSensitive: false) else { return nil }
        let full = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: full) else { return nil }
        return match.range.location
    }
}
