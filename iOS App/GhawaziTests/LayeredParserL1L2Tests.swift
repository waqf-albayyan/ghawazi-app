// LP-4 — L1 (AnchoredLayer) + L2 (KeywordLayer) unit tests, docs/Plans/2026-07-27-layered-parser-spec.md §8.
// Per-layer isolation tests (hand-built ParseContext, fill-once invariant), the arabicCue helper, and a
// no-substring-match sweep over KeywordLayer's own (arabicCue-broadened) cue lists — the Arabic-script
// counterpart of CueMatchingDisciplineTests, which only covers the legacy (still-shipping) lists.
import XCTest
@testable import Ghawazi

final class LayeredParserL1L2Tests: XCTestCase {

    // MARK: - Helpers

    private func makeContext(_ raw: String, senderId: String? = nil) -> ParseContext {
        let normalized = TemplateRegex.normalize(raw)
        let folded = TemplateRegex.foldArabicForMatch(normalized)
        let dateBlanked = HeuristicParser.dateBlanked(normalized)
        return ParseContext(raw: raw, normalized: normalized, folded: folded,
                            dateBlanked: dateBlanked, senderId: senderId, resolvedBankId: nil)
    }

    // MARK: - TemplateRegex.arabicCue (spec §6.1)

    func testArabicCueToleratesTheDocumentedPrefixParticles() {
        let pattern = TemplateRegex.arabicCue("خصم")
        for prefixed in ["خصم", "الخصم", "وخصم", "بخصم", "لخصم", "فخصم", "كخصم"] {
            XCTAssertTrue(TemplateRegex.contains(prefixed, pattern: pattern, alreadyNormalized: true),
                         "'\(prefixed)' should match arabicCue(\"خصم\")")
        }
    }

    func testArabicCueDoesNotMatchInsideALongerUnrelatedWord() {
        let pattern = TemplateRegex.arabicCue("خصم")
        XCTAssertFalse(TemplateRegex.contains("طخصمط", pattern: pattern, alreadyNormalized: true),
                      "glued inside an unrelated word must not fire")
    }

    func testArabicCueDoesNotMatchARootWithAnAttachedSuffix() {
        // Deliberately conservative (spec §6.1): only the tolerated PREFIXES are matched; a suffix
        // ("خصمك" — "your deduction") glued directly onto the root still fails to match.
        let pattern = TemplateRegex.arabicCue("خصم")
        XCTAssertFalse(TemplateRegex.contains("خصمك", pattern: pattern, alreadyNormalized: true))
    }

    func testArabicCueDoesNotStackTwoPrefixParticles() {
        // "والخصم" (و + ال + خصم) glues TWO particles on — only one is tolerated.
        let pattern = TemplateRegex.arabicCue("خصم")
        XCTAssertFalse(TemplateRegex.contains("والخصم", pattern: pattern, alreadyNormalized: true))
    }

    // MARK: - AnchoredLayer (L1)

