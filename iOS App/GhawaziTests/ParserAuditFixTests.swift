// 2026-07-14 parser + amount-extraction audit — regression tests for the confirmed findings fixed in
// this pass (MA-05, MA-06, MA-12, P-06, P-07, P-09, P-15). Each test pins the *new* behavior so a future
// regression is caught; see the audit findings for full repro/rationale.
import XCTest
@testable import Ghawazi

final class ParserAuditFixTests: XCTestCase {

    // MARK: - MA-05: ambiguous comma must be rejected, not silently stripped

    /// "1,50" is an ambiguous comma (a locale decimal, not thousands grouping — could mean 1.50) —
    /// `TemplateRegex.commaGroupingIsUnambiguous` must reject it everywhere it gates a strip.
    func testAmbiguousCommaIsRejectedByTheSharedGuard() {
        XCTAssertFalse(TemplateRegex.commaGroupingIsUnambiguous("1,50"), "not well-formed thousands grouping")
        XCTAssertFalse(TemplateRegex.commaGroupingIsUnambiguous("1,2345"), "mis-grouped digits")
        XCTAssertTrue(TemplateRegex.commaGroupingIsUnambiguous("1,234"), "well-formed thousands grouping")
        XCTAssertTrue(TemplateRegex.commaGroupingIsUnambiguous("12,345,678"))
    }

    /// The shared card-processor alert (BankTemplate.extractOmanCardProcessorAlert) must decline rather
    /// than silently stripping "1,50" into 150.000 (a 100× error).
    func testAmbiguousCommaAmountRejectedInCardProcessorAlert() {
        let msg = "Card of a/c XXXX7345 used for OMR 1,50 at RAINLANTERN BOOKS on 21 Aug 2024 17:42. Avl Bal OMR 83.519."
        XCTAssertNil(BankMuscatTemplate().extract(rawMessage: msg, senderId: "BankMuscat", source: .shortcutsSMS),
                     "an ambiguous comma must decline the parse, not book a 100x-wrong amount")
    }

