// L4 — salvage: broadest-coverage catch-all (docs/Plans/2026-07-27-layered-parser-spec.md §4, L4).
import Foundation

/// The last, broadest layer. Where L1–L3 progressively guess but still refuse an unanchored/unordered
/// figure, L4 reuses `HeuristicParser`'s own frozen, pre-LP-4 static extractors — the SAME functions the
/// other frozen call sites (`GenericBankTemplate`, `CustomTemplate`, `AIClient`, spec §7.1) depend on
/// unconditionally — as the final, catch-most pass.
/// Every field it fills lands at `ParseLayer.salvage.score` (0.35, below the review line): a bare
/// positional guess is always queued for a human glance, never auto-accepted.
///
/// Direction is deliberately NOT re-attempted here: `KeywordLayer` (L2) already runs a strictly BROADER
/// cascade (Arabic-affix-tolerant via `TemplateRegex.arabicCue`) than the legacy `direction(folded:)` this
/// layer would otherwise fall back to, so a second pass could only ever agree or find nothing new. A
/// message still missing direction after L1/L2 is exactly the `missing: [.direction]` case the spec's
/// behaviour table describes ("`debit card` clashes a salary credit → amount + date, `missing: [.direction]`").
///
/// This layer never decides whether the overall parse succeeds or fails — that "nil only when neither
/// amount nor direction was recovered" contract (spec §4, L4) is `HeuristicParser.parseLayered`'s call,
/// made once, after every layer (including this one) has had its turn.
struct SalvageLayer: ParseLayerStage {
    let layer: ParseLayer = .salvage

    func apply(to parse: inout LayeredParse, context: ParseContext) {
        let currency = TemplateRegex.detectCurrency(in: context.normalized, alreadyNormalized: true)
        let decimals = HeuristicParser.decimalNumbers(in: context.normalized, alreadyNormalized: true)

        // Bug fix (LP-4 parity harness): the legacy `HeuristicParser.amount(in:...)` extractor this layer
        // reuses has a whole-number fallback tier that is only currency-/keyword-adjacent, not
        // transaction-aware — on a bare balance-enquiry SMS ("Balance for card ending 5678 is OMR
        // 845.200") it happily reads the reported BALANCE figure as if it were a transaction amount, since
        // nothing else on the message stopped it. Every other amount source either requires a direction
        // cue (KeywordLayer) or excludes a balance-labelled figure by construction (Anchored/Positional
        // both blank `balanceLabelPattern` before searching) — this fallback has neither protection, so it
        // needs its own floor: refuse to manufacture an amount out of thin air unless the message carries
        // SOME transaction-shaped signal. A bare "balance is X" sentence with zero transaction cues must
        // resolve to nil here, matching legacy (whose own `direction(folded:)` gate already refuses it).
        if parse.amount == nil, Self.hasTransactionShapedSignal(parse: parse, context: context),
           let amount = HeuristicParser.amount(in: context.normalized, decimals: decimals, currency: currency,
                                               dateBlanked: context.dateBlanked) {
            parse.fillAmount(LayeredField(value: amount, layer: .salvage, position: 0))
        }

        if parse.date == nil, let date = HeuristicParser.date(in: context.normalized, alreadyNormalized: true) {
            parse.fillDate(LayeredField(value: date, layer: .salvage, position: 0))
        }

        if parse.balance == nil,
           let balance = HeuristicParser.balance(in: context.normalized, decimals: decimals, currency: currency,
                                                 alreadyNormalized: true, dateBlanked: context.dateBlanked),
           balance != parse.amount?.value {
            // P-09/ACC-33 parity: never let the salvage pass book the SAME figure as both amount and
            // balance — an ambiguous coincidence is worth less than nothing (a fabricated-looking
            // balance), not a fresh field.
            parse.fillBalance(LayeredField(value: balance, layer: .salvage, position: 0))
        }

        if parse.accountRef == nil, let account = HeuristicParser.account(in: context.normalized, alreadyNormalized: true) {
            parse.fillAccountRef(LayeredField(value: account, layer: .salvage, position: 0))
        }

        if parse.merchant == nil, let merchant = HeuristicParser.merchant(in: context.normalized, alreadyNormalized: true) {
            parse.fillMerchant(LayeredField(value: merchant, layer: .salvage, position: 0))
        }
    }

    /// Whether the message carries ANY transaction-shaped cue — either `KeywordLayer` already resolved a
    /// direction (the strongest possible signal), or `KeywordLayer.hasAnyDirectionCue` finds one of its
    /// cue patterns anywhere in the text even though `KeywordLayer` itself couldn't resolve a clean
    /// verdict from it (an ambiguous clash — still a genuine transaction, `missing: [.direction]`).
    private static func hasTransactionShapedSignal(parse: LayeredParse, context: ParseContext) -> Bool {
        parse.direction != nil || KeywordLayer.hasAnyDirectionCue(folded: context.folded)
    }
}
