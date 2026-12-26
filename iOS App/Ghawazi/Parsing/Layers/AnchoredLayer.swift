// L1 — explicit bank-label anchored extraction (docs/Plans/2026-07-27-layered-parser-spec.md §4, L1).
import Foundation

/// Shared contract every layer of the rewrite conforms to (spec §4, "Layer contracts"). Declared here
/// (not in `LayeredParse.swift`/`ParseLayer.swift`, which LP-3 landed as pure, inert scaffolding) because
/// LP-4 is the first task that actually constructs a layer; `AnchoredLayer` and `KeywordLayer` are its
/// only two conformers today.
protocol ParseLayerStage: Sendable {
    var layer: ParseLayer { get }
    /// Fill only fields still empty in `parse`. Must never overwrite (the `LayeredParse.fill…` methods
    /// enforce this on their own) and must be pure — no network, no clock beyond what `context` already
    /// carries, no AI.
    func apply(to parse: inout LayeredParse, context: ParseContext)
}

/// The narrowest, most precise layer: a field counts only when it sits directly against the bank's own
/// printed label with an anchor (`:`, `of`, or a currency token) between label and figure — no positional
/// inference, no unanchored keyword proximity. Reuses the **same** label patterns the (still-shipping)
/// legacy `HeuristicParser` extractors already search first (`amountLabelPattern` / `balanceLabelPattern` /
/// `accountLabelPattern`) — "the bank's own label beats position" is already those functions' first step,
/// so this layer borrows the identical patterns instead of inventing new ones that could quietly diverge
/// from the value the legacy path finds for the same message (the LP-4 parity harness depends on that not
/// happening).
///
/// Direction is deliberately **not** handled here even though the spec's L1 table lists it: `KeywordLayer`
/// (L2) is the sole owner of direction resolution (spec §4, L2 — "Owns direction resolution"). The refund/
/// reversal tier must be checked *before* a bare primary verb ("debited … later reversed") and only L2
/// runs that full cascade; splitting direction across two layers would risk L1 resolving a primary verb
/// before L2 ever gets a chance to check whether a refund/reversal cue outranks it.
struct AnchoredLayer: ParseLayerStage {
    let layer: ParseLayer = .anchored

    func apply(to parse: inout LayeredParse, context: ParseContext) {
        let currency = TemplateRegex.detectCurrency(in: context.normalized, alreadyNormalized: true)

        if parse.amount == nil {
            // Blank any *balance*-labelled figure first, mirroring `HeuristicParser.amount(in:...)`, so
            // "Available amount OMR 100.000" (a balance statement whose gap happens to contain the word
            // "amount") can't be captured as the transaction amount.
            // FIX 7c: `blankMatches` (length-preserving) instead of `replacingOccurrences(with: " ")` —
            // the shrinking blank shifted `position` out of step with `context.dateBlanked`/`normalized`,
            // the coordinate space `PositionalLayer`'s cursor later compares this field's position against.
            let blanked = TemplateRegex.blankMatches(
                in: context.dateBlanked, pattern: HeuristicParser.balanceLabelPattern, caseInsensitive: true)
            if let (raw, position) = Self.firstGroupWithPosition(in: blanked, pattern: HeuristicParser.amountLabelPattern),
               let money = Self.money(raw, currency: currency) {
                // ACC-13/A-7: a partial fraction ("OMR 25.50" in a 3-decimal currency) is silently
                // right-padded by `Money`. Demote to salvage score rather than trust a possibly-truncated
                // amount at anchored confidence, so it still reaches review (spec §4, L1).
                let cleaned = raw.replacingOccurrences(of: ",", with: "")
                let fieldLayer: ParseLayer = TemplateRegex.hasPartialFraction(cleaned, currency: currency) ? .salvage : .anchored
                parse.fillAmount(LayeredField(value: money, layer: fieldLayer, position: position))
            }
        }

        if parse.balance == nil,
           let (raw, position) = Self.firstGroupWithPosition(in: context.dateBlanked, pattern: HeuristicParser.balanceLabelPattern),
           let money = Self.money(raw, currency: currency) {
            let cleaned = raw.replacingOccurrences(of: ",", with: "")
            let fieldLayer: ParseLayer = TemplateRegex.hasPartialFraction(cleaned, currency: currency) ? .salvage : .anchored
            parse.fillBalance(LayeredField(value: money, layer: fieldLayer, position: position))
        }

        if parse.accountRef == nil,
           let (raw, position) = Self.firstGroupWithPosition(in: context.normalized, pattern: HeuristicParser.accountLabelPattern),
           let account = Self.lastFourDigits(raw) {
            parse.fillAccountRef(LayeredField(value: account, layer: .anchored, position: position))
        }

        // FIX 7c: search `context.normalized` (canonical coordinate space), not `context.folded` — folding
        // can drop harakāt/tatweel and shift every later offset, so an institution position found there
        // was not comparable to this layer's own amount/balance/accountRef positions (all in
        // `dateBlanked`/`normalized`), nor to `PositionalLayer`'s cursor, which reads whichever position
        // an earlier layer (this one) already stamped.
        if parse.institution == nil, let (bankId, position) = Self.institutionMention(in: context.normalized) {
            parse.fillInstitution(LayeredField(value: bankId, layer: .anchored, position: position))
        }
    }

