// LP-5 — L3 (PositionalLayer) + L4 (SalvageLayer) unit tests, docs/Plans/2026-07-27-layered-parser-spec.md
// §8, plus the two blockers LP-5 resolves: missingFields plumbing through HeuristicParser.parseLayered,
// staged-partial-parse handling in IngestionService (design decision A), and the per-field provenance
// snapshot persisted on Transaction (design decision B).
import XCTest
import SwiftData
@testable import Ghawazi

final class LayeredParserL3L4Tests: XCTestCase {

    // MARK: - Helpers (mirrors LayeredParserL1L2Tests)

    private func makeContext(_ raw: String, senderId: String? = nil) -> ParseContext {
        let normalized = TemplateRegex.normalize(raw)
        let folded = TemplateRegex.foldArabicForMatch(normalized)
        let dateBlanked = HeuristicParser.dateBlanked(normalized)
        return ParseContext(raw: raw, normalized: normalized, folded: folded,
                            dateBlanked: dateBlanked, senderId: senderId, resolvedBankId: nil)
    }

    private func money(_ minor: Int64, _ currency: Currency = .omr) -> Money { Money(amountMinor: minor, currency: currency) }

    // MARK: - PositionalLayer (L3) — order constraint (spec §4, L3)

    func testPositionalLayerFillsAmountAccountInstitutionBalanceInTextOrder() {
        // PositionalLayer's OWN account-candidate search (spec §4, L3's deliberate narrowing, see the
        // file's doc comment) is masked-run-or-bare-long-digit-run ONLY — a labelled "a/c 1234" is L1
        // (AnchoredLayer)'s job, so isolating L3 alone needs a MASKED run to exercise its account slot.
        let context = makeContext("Card used for OMR 5.000 a/c XXXX1234 at Bank Muscat Avl Bal OMR 100.000")
        var parse = LayeredParse()
        PositionalLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 5_000)
        XCTAssertEqual(parse.amount?.layer, .positional)
        XCTAssertEqual(parse.accountRef?.value, "1234")
        XCTAssertEqual(parse.institution?.value, "bank-muscat")
        XCTAssertEqual(parse.balance?.value.amountMinor, 100_000)
        XCTAssertEqual(parse.balance?.layer, .positional)
    }

    func testPositionalLayerNeverOverwritesAnAlreadyFilledSlot() {
        let context = makeContext("Card used for OMR 5.000 a/c XXXX1234 at Bank Muscat Avl Bal OMR 100.000")
        var parse = LayeredParse()
        let sentinel = LayeredField(value: money(1), layer: .anchored, position: 0)
        parse.fillAmount(sentinel)

        PositionalLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 1, "a pre-filled slot must never be overwritten")
        XCTAssertEqual(parse.amount?.layer, .anchored)
    }

    func testPositionalLayerCurrencyAdjacentFigureMatchesEitherSideRTL() {
        // Currency AFTER the figure (the RTL-common order, spec §6.3).
        let context = makeContext("تم خصم 5.000 ر.ع من حسابك")
        var parse = LayeredParse()
        PositionalLayer().apply(to: &parse, context: context)
        XCTAssertEqual(parse.amount?.value.amountMinor, 5_000)
    }

    /// FIX 7c regression: before this fix, `institutionMentions` searched `context.folded`
    /// (`foldArabicForMatch`-folded text, which DROPS harakāt/tatweel) while every other L3 candidate
    /// (amount/account/balance) was positioned in `context.dateBlanked` — a different, potentially
    /// SHORTER coordinate space. A run of harakāt inserted before the institution mention shrinks the
    /// folded text at that point, so the institution's reported UTF-16 offset lands well BEFORE its true
    /// position — here, far enough to fall at or before the amount's own (unfolded) cursor position, so
    /// the old code's `first(where: { $0.position > cursor })` guard wrongly rejected it and
    /// `parse.institution` came back `nil` even though "بنك مسقط" plainly follows the amount in the
    /// message. Synthetic message — not a reproduction of any real bank SMS.
    func testPositionalLayerInstitutionPositionSurvivesArabicHarakat() {
        let harakah = "\u{064B}"                       // ARABIC FATHATAN — one of the marks folding drops
        let manyHarakat = String(repeating: harakah, count: 40)
        let raw = "تم خصم\(manyHarakat) 5.000 ر.ع بنك مسقط بتاريخ 01/01/2026 الرصيد 44.000"
        let context = makeContext(raw)
        var parse = LayeredParse()
        PositionalLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 5_000, "sanity: the currency-adjacent amount still resolves")
        guard let amountPosition = parse.amount?.position else { return XCTFail("expected an amount candidate") }
        guard let institution = parse.institution else {
            return XCTFail("institution must resolve — the 40-harakah run must not shift it out of the coordinate space every other L3 candidate is positioned in")
        }
        XCTAssertEqual(institution.value, "bank-muscat")
        // The whole point of the order constraint: institution's position must be measured in the SAME
        // space as amount's, so it correctly reads as coming AFTER it in true reading order.
        XCTAssertGreaterThan(institution.position, amountPosition,
                             "institution's offset must be comparable to (and after) the amount's — not shifted by folding-dropped harakāt")
        XCTAssertEqual(parse.balance?.value.amountMinor, 44_000)
        if let balancePosition = parse.balance?.position {
            XCTAssertGreaterThan(balancePosition, institution.position,
                                 "balance must still be positioned after institution once the coordinate space is unified")
        }
    }

    func testPositionalLayerInstitutionMayLegitimatelyStayAbsent() {
        // No bank name anywhere — spec §4, L3: "institution may legitimately be absent — not an error."
        let context = makeContext("OMR 5.000 debited a/c 1234 on 01/01/2026")
        var parse = LayeredParse()
        PositionalLayer().apply(to: &parse, context: context)
        XCTAssertNil(parse.institution)
        XCTAssertTrue(parse.missingFields.contains(.institution))
    }

    func testPositionalLayerBalanceCandidateExcludesTheAmountsOwnPosition() {
        // A single currency-adjacent figure that IS the amount must not be double-booked as balance too.
        let context = makeContext("OMR 5.000 debited a/c 1234 on 01/01/2026")
        var parse = LayeredParse()
        PositionalLayer().apply(to: &parse, context: context)
        XCTAssertEqual(parse.amount?.value.amountMinor, 5_000)
        XCTAssertNil(parse.balance, "the sole figure is the amount, not also a balance")
    }

    func testPositionalLayerAmountBlanksALabelledBalanceFirst() {
        // A pure balance notice: the only currency-adjacent figure is BALANCE-labelled, so it must not
        // also be captured as the amount (mirrors AnchoredLayer/HeuristicParser.amount's own guard).
        let context = makeContext("Your available balance is OMR 100.000 as of today")
        var parse = LayeredParse()
        PositionalLayer().apply(to: &parse, context: context)
        XCTAssertNil(parse.amount, "a labelled balance figure must not be captured as the amount")
    }

    // MARK: - PositionalLayer — date candidate-then-validate (defect A-6, spec §4, L3)

    func testPositionalLayerDatePicksTheEarliestPlausibleCandidateNotTheFirstMatch() {
        // A stray absurd-year reference appears BEFORE the real, plausible transaction date.
        let context = makeContext("Ref 01-02-9999 debited OMR 5.000 on 15/06/2026")
        var parse = LayeredParse()
        PositionalLayer().apply(to: &parse, context: context)
        guard let date = parse.date?.value else { return XCTFail("expected a plausible date candidate") }
        XCTAssertTrue(PositionalLayer.isPlausible(date))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat")!
        XCTAssertEqual(calendar.component(.year, from: date), 2026)
    }

    func testPositionalLayerDateOutsidePlausibilityWindowIsNotACandidate() {
        let farFuture = Calendar(identifier: .gregorian).date(byAdding: .year, value: 5, to: Date())!
        XCTAssertFalse(PositionalLayer.isPlausible(farFuture))
        let farPast = Calendar(identifier: .gregorian).date(byAdding: .year, value: -20, to: Date())!
        XCTAssertFalse(PositionalLayer.isPlausible(farPast))
    }

    func testPositionalLayerNeverOverwritesAnAlreadyFilledDate() {
        let context = makeContext("Ref 01-02-9999 debited OMR 5.000 on 15/06/2026")
        var parse = LayeredParse()
        let sentinel = LayeredField(value: Date(timeIntervalSince1970: 0), layer: .anchored, position: 0)
        parse.fillDate(sentinel)
        PositionalLayer().apply(to: &parse, context: context)
        XCTAssertEqual(parse.date?.layer, .anchored, "a pre-filled date must never be overwritten")
    }

    // MARK: - SalvageLayer (L4) — broadest catch-all (spec §4, L4)

    func testSalvageLayerFillsFromTheLegacyStaticsWhenNothingElseDid() {
        // Merchant placed LAST: `HeuristicParser.merchant`'s greedy ALL-CAPS run is frozen legacy behaviour
        // (shared with GenericBankTemplate/CustomTemplate/AIClient, spec §7.1) that keeps consuming any
        // immediately-following capitalized token (e.g. "Avl" in "MEGA MART Avl Bal…" → "MEGA MART A") —
        // unrelated to L4, so this test avoids that pre-existing collision rather than assert around it.
        let context = makeContext("OMR 5.000 debited a/c 1234 on 01/01/2026 Avl Bal OMR 44.000 at MEGA MART")
        var parse = LayeredParse()
        SalvageLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 5_000)
        XCTAssertEqual(parse.amount?.layer, .salvage)
        XCTAssertEqual(parse.date?.layer, .salvage)
        XCTAssertEqual(parse.accountRef?.value, "1234")
        XCTAssertEqual(parse.balance?.value.amountMinor, 44_000)
        XCTAssertEqual(parse.merchant?.value, "MEGA MART")
    }

    func testSalvageLayerNeverOverwritesFieldsEarlierLayersAlreadyFilled() {
        let context = makeContext("OMR 5.000 debited a/c 1234 on 01/01/2026")
        var parse = LayeredParse()
        let sentinel = LayeredField(value: money(1), layer: .positional, position: 0)
        parse.fillAmount(sentinel)

        SalvageLayer().apply(to: &parse, context: context)

        XCTAssertEqual(parse.amount?.value.amountMinor, 1)
        XCTAssertEqual(parse.amount?.layer, .positional)
    }

    func testSalvageLayerNeverAttemptsDirection() {
        // A message with a clear amount but no direction cue anywhere — salvage must leave it nil rather
        // than guess (KeywordLayer already ran a strictly broader cascade; see the file's doc comment).
        let context = makeContext("OMR 5.000 a/c 1234 on 01/01/2026")
        var parse = LayeredParse()
        SalvageLayer().apply(to: &parse, context: context)
        XCTAssertNil(parse.direction)
    }

    func testSalvageLayerDoesNotDoubleBookTheSameFigureAsAmountAndBalance() {
        // Only one decimal figure in the whole message — must not become both amount AND balance.
        let context = makeContext("OMR 5.000 debited")
        var parse = LayeredParse()
        SalvageLayer().apply(to: &parse, context: context)
        XCTAssertEqual(parse.amount?.value.amountMinor, 5_000)
        XCTAssertNil(parse.balance)
    }

    // MARK: - HeuristicParser.parseLayered — the L4 contract + missingFields plumbing (spec §4, L4)

    private let parser = HeuristicParser()

    private func parseLayered(_ raw: String, senderId: String? = nil) -> ParseResult? {
        let normalized = TemplateRegex.normalize(raw)
        let folded = TemplateRegex.foldArabicForMatch(normalized)
        return parser.parse(rawMessage: raw, senderId: senderId, source: .shortcutsSMS,
                            normalizedText: normalized, foldedText: folded)
    }

    func testCompleteMessageHasNoMissingRequiredFields() {
        guard let result = parseLayered("Bank Muscat: OMR 5.000 debited from a/c 1234 on 01/01/2026 at MEGA MART Avl Bal OMR 44.000") else {
            return XCTFail("expected a parse")
        }
        XCTAssertTrue(result.hasRequiredFields)
        XCTAssertTrue(result.missingFields.isDisjoint(with: ParsedFieldKind.required))
    }

    func testDateEatenByADashedReferenceStillProducesAReviewableTransactionNotNil() {
        // Amount + direction resolve; a month-name-only date is beyond L3's numeric/ISO window and L4's
        // reuse of the legacy cascade may or may not recover it — either way the parse must NOT vanish.
        let result = parseLayered("Ref 01-02-9999 debited OMR 5.000 from a/c 1234")
        XCTAssertNotNil(result, "an amount+direction message must never silently vanish (spec §4, L4)")
    }

    func testNoInstitutionAnywhereYieldsAReviewableMissingInstitutionNotAnError() {
        guard let result = parseLayered("OMR 5.000 debited from a/c 1234 on 01/01/2026") else {
            return XCTFail("expected a parse")
        }
        XCTAssertNil(result.bankId)
        XCTAssertTrue(result.missingFields.contains(.institution))
        XCTAssertTrue(result.hasRequiredFields, "a missing institution must not block a valid transaction")
    }

    func testDeclineCueInAFooterDoesNotVanishTheParse() {
        // "declined" here sits far from the debit verb (> 24 chars) and isn't guarded by at/by/in/a/an,
        // so KeywordLayer flags needsDeclineConfirmation rather than withholding direction (spec §4, L2).
        let result = parseLayered(
            "debited OMR 5.000 from a/c 1234 on 01/01/2026. Your statement later shows this transaction was declined due to insufficient funds"
        )
        XCTAssertNotNil(result, "a decline cue elsewhere in the message must not vanish the parse")
        XCTAssertEqual(result?.direction.value, .debit)
    }

    func testAdjacentDeclineStillVanishesTheParse() {
        // A2: decline ADJACENT to the verb (within 24 chars, per KeywordLayer.declineAdjacencyWindow —
        // same message shape LayeredParserL1L2Tests proves withholds direction at the layer level) still
        // withholds direction outright, and with no OTHER cue to resolve it, the whole parse correctly
        // yields nil (mirrors the legacy flat-pass gate) — checked BEFORE L3/L4 ever run.
        let result = parseLayered("debited OMR 5.000 declined")
        XCTAssertNil(result, "an adjacent decline with no resolvable direction must still vanish")
    }

    func testClashingSecondaryDirectionCuesYieldMissingDirectionNotNil() {
        // Spec §4, L4 behaviour table: two secondary cues on opposite sides ("spent" debit vs.
        // "salary"/"deposit" credit) clash to an unresolved direction — amount + date still recover, so
        // the parse must surface as a reviewable `missing: [.direction]`, never vanish.
        let result = parseLayered("OMR 5.000 spent, salary deposit pending, on 01/01/2026")
        guard let result else { return XCTFail("expected a reviewable partial, not nil") }
        XCTAssertNil(result.direction.value)
        XCTAssertTrue(result.missingFields.contains(.direction))
        XCTAssertEqual(result.amount.value?.amountMinor, 5_000)
    }

    func testAmountUnparseableEverythingElseCleanYieldsMissingAmountNotNil() {
        // A direction + date resolve, but no plausible amount figure exists anywhere in the message.
        let result = parseLayered("Salary credited to your account on 01/01/2026")
        guard let result else { return XCTFail("expected a reviewable partial, not nil") }
        XCTAssertTrue(result.missingFields.contains(.amount))
        XCTAssertEqual(result.direction.value, .credit)
    }

    // MARK: - FIX 7(a): a heuristic-tier reversal must stamp `.reversed`, not the default `.posted`

    func testHeuristicReversalStampsReversedStatusNotPosted() {
        // Mirrors the KeywordLayer-level refund/reversal fixture (LayeredParserL1L2Tests) one level up,
        // through the full `HeuristicParser.parse` — before this fix, `LayeredParse.isReversal` (set by
        // `KeywordLayer` on this exact predicative "was refunded" cue, A-1) never reached `ParseResult`,
        // so this would have stored as an ordinary `.posted` credit instead of a reversal, same as every
        // template tier's own `isReversal ? .reversed : .posted` (`GenericBankTemplate`, `BankTemplate`,
        // `MeethaqTemplate`).
        guard let result = parseLayered("Your OMR 5.000 purchase was refunded on 01/01/2026") else {
            return XCTFail("expected a reviewable parse")
        }
        XCTAssertEqual(result.direction.value, .credit, "a refund is money flowing back — a credit")
        XCTAssertEqual(result.status, .reversed, "a heuristic-tier refund/reversal must stamp .reversed")
    }

    func testHeuristicOrdinaryCreditStaysPosted() {
        // Sanity: an ordinary (non-reversal) credit must NOT be mis-stamped `.reversed`.
        guard let result = parseLayered("Salary credited to your account on 01/01/2026") else {
            return XCTFail("expected a reviewable parse")
        }
        XCTAssertEqual(result.status, .posted)
    }

    func testNeitherAmountNorDirectionRecoveredYieldsNil() {
        // A completely non-transactional message: nothing for L4's contract to hold onto.
        XCTAssertNil(parseLayered("Your OTP is 483920. Do not share it with anyone."))
    }

    // MARK: - IngestionService staging (design decision A)

    private func makeStore() throws -> TransactionStore {
        let container = try ModelContainer(for: Schema([TransactionDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return TransactionStore(modelContainer: container)
    }

    private struct StubParser: MessageParser {
        let result: ParseResult?
        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? { result }
    }

    /// A partial result missing exactly one of amount/direction — the ONLY shape that reaches staging
    /// (`IngestionService.makeTransaction`'s hard gate).
    private func partialResult(raw: String, amount: Money?, direction: TransactionDirection?) -> ParseResult {
        var missing: Set<ParsedFieldKind> = []
        if amount == nil { missing.insert(.amount) }
        if direction == nil { missing.insert(.direction) }
        return ParseResult(
            rawMessage: raw, importSource: .shortcutsSMS,
            amount: ParsedField(value: amount, confidence: amount == nil ? .low : .medium),
            direction: ParsedField(value: direction, confidence: direction == nil ? .low : .medium),
            date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: .medium),
            missingFields: missing
        )
    }

    func testAPartialMissingAmountIsStagedNotStoredAndReturnsUnrecognized() async throws {
        let store = try makeStore()
        let result = partialResult(raw: "salary credited", amount: nil, direction: .credit)
        var staged: [PendingParse] = []
        let service = IngestionService(
            parser: StubParser(result: result), repository: store, resolveAccountId: { _ in UUID() },
            stagePendingParse: { staged.append($0) }
        )

        let outcome = try await service.ingest(rawMessage: "salary credited")

        XCTAssertEqual(outcome, .unrecognized, "a staged partial keeps the Outcome surface unchanged")
        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(staged.first?.missingFields, [.amount])
        let stored = try await store.fetchAll()
        XCTAssertTrue(stored.isEmpty, "nothing is stored as a Transaction yet")
    }

    func testCompletingAStagedPartialPromotesThroughTheNormalIngestionPath() async throws {
        let store = try makeStore()
        let accountId = UUID()
        let result = partialResult(raw: "salary credited", amount: nil, direction: .credit)
        var unstagedKeys: [String] = []
        let service = IngestionService(
            parser: StubParser(result: result), repository: store, resolveAccountId: { _ in accountId },
            unstagePendingParse: { unstagedKeys.append($0) }
        )
        let pending = PendingParse(parseResult: result, source: .shortcutsSMS)

        let outcome = try await service.completeStaged(pending, amount: money(50_000))

        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(String(describing: outcome))") }
        XCTAssertEqual(tx.amount.amountMinor, 50_000)
        XCTAssertEqual(tx.direction, .credit)
        XCTAssertEqual(tx.accountId, accountId)
        XCTAssertEqual(unstagedKeys, [PendingParse.key(for: result.rawMessage)],
                       "the stale staged entry is cleared once a real transaction lands")
        // The user-supplied field is stamped at high confidence (LP-5 design decision A doc comment).
        XCTAssertEqual(tx.fieldProvenance?["amount"]?.source, FieldProvenanceEntry.userSource)
    }

    func testCompletingWithNeitherFieldIsANoOp() async throws {
        let store = try makeStore()
        let result = partialResult(raw: "salary credited", amount: nil, direction: .credit)
        let service = IngestionService(parser: StubParser(result: nil), repository: store, resolveAccountId: { _ in UUID() })
        let pending = PendingParse(parseResult: result, source: .shortcutsSMS)

        let outcome = try await service.completeStaged(pending)
        XCTAssertNil(outcome)
    }

    // MARK: - PendingParse / PendingParseStore (design decision A)

    func testPendingParseKeyDedupsOnNormalizedRawMessage() {
        // Arabic-Indic digits fold to ASCII under `TemplateRegex.normalize`, so two byte-different
        // forwards of the "same" message collapse to one dedup key.
        let a = PendingParse.key(for: "OMR ١٢٣.٥٠٠ debited")
        let b = PendingParse.key(for: "OMR 123.500 debited")
        XCTAssertEqual(a, b)
    }

    func testPendingParsePrimaryMissingFieldFollowsThePriorityOrder() {
        let result = ParseResult(
            rawMessage: "x", importSource: .shortcutsSMS,
            amount: ParsedField(value: nil, confidence: .low),
            direction: ParsedField(value: .debit, confidence: .medium),
            date: ParsedField(value: Date(), confidence: .medium),
            missingFields: [.amount, .institution]
        )
        let pending = PendingParse(parseResult: result, source: .shortcutsSMS)
        // .institution outranks .amount in the display-priority order (spec §5) even though only
        // .amount actually blocks completion — `primaryMissingField` is a display/focus hint, not the
        // authority on which fields the completion sheet must collect (that reads `missingFields` itself).
        XCTAssertEqual(pending.primaryMissingField, .institution)
    }

    func testPendingParseStoreRoundTripsAndDedupsBySameKey() {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("pending-parse-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let result = partialResult(raw: "salary credited", amount: nil, direction: .credit)
        let first = PendingParse(parseResult: result, source: .shortcutsSMS)
        PendingParseStore.record(first, fileURL: fileURL)
        XCTAssertEqual(PendingParseStore.load(fileURL: fileURL).count, 1)

        // Re-staging the SAME message (e.g. a re-forward) supersedes the earlier entry, not duplicates it.
        let second = PendingParse(parseResult: result, source: .shortcutsSMS)
        PendingParseStore.record(second, fileURL: fileURL)
        XCTAssertEqual(PendingParseStore.load(fileURL: fileURL).count, 1)

        PendingParseStore.removeByKey(first.id, fileURL: fileURL)
        XCTAssertTrue(PendingParseStore.load(fileURL: fileURL).isEmpty)
    }

    func testPendingParseStorePrunesOldEntriesByTTL() {
        let stale = PendingParse(parseResult: partialResult(raw: "old", amount: nil, direction: .credit),
                                 receivedAt: Date().addingTimeInterval(-100 * 24 * 60 * 60), source: .shortcutsSMS)
        let fresh = PendingParse(parseResult: partialResult(raw: "new", amount: nil, direction: .debit),
                                 receivedAt: Date(), source: .shortcutsSMS)
        let pruned = PendingParseStore.prune([fresh, stale])
        XCTAssertEqual(pruned.map(\.id), [fresh.id])
    }

    func testPendingParseStoreCapsAtMaxCount() {
        let items = (0..<(PendingParseStore.maxCount + 10)).map { i in
            PendingParse(parseResult: partialResult(raw: "m\(i)", amount: nil, direction: .debit),
                        receivedAt: Date(), source: .shortcutsSMS)
        }
        XCTAssertEqual(PendingParseStore.prune(items).count, PendingParseStore.maxCount)
    }

    // MARK: - ReviewReason: review-row focus + provenance hint (design decision B)

    func testFocusFieldFollowsThePriorityOrder() {
        XCTAssertEqual(ReviewReason.focusField(missingFields: [.balance, .direction]), .direction)
        XCTAssertEqual(ReviewReason.focusField(missingFields: [.merchant]), .merchant)
        XCTAssertNil(ReviewReason.focusField(missingFields: []))
    }

    func testFocusLabelResolvesTheCatalogKeyForEveryKind() {
        // Every ParsedFieldKind must resolve to a non-empty, non-raw-key string — i.e. the catalog entry
        // added by this task actually exists and isn't silently falling back to the literal identifier.
        for kind in ParsedFieldKind.allCases {
            let label = ReviewReason.focusLabel(missingFields: [kind])
            XCTAssertNotNil(label)
            XCTAssertNotEqual(label, kind.localizationKey, "‘\(kind.localizationKey)’ has no catalog entry")
        }
    }

    func testWeakestProvenanceFieldIgnoresUserStampedEntries() {
        var tx = makeSampleTransaction()
        tx.fieldProvenance = [
            "merchant": FieldProvenanceEntry(source: "salvage", score: 0.35),
            "amount": FieldProvenanceEntry(source: FieldProvenanceEntry.userSource, score: 1.0)
        ]
        let weakest = ReviewReason.weakestProvenanceField(tx)
        XCTAssertEqual(weakest?.kind, .merchant, "a user-confirmed field must never be reported as weakest")
    }

    func testWeakestProvenanceFieldNilWhenEveryEntryIsUserStamped() {
        var tx = makeSampleTransaction()
        tx.fieldProvenance = ["amount": FieldProvenanceEntry(source: FieldProvenanceEntry.userSource, score: 1.0)]
        XCTAssertNil(ReviewReason.weakestProvenanceField(tx))
        XCTAssertNil(ReviewReason.weakestProvenanceHint(tx))
    }

    func testWeakestProvenanceHintIsNilWithNoProvenanceSnapshot() {
        XCTAssertNil(ReviewReason.weakestProvenanceHint(makeSampleTransaction()))
    }

    private func makeSampleTransaction() -> Transaction {
        Transaction(accountId: UUID(), amount: money(5_000), direction: .debit, date: Date())
    }

    // MARK: - Field provenance persisted at write time (design decision B)

    func testMakeTransactionStampsFieldProvenanceDistinguishingSalvageFromHeuristic() async throws {
        let store = try makeStore()
        // No amount LABEL ("amount:"/"amt"/…), so L1 (AnchoredLayer) never claims it and it falls to L3
        // (PositionalLayer, currency-adjacent) — scored at `Self.confidence` (0.6), same as legacy/keyword
        // (see `HeuristicParser.layeredParsedField`'s doc comment for why L3 is deliberately NOT re-scored
        // to `ParseLayer.positional.score`, 0.50). Merchant is never handled by L1/L2/L3 at all (only
        // `SalvageLayer.apply` fills it), so it is deterministically L4 (0.35) regardless of message shape,
        // which is what actually lets `fieldProvenanceSource` distinguish it from "heuristic" here.
        guard let parsed = parseLayered("OMR 5.000 debited a/c 1234 on 01/01/2026 at MEGA MART") else {
            return XCTFail("expected a parse")
        }
        XCTAssertEqual(parsed.amount.confidence.score, HeuristicParser.confidence.score, "sanity: amount is L3, re-scored to the legacy/heuristic bucket")
        XCTAssertEqual(parsed.merchant.confidence.score, ParseLayer.salvage.score, "sanity: merchant is always L4")

        // `HeuristicParser.parse` itself never stamps result-level provenance — `ParsingEngine` does, via
        // `withProvenance`. Simulate that so `fieldProvenanceSource` sees the shape it sees in production.
        let stamped = parsed.withProvenance(.heuristic)
        let service = IngestionService(parser: StubParser(result: stamped), repository: store, resolveAccountId: { _ in UUID() })
        let outcome = try await service.ingest(rawMessage: "x")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }

        XCTAssertEqual(tx.fieldProvenance?["amount"]?.source, "heuristic")
        XCTAssertEqual(tx.fieldProvenance?["merchant"]?.source, "salvage")
    }

    func testFieldProvenanceMapOmitsFieldsThatWerentExtracted() async throws {
        let store = try makeStore()
        // No merchant anywhere in this message — nothing for L4 to fill, so "merchant" must be ABSENT
        // from the map rather than present with some placeholder score.
        guard let parsed = parseLayered("OMR 5.000 debited a/c 1234 on 01/01/2026") else {
            return XCTFail("expected a parse")
        }
        let service = IngestionService(parser: StubParser(result: parsed.withProvenance(.heuristic)),
                                       repository: store, resolveAccountId: { _ in UUID() })
        let outcome = try await service.ingest(rawMessage: "x")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertNil(tx.fieldProvenance?["merchant"], "an unextracted field must not appear in the provenance map")
    }

    // MARK: - FIX 7(b): needsDeclineConfirmation must force review regardless of confidence banding

    func testNeedsDeclineConfirmationForcesReviewEvenAtMediumConfidence() async throws {
        let store = try makeStore()
        let result = ParseResult(
            rawMessage: "x", importSource: .shortcutsSMS,
            amount: ParsedField(value: money(5_000), confidence: .medium),
            direction: ParsedField(value: .debit, confidence: .medium),
            date: ParsedField(value: Date(), confidence: .medium),
            needsDeclineConfirmation: true
        )
        XCTAssertEqual(result.overallConfidence.level, .medium,
                      "sanity: medium confidence would normally be stored quietly (reviewQueueLevel is .low)")
        let service = IngestionService(parser: StubParser(result: result), repository: store, resolveAccountId: { _ in UUID() })
        let outcome = try await service.ingest(rawMessage: "x")
        guard case .storedForReview = outcome else {
            return XCTFail("a decline cue elsewhere in the message must force review regardless of confidence, got \(outcome)")
        }
    }

    func testWithoutNeedsDeclineConfirmationMediumConfidenceStoresQuietly() async throws {
        // Sanity/control: the SAME shape, minus the flag, must NOT be forced into review — proving the
        // new guard is additive and doesn't change ordinary routing.
        let store = try makeStore()
        let result = ParseResult(
            rawMessage: "y", importSource: .shortcutsSMS,
            amount: ParsedField(value: money(5_000), confidence: .medium),
            direction: ParsedField(value: .debit, confidence: .medium),
            date: ParsedField(value: Date(), confidence: .medium)
        )
        let service = IngestionService(parser: StubParser(result: result), repository: store, resolveAccountId: { _ in UUID() })
        let outcome = try await service.ingest(rawMessage: "y")
        guard case .stored = outcome else {
            return XCTFail("sanity: without needsDeclineConfirmation, medium confidence must store quietly, got \(outcome)")
        }
    }

    // MARK: - Fixtures: Fixtures/_adversarial and Fixtures/_negative

    /// `Fixtures/_adversarial/samples.json` — structural defects (A-3/A-5/A-6 style, decline-elsewhere,
    /// RTL currency + institution, the amount/balance-coincidence guard) that L3/L4 must survive without
    /// vanishing the parse or trusting a wrong figure. A bespoke schema (not `BankFixtureFile`'s, which is
    /// shaped for a single bank template's `direction/amountMinor/accountRef/merchant/balanceMinor`) since
    /// these exercise the layered parser's missingFields/date-plausibility/institution behaviour directly.
    private struct AdversarialFixtureFile: Decodable {
        let synthetic: Bool
        let samples: [Sample]
        struct Sample: Decodable {
            let name: String
            let raw: String
            let expectNil: Bool?
            let expectDirection: String?
            let expectDirectionIsNil: Bool?
            let expectAmountMinor: Int64?
            let expectBalanceIsNil: Bool?
            let expectBankId: String?
            let expectMissingFields: [String]?
            let expectDateYear: Int?
            let expectDateMonth: Int?
            let expectDateDay: Int?
        }
    }

    private struct NegativeFixtureFile: Decodable {
        let synthetic: Bool
        let samples: [Sample]
        struct Sample: Decodable {
            let name: String
            let raw: String
        }
    }

    func testAdversarialFixturesAreFlaggedSynthetic() throws {
        let fixtures = try TestResources.decodeFixture(AdversarialFixtureFile.self, folder: "_adversarial")
        XCTAssertTrue(fixtures.synthetic)
        XCTAssertFalse(fixtures.samples.isEmpty)
    }

    func testAdversarialFixturesSurviveStructurally() throws {
        let fixtures = try TestResources.decodeFixture(AdversarialFixtureFile.self, folder: "_adversarial")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat")!

        for sample in fixtures.samples {
            let result = parseLayered(sample.raw)
            if sample.expectNil == true {
                XCTAssertNil(result, "\(sample.name): expected nil")
                continue
            }
            guard let result else {
                XCTFail("\(sample.name): expected a reviewable parse, got nil")
                continue
            }
            if let expectedDirection = sample.expectDirection {
                XCTAssertEqual(result.direction.value?.rawValue, expectedDirection, "\(sample.name): direction")
            }
            if sample.expectDirectionIsNil == true {
                XCTAssertNil(result.direction.value, "\(sample.name): direction should be unresolved")
            }
            if let expectedAmount = sample.expectAmountMinor {
                XCTAssertEqual(result.amount.value?.amountMinor, expectedAmount, "\(sample.name): amount")
            }
            if sample.expectBalanceIsNil == true {
                XCTAssertNil(result.balance.value, "\(sample.name): balance should have been dropped, not double-booked")
            }
            if let expectedBankId = sample.expectBankId {
                XCTAssertEqual(result.bankId, expectedBankId, "\(sample.name): bankId")
            }
            if let expectedMissing = sample.expectMissingFields {
                for kind in expectedMissing.compactMap(ParsedFieldKind.init(rawValue:)) {
                    XCTAssertTrue(result.missingFields.contains(kind), "\(sample.name): expected \(kind) missing")
                }
            }
            if let year = sample.expectDateYear, let month = sample.expectDateMonth, let day = sample.expectDateDay,
               let date = result.date.value {
                let comps = calendar.dateComponents([.year, .month, .day], from: date)
                XCTAssertEqual(comps.year, year, "\(sample.name): date year")
                XCTAssertEqual(comps.month, month, "\(sample.name): date month")
                XCTAssertEqual(comps.day, day, "\(sample.name): date day")
            }
        }
    }

    func testNegativeFixturesAreFlaggedSynthetic() throws {
        let fixtures = try TestResources.decodeFixture(NegativeFixtureFile.self, folder: "_negative")
        XCTAssertTrue(fixtures.synthetic)
        XCTAssertFalse(fixtures.samples.isEmpty)
    }

    /// L4's contract floor (spec §4): a message with neither an amount nor a direction is not evidence of
    /// a transaction — every one of these must still parse to `nil`, or the review queue would fill with
    /// OTPs, delivery notifications, and marketing copy.
    func testNegativeFixturesAllYieldNil() throws {
        let fixtures = try TestResources.decodeFixture(NegativeFixtureFile.self, folder: "_negative")
        for sample in fixtures.samples {
            XCTAssertNil(parseLayered(sample.raw), "\(sample.name): a non-transactional message must not become reviewable")
        }
    }
}