    func testAnchoredLayerFillsAmountBalanceAndAccountFromLabels() {
        let context = makeContext("Amount: 5.500 debited from a/c 1234 on 01/01/2026. Avl Bal OMR 100.000")
        var parse = LayeredParse()
        AnchoredLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 5_500)
        XCTAssertEqual(parse.amount?.layer, .anchored)
        XCTAssertEqual(parse.balance?.value.amountMinor, 100_000)
        XCTAssertEqual(parse.balance?.layer, .anchored)
        XCTAssertEqual(parse.accountRef?.value, "1234")
        XCTAssertEqual(parse.accountRef?.layer, .anchored)
        // Direction is deliberately NOT L1's job (see AnchoredLayer's doc comment) — KeywordLayer owns it.
        XCTAssertNil(parse.direction)
    }

    func testAnchoredLayerArabicAmountLabel() {
        let context = makeContext("تم خصم المبلغ: 5.500 ر.ع من حسابك بتاريخ 25/05/2026 الرصيد 44.000")
        var parse = LayeredParse()
        AnchoredLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 5_500)
        XCTAssertEqual(parse.balance?.value.amountMinor, 44_000)
    }

    func testAnchoredLayerNeverOverwritesAnAlreadyFilledSlot() {
        let context = makeContext("Amount: 5.500 debited from a/c 1234 on 01/01/2026. Avl Bal OMR 100.000")
        var parse = LayeredParse()
        let sentinel = LayeredField(value: Money(amountMinor: 1, currency: .omr), layer: .keyword, position: 0)
        parse.fillAmount(sentinel)

        AnchoredLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 1, "a pre-filled slot must never be overwritten")
        XCTAssertEqual(parse.amount?.layer, .keyword)
    }

    func testAnchoredLayerDemotesAPartialFractionToSalvage() {
        // ACC-13/A-7: "OMR 25.50" in a 3-decimal currency is a partial fraction Money would silently
        // right-pad — L1 must demote it to salvage score rather than trust it at anchored confidence.
        let context = makeContext("Amount OMR 25.50 debited on 01/01/2026")
        var parse = LayeredParse()
        AnchoredLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 25_500)
        XCTAssertEqual(parse.amount?.layer, .salvage, "a partial fraction must not be trusted at anchored score")
    }

    func testAnchoredLayerResolvesInstitutionFromArabicAndEnglishMentions() {
        let arabic = makeContext("تم خصم مبلغ من بنك مسقط بتاريخ 01/01/2026")
        var arabicParse = LayeredParse()
        AnchoredLayer().apply(to: &arabicParse, context: arabic)
        XCTAssertEqual(arabicParse.institution?.value, "bank-muscat")

        let english = makeContext("Your Bank Muscat account was debited on 01/01/2026")
        var englishParse = LayeredParse()
        AnchoredLayer().apply(to: &englishParse, context: english)
        XCTAssertEqual(englishParse.institution?.value, "bank-muscat")
    }

    func testAnchoredLayerLeavesUnanchoredAmountEmpty() {
        // No label, no anchor — "5.000" sits bare with nothing to anchor it. L1 must NOT positionally
        // guess; that stays the (pre-L4) fallback's job.
        let context = makeContext("debited 5.000 from a/c 1234 on 01/01/2026")
        var parse = LayeredParse()
        AnchoredLayer().apply(to: &parse, context: context)
        XCTAssertNil(parse.amount, "an unanchored figure must not be captured by L1")
    }

    // MARK: - KeywordLayer (L2) — direction cascade

    func testKeywordLayerResolvesPrimaryVerbsBothScripts() {
        for (raw, expected) in [
            ("amount debited from a/c 1234 on 01/01/2026", TransactionDirection.debit),
            ("salary credited to your account on 01/01/2026", .credit),
            ("تم خصم مبلغ من حسابك بتاريخ 01/01/2026", .debit),
            ("تم إيداع مبلغ في حسابك بتاريخ 01/01/2026", .credit)
        ] {
            var parse = LayeredParse()
            KeywordLayer().apply(to: &parse, context: makeContext(raw))
            XCTAssertEqual(parse.direction?.value, expected, "for: \(raw)")
            XCTAssertEqual(parse.direction?.layer, .keyword)
        }
    }

    func testKeywordLayerNeverOverwritesAnAlreadyFilledDirection() {
        let context = makeContext("amount debited from a/c 1234 on 01/01/2026")
        var parse = LayeredParse()
        let sentinel = LayeredField(value: TransactionDirection.credit, layer: .anchored, position: 0)
        parse.fillDirection(sentinel)

        KeywordLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.direction?.value, .credit, "a pre-filled slot must never be overwritten")
        XCTAssertEqual(parse.direction?.layer, .anchored)
    }

    func testKeywordLayerAmbiguousClashLeavesDirectionEmpty() {
        var parse = LayeredParse()
        KeywordLayer().apply(to: &parse, context: makeContext("debited and credited"))
        XCTAssertNil(parse.direction)
    }

    // MARK: - KeywordLayer — refund/reversal (A-1)

    func testKeywordLayerRefundIsPredicativeOnlyAndSetsReversal() {
        var matched = LayeredParse()
        KeywordLayer().apply(to: &matched, context: makeContext("Your OMR 5.000 purchase was refunded on 01/01/2026"))
        XCTAssertEqual(matched.direction?.value, .credit)
        XCTAssertTrue(matched.isReversal)

        var unmatched = LayeredParse()
        KeywordLayer().apply(to: &unmatched, context: makeContext("Please check our refundability policy"))
        XCTAssertNil(unmatched.direction, "the bare 'refund' substring must never fire (A-1)")
        XCTAssertFalse(unmatched.isReversal)
    }

    func testKeywordLayerArabicRefundIsPredicativeOnly() {
        var matched = LayeredParse()
        KeywordLayer().apply(to: &matched, context: makeContext("تم استرداد المبلغ الى حسابك"))
        XCTAssertEqual(matched.direction?.value, .credit)

        var unmatched = LayeredParse()
        // A-1's Arabic repro: "رسوم الاسترداد" (refund FEE) is a debit description, not the refund itself.
        KeywordLayer().apply(to: &unmatched, context: makeContext("رسوم الاسترداد مستحقة"))
        XCTAssertNil(unmatched.direction)
    }

    // MARK: - KeywordLayer — decline adjacency (A-2)

    func testKeywordLayerAdjacentDeclineWithholdsDirection() {
        let context = makeContext("debited OMR 5.000 declined")
        var parse = LayeredParse()
        KeywordLayer().apply(to: &parse, context: context)
        XCTAssertNil(parse.direction, "an adjacent decline must withhold direction, not just flag it")
        XCTAssertFalse(parse.needsDeclineConfirmation)
        XCTAssertTrue(KeywordLayer.declineSuppressesDirection(folded: context.folded))
    }

    func testKeywordLayerFarDeclineFlagsButDoesNotWithhold() {
        // "declined" here is NOT preceded by at/by/in/a/an, so it clears `declineGuard` and counts as a
        // genuine decline cue — just one placed far enough from the verb (> 24 chars) to not withhold.
        let context = makeContext(
            "debited OMR 5.000 from a/c 1234 on 01/01/2026. Your statement later shows this transaction was declined due to insufficient funds"
        )
        var parse = LayeredParse()
        KeywordLayer().apply(to: &parse, context: context)
        XCTAssertEqual(parse.direction?.value, .debit, "a far decline cue must not withhold direction")
        XCTAssertTrue(parse.needsDeclineConfirmation)
        XCTAssertFalse(KeywordLayer.declineSuppressesDirection(folded: context.folded))
    }

    func testKeywordLayerNoDeclineCueLeavesConfirmationFlagFalse() {
        let context = makeContext("amount debited from a/c 1234 on 01/01/2026")
        var parse = LayeredParse()
        KeywordLayer().apply(to: &parse, context: context)
        XCTAssertFalse(parse.needsDeclineConfirmation)
    }

    // MARK: - No-substring-match sweep (spec §8) — KeywordLayer's OWN (arabicCue-broadened) cue lists.
    // CueMatchingDisciplineTests already covers the legacy HeuristicParser lists; this is the same
    // discipline check for the separate lists KeywordLayer maintains (see its doc comment for why they
    // are a separate copy, not a shared reference).

    private func anyMatches(_ patterns: [String], in text: String) -> Bool {
        let folded = TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(text))
        return patterns.contains { TemplateRegex.contains(folded, pattern: $0, alreadyNormalized: true) }
    }

    func testKeywordLayerLatinCuesDoNotFireInsideLongerWords() {
        let all = KeywordLayer.creditPatterns + KeywordLayer.debitPatterns
            + KeywordLayer.primaryCreditPatterns + KeywordLayer.primaryDebitPatterns
        XCTAssertFalse(anyMatches(all, in: "Your account was discredited in the report"))
        XCTAssertFalse(anyMatches(all, in: "The prewithdrawnly noted figure was corrected"))
        XCTAssertFalse(anyMatches(KeywordLayer.refundPatterns, in: "An unreversed transaction remains pending"))
        XCTAssertFalse(anyMatches(KeywordLayer.refundPatterns, in: "Please check our refundability policy"))
        XCTAssertFalse(anyMatches(KeywordLayer.declinedPatterns, in: "An undeclined item remains on the list"))
        XCTAssertFalse(anyMatches(KeywordLayer.declinedPatterns, in: "The uncancelled reservation still stands"))
        XCTAssertFalse(anyMatches(KeywordLayer.secondaryDebitPatterns, in: "deposit slips are available at the counter"),
                       "'pos' must not fire inside 'deposit'")
    }

    func testKeywordLayerArabicCuesToleratePrefixesButNotUnrelatedGluing() {
        // The attached ال proclitic (real bank wording, "بطاقة الخصم المباشر") must still match…
        XCTAssertTrue(anyMatches(KeywordLayer.debitPatterns, in: "بطاقة الخصم المباشر"))
        // …and so must و/ب/ل/ف/ك now (the genuine broadening arabicCue adds over the legacy lists).
        XCTAssertTrue(anyMatches(KeywordLayer.debitPatterns, in: "وخصم مبلغ من حسابك"))
        // But a root glued inside an unrelated longer word must still never fire.
        XCTAssertFalse(anyMatches(KeywordLayer.debitPatterns, in: "طخصمط لا علاقة له بالمعاملة"))
        XCTAssertFalse(anyMatches(KeywordLayer.creditPatterns, in: "طإيداعط لا علاقة له بالمعاملة"))
        // A routine sentence opener ("have you not received…") must not read as a decline (A-2).
        XCTAssertFalse(anyMatches(KeywordLayer.declinedPatterns, in: "لم يتم استلام كشف حسابك؟"))
        XCTAssertTrue(anyMatches(KeywordLayer.declinedPatterns, in: "لم يتم تنفيذ العملية"))
    }

    func testKeywordLayerArabicRootWithAttachedSuffixDoesNotFalselyMatch() {
        // "خصمك" ("your deduction") — the trailing ك possessive suffix attaches with no space, so the
        // required trailing boundary fails and the match is correctly refused (spec §6.1's suffix note).
        XCTAssertFalse(anyMatches(KeywordLayer.debitPatterns, in: "معاملة خصمك غير واضحة"))
    }
}