    // MARK: - Institution mentions (spec §6.2) — diacritic-tolerant PATTERN so spelling variants match

    private static let institutionNames: [(bankId: String, names: [String])] = [
        ("bank-muscat", [TemplateRegex.foldArabicForMatch("بنك مسقط"), "bank muscat", "bankmuscat"]),
        ("bank-dhofar", [TemplateRegex.foldArabicForMatch("بنك ظفار"), "bank dhofar"]),
        ("bank-nizwa", [TemplateRegex.foldArabicForMatch("بنك نزوى"), "bank nizwa"]),
        ("alizz", [TemplateRegex.foldArabicForMatch("بنك العز"), "alizz islamic", "alizz"]),
        ("sohar-international", [TemplateRegex.foldArabicForMatch("بنك صحار"), "sohar international"]),
        ("meethaq", [TemplateRegex.foldArabicForMatch("ميثاق"), "meethaq"])
    ]

    /// Resolution order per spec §6.2 is "SenderResolver → in-message mention → nil"; `HeuristicParser`
    /// has no `SenderResolver` of its own (that lives one layer up, in `ParsingEngine`/`BankTemplate`
    /// routing), so this is the in-message-mention step only. FIX 7c: `canonical` is searched directly (no
    /// folding) via `TemplateRegex.diacriticTolerantPattern`, which tolerates interspersed harakāt/tatweel
    /// and letter variants IN THE PATTERN — so a match's position stays in `canonical`'s own coordinate
    /// space instead of a folded (and possibly shorter) derivative's.
    private static func institutionMention(in canonical: String) -> (bankId: String, position: Int)? {
        let full = NSRange(canonical.startIndex..., in: canonical)
        var best: (bankId: String, position: Int)?
        for entry in institutionNames {
            for name in entry.names {
                guard let regex = try? NSRegularExpression(
                    pattern: TemplateRegex.diacriticTolerantPattern(name), options: [.caseInsensitive]
                ), let match = regex.firstMatch(in: canonical, range: full) else { continue }
                let position = match.range.location
                if best == nil || position < best!.position { best = (entry.bankId, position) }
            }
        }
        return best
    }

    // MARK: - Small local helpers

    /// `TemplateRegex.firstGroup` has no position — `LayeredField.position` needs the UTF-16 offset of
    /// the capture, so this is a position-tracking variant of the same lookup (same compiled-regex cache).
    private static func firstGroupWithPosition(in text: String, pattern: String) -> (value: String, position: Int)? {
        guard let regex = TemplateRegex.compiled(pattern, caseSensitive: false) else { return nil }
        let full = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: full), match.numberOfRanges > 1 else { return nil }
        let groupRange = match.range(at: 1)
        guard groupRange.location != NSNotFound, let range = Range(groupRange, in: text) else { return nil }
        return (String(text[range]).trimmingCharacters(in: .whitespaces), groupRange.location)
    }

    /// SEC-339/MA-05 parity with `HeuristicParser`'s own `money(_:currency:)`: reject an ambiguous comma
    /// rather than silently strip it into a 100×-wrong value.
    private static func money(_ raw: String, currency: Currency) -> Money? {
        guard TemplateRegex.commaGroupingIsUnambiguous(raw) else { return nil }
        return try? Money(decimalString: raw.replacingOccurrences(of: ",", with: ""), currency: currency)
    }

    private static func lastFourDigits(_ token: String) -> String? {
        let digits = token.filter(\.isNumber)
        guard !digits.isEmpty else { return nil }
        return String(digits.suffix(4))
    }
}