    /// The heuristic's integer fallback must likewise refuse an ambiguous-comma whole number — it must
    /// never be silently coerced into a wrong value. LP-6: the layered path still refuses to resolve
    /// `amount` here (asserted below), but no longer vanishes the whole parse over it — a genuine debit
    /// with a real date and direction is a reviewable partial (`.amount` in `missingFields`), not a
    /// silent drop (spec §4, L4: nil only when neither amount nor direction was recovered).
    func testAmbiguousCommaAmountRejectedByHeuristic() {
        let r = HeuristicParser().parse(rawMessage: "debited OMR 1,50 from a/c 1234 on 25/05/2026",
                                        senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(r?.amount.value, "ambiguous comma grouping must not be silently coerced into a wrong amount")
        XCTAssertEqual(r?.direction.value, .debit)
        XCTAssertEqual(r?.missingFields.contains(.amount), true)
    }

    // MARK: - MA-06: ACC-13 padding demotion ported to Meethaq / Dhofar / Sohar / OmanNet

    func testMeethaqPaddedFractionDemotedToReview() throws {
        let msg = "Meethaq: OMR 8.25 debited from acct 9012 at TALABAT on 2026/06/18 19:30. Bal: OMR 540.000"
        let r = try XCTUnwrap(MeethaqTemplate().extract(rawMessage: msg, senderId: "Meethaq", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 8250, "2-digit fraction still pads to the OMR scale")
        XCTAssertEqual(r.overallConfidence.level, .low, "a padded fraction must route to review, so it must land .low (not the quiet, non-routing .medium)")
    }

    func testDhofarPaddedFractionDemotedToReview() throws {
        let msg = "Your account 8425XXX6279358 has been credited of OMR 2.5 on 05-10-2024. Available Balance is OMR 65.917"
        let r = try XCTUnwrap(DhofarTemplate().extract(rawMessage: msg, senderId: "BankDhofar", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 2500)
        XCTAssertEqual(r.overallConfidence.level, .low, "a padded fraction must route to review, so it must land .low (not the quiet, non-routing .medium)")
    }

    func testSoharPaddedFractionDemotedToReview() throws {
        let msg = "Your saving A/C 87254#######19 has been debited OMR 5.5 on 16/11/2024 by Cloud Spool Workshop. Your available balance is OMR 76.581"
        let r = try XCTUnwrap(SoharInternationalTemplate().extract(rawMessage: msg, senderId: "Bank sohar Islamic", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 5500)
        XCTAssertEqual(r.overallConfidence.level, .low, "a padded fraction must route to review, so it must land .low (not the quiet, non-routing .medium)")
    }

    func testOmanNetPaddedFractionDemotedToReview() throws {
        let msg = "OmanNet: Bill paid OMR 12.5 to Electricity (EDC) ref 880012345 on 16/06/2026. Bal OMR 40.000"
        let r = try XCTUnwrap(OmanNetBillTemplate().extract(rawMessage: msg, senderId: "OmanNet", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 12500)
        XCTAssertEqual(r.overallConfidence.level, .low, "a padded fraction must route to review, so it must land .low (not the quiet, non-routing .medium)")
    }

    // MARK: - MA-12: BankMuscat Arabic internal transfer — detect currency, demote foreign

    func testBankMuscatArabicInternalTransferDetectsForeignCurrency() throws {
        let msg = "تم خصم USD 29.74 من حسابك XXXX7684 وإيداعه في حسابك XXXX5429 في 2024/09/16 17:53:26"
        let r = try XCTUnwrap(BankMuscatTemplate().extract(rawMessage: msg, senderId: "Bank Muscat", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.currency.code, "USD", "must not hardcode OMR when a foreign token is present")
        XCTAssertEqual(r.amount.value?.amountMinor, 2974)
        XCTAssertEqual(r.overallConfidence.level, .low, "a foreign-currency internal transfer must be reviewed, so it must land .low (not the quiet, non-routing .medium)")
    }

    // MARK: - P-06: OmanNet reminder wording must not be booked as a completed debit

    func testOmanNetReminderIsNotBooked() {
        let reminder = "يرجى سداد بمبلغ 50.000 قبل تاريخ الاستحقاق لتجنب الغرامة - مخالفة مرور رقم 123456"
        XCTAssertNil(OmanNetBillTemplate().extract(rawMessage: reminder, senderId: "ROP", source: .shortcutsSMS),
                     "a payment REMINDER must never be booked as a completed debit")
    }

    /// Control: the genuine completed-payment wording from the template's own docstring still books.
    func testOmanNetCompletedPaymentStillBooks() throws {
        let completed = "ROP: Payment of OMR 50.000 for traffic fine 7788123 received on 16/06/2026."
        let r = try XCTUnwrap(OmanNetBillTemplate().extract(rawMessage: completed, senderId: "ROP", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 50000)
        XCTAssertTrue(r.hasRequiredFields)
    }

    // MARK: - P-07: card-processor reversal must not double-book a debit

    func testCardProcessorReversalBooksCreditNotSecondDebit() throws {
        let msg = "Card of a/c XXXX7345 used for OMR 6.432 at RAINLANTERN BOOKS on 21 Aug 2024 17:42. Avl Bal OMR 83.519. This transaction has been reversed."
        let r = try XCTUnwrap(BankMuscatTemplate().extract(rawMessage: msg, senderId: "BankMuscat", source: .shortcutsSMS))
        XCTAssertEqual(r.direction.value, .credit, "a reversal must credit the money back, not book a second debit")
        XCTAssertEqual(r.status, .reversed)
        XCTAssertEqual(r.amount.value?.amountMinor, 6432)
    }

    // MARK: - P-09: balance-first layout must not book the balance as the amount

    func testGenericTemplateRefusesBalanceFirstLayout() {
        let msg = "Balance OMR 100.000. Your account was debited OMR 5.000 at MEGA MART on 19/06/2026 11:00"
        let r = GenericBankTemplate().parse(rawMessage: msg, senderId: nil, source: .shortcutsSMS, bankId: nil)
        XCTAssertNil(r, "the first currency-adjacent number is the labelled balance, not the amount — must refuse, not book it")
    }

    func testHeuristicDropsAmbiguousBalanceWhenItCoincidesWithAmount() {
        // LP-6: the layered path softens this from a hard reject to dropping just the ambiguous balance
        // (see `HeuristicParser.parseLayered`'s P-09/ACC-33 comment) — a genuine amount + direction + date
        // must not silently vanish merely because one possibly-mislabeled trailing figure repeats the
        // amount. The amount itself is never guessed wrong: it stays the real 100.000, and the coinciding
        // balance is dropped (not booked) rather than trusted.
        let msg = "OMR 100.000 debited from a/c 1234 on 19/06/2026 11:00 100.000"
        guard let r = HeuristicParser().parse(rawMessage: msg, senderId: nil, source: .shortcutsSMS) else {
            return XCTFail("amount + direction + date all resolved → must not be nil (spec §4, L4)")
        }
        XCTAssertEqual(r.amount.value?.amountMinor, 100_000)
        XCTAssertNil(r.balance.value, "the coinciding figure must be dropped, not booked as the balance")
        XCTAssertTrue(r.missingFields.contains(.balance))
    }

    // MARK: - MA-01: over-precision amount must be rejected, not silently truncated

    func testOverPrecisionAmountIsRejectedNotTruncated() {
        // Before the fix, `amountBody`'s capped fraction (`\.\d{1,3}`) truncated "6.4321" to "6.432",
        // bypassing Money's own >3-decimal rejection. Now the fraction is unbounded so Money sees (and
        // rejects) the whole over-precision value.
        let msg = "Card of a/c XXXX7345 used for OMR 6.4321 at RAINLANTERN BOOKS on 21 Aug 2024 17:42. Avl Bal OMR 83.519."
        XCTAssertNil(BankMuscatTemplate().extract(rawMessage: msg, senderId: "BankMuscat", source: .shortcutsSMS),
                     "4 fraction digits must be rejected outright, not truncated to a plausible-but-wrong 3-digit value")
    }

    // MARK: - MA-03: statement date fragment must not seed a phantom amount

    func testStatementFirstAmountSkipsLeadingDate() {
        let amount = StatementTextParser.firstAmount(in: "03/06/2025 LULU HYPERMARKET 12.500", currency: .omr)
        XCTAssertEqual(amount?.amountMinor, 12_500, "the leading date must not be read as the row amount")
    }

    // MARK: - MA-04: receipt largest-amount fallback must not book a bare integer as the total

    func testReceiptLargestAmountIgnoresBarePhoneNumber() {
        let text = "STARBUCKS\nTel: 99887766\n12.500"
        let amount = ReceiptTextParser.largestAmount(in: text, currency: .omr)
        XCTAssertEqual(amount?.amountMinor, 12_500,
                       "a bare phone-number-shaped integer must not be read as the (much larger) total")
    }

    // MARK: - MA-07: a present-but-unparseable decimal must not fall through to the integer fallback

    func testHeuristicDoesNotFallThroughToIntegerWhenDecimalFailsToParse() {
        // LP-6: direction + date still resolve here, so the layered path's L4 contract (spec §4) keeps
        // the parse alive as a reviewable partial rather than vanishing it — but the key invariant this
        // test guards is unchanged: the over-precision decimal must never be silently truncated into a
        // wrong `amount`, only ever left unresolved.
        let r = HeuristicParser().parse(rawMessage: "debited OMR 12.34567 today on 25/05/2026",
                                        senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(r?.amount.value, "an unparseable decimal (too many fraction digits) must not fall through to a truncated integer amount")
        XCTAssertEqual(r?.missingFields.contains(.amount), true)
    }

    // MARK: - P-04: looksCatastrophic extended to braced-quantifier + quantified-alternation shapes

    func testLooksCatastrophicCatchesNewShapes() {
        XCTAssertFalse(CustomTemplate.isPatternSafe(#"(a|aa)+"#), "quantified alternation")
        XCTAssertFalse(CustomTemplate.isPatternSafe(#"(x{2,}){3,}"#), "braced-quantifier nesting")
        // Existing safe learned-template shapes remain unaffected.
        XCTAssertTrue(CustomTemplate.isPatternSafe(#"debited\D{0,10}?([\d,]+\.\d{1,3})"#))
    }

    // MARK: - P-08: ParsingEngine stamps provenance on every parse path

    func testEngineStampsExactSenderProvenance() async throws {
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates)
        let muscat = try XCTUnwrap(try loadBankFixtures("BankMuscat", fileName: "format-samples.json").samples.first)
        let r = try await engine.parse(rawMessage: muscat.raw, senderId: muscat.senderId, source: .shortcutsSMS)
        XCTAssertEqual(r?.provenance, .exactSender)
    }

    func testEngineStampsHeuristicProvenance() async throws {
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates, heuristicParser: HeuristicParser())
        let msg = "NBO: 9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000"
        let r = try await engine.parse(rawMessage: msg, senderId: "NBO", source: .shortcutsSMS)
        XCTAssertEqual(r?.provenance, .heuristic)
    }

    // MARK: - P-13: BankMuscat Arabic debit accepts a 6-digit (yyMMdd) date drift

    func testBankMuscatArabicDebitAcceptsSixDigitDate() throws {
        let msg = "تم خصم 7.283 OMR من حسابك رقم XXXX1538 عبر بطاقة الخصم المباشر في متجر الورق الملون بتاريخ 240618. رصيدك الحالي هو 49.386 OMR."
        let r = try XCTUnwrap(BankMuscatTemplate().extract(rawMessage: msg, senderId: "Bank Muscat", source: .shortcutsSMS))
        XCTAssertNotNil(r.date.value, "a 6-digit yyMMdd drift must still parse instead of dropping the required date")
        XCTAssertTrue(r.hasRequiredFields)
    }

    // MARK: - P-15: Bank Nizwa Arabic sender alias

    func testBankNizwaRecognisesArabicSenderAlias() {
        let template = BankNizwaTemplate()
        XCTAssertTrue(template.recognises(senderId: "نزوى  - بطاقة مال"), "must recognise the Arabic sender alias")
        let resolver = SenderResolver(templates: IngestionComposition.launchTemplates)
        XCTAssertEqual(resolver.bankId(forSenderId: "نزوى  - بطاقة مال"), "bank-nizwa")
    }
}
