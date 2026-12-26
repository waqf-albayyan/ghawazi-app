// v0.7.8 — format-agnostic heuristic parser (deterministic tier, between templates and AI).
import XCTest
import SwiftData
@testable import Ghawazi

final class HeuristicParserTests: XCTestCase {

    private let parser = HeuristicParser()

    private func parse(_ raw: String) -> ParseResult? {
        parser.parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
    }

    // MARK: - Direction by keyword

    func testDirectionKeywords() {
        XCTAssertEqual(HeuristicParser.direction(in: "amount debited from a/c"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "salary credited to your account"), .credit)
        XCTAssertEqual(HeuristicParser.direction(in: "تم خصم مبلغ"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "تم إيداع مبلغ"), .credit)
        XCTAssertEqual(HeuristicParser.direction(in: "سحب من الصراف"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "OMR 5 transferred to ACME"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "OMR 5 transferred from ACME"), .credit)
    }

    func testDirectionAmbiguousOrAbsentIsNil() {
        XCTAssertNil(HeuristicParser.direction(in: "Your OTP is 123456"), "no keyword → not a transaction")
        XCTAssertNil(HeuristicParser.direction(in: "debited and credited"), "contradictory → refuse to guess")
    }

    // MARK: - Amount (first decimal) / balance (last decimal)

    func testAmountIsFirstDecimalAndBalanceIsLast() {
        let r = parse("debited OMR 12.500 from a/c 1234 on 25/05/2026 14:30. Balance 88.250")
        XCTAssertEqual(r?.amount.value?.amountMinor, 12_500)
        XCTAssertEqual(r?.balance.value?.amountMinor, 88_250)
    }

    func testSingleDecimalHasNoSeparateBalance() {
        let r = parse("debited OMR 7.000 from a/c 1234 on 25/05/2026")
        XCTAssertEqual(r?.amount.value?.amountMinor, 7_000)
        XCTAssertNil(r?.balance.value, "with one decimal number there is no distinct balance")
    }

    func testDecimalNumbersIgnoreNonNumericDots() {
        // "APPLE.COM" has a dot but no following digits → not a number.
        // MA-02: the labelled-balance figure ("bal 9.000") is blanked before this scan, so it's excluded
        // here — `balance(...)` still finds it directly via its own label search.
        XCTAssertEqual(HeuristicParser.decimalNumbers(in: "at APPLE.COM OMR 3.250 bal 9.000"), ["3.250"])
    }

    // MARK: - Date (first slash) + time (first colon)

    func testDateFromSlashesCombinedWithTime() throws {
        let date = try XCTUnwrap(HeuristicParser.date(in: "on 25/05/2026 14:30:05 done"))
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents(in: TimeZone(identifier: "Asia/Muscat")!, from: date)
        XCTAssertEqual(c.year, 2026); XCTAssertEqual(c.month, 5); XCTAssertEqual(c.day, 25)
        XCTAssertEqual(c.hour, 14); XCTAssertEqual(c.minute, 30); XCTAssertEqual(c.second, 5)
    }

    func testDateOnlyWhenNoTime() {
        XCTAssertNotNil(HeuristicParser.date(in: "dated 01/02/2026, no time here"))
    }

    func testNoSlashDateMeansReviewablePartialNotNil() {
        // LP-6: the layered path's L4 contract only requires an amount OR a direction to keep the parse
        // alive (spec §4) — a genuine debit missing only its date is now a reviewable partial instead of
        // silently deferring to AI/dropping. Amount + direction still resolve; `.date` lands in
        // `missingFields` and the parse is not a required-fields-complete transaction.
        guard let r = parse("debited OMR 5.000 from a/c 1234") else {
            return XCTFail("amount + direction resolved → must not be nil (spec §4, L4)")
        }
        XCTAssertEqual(r.amount.value?.amountMinor, 5_000)
        XCTAssertEqual(r.direction.value, .debit)
        XCTAssertNil(r.date.value)
        XCTAssertTrue(r.missingFields.contains(.date))
        XCTAssertFalse(r.hasRequiredFields)
    }

    // MARK: - Account / card

    func testAccountFromKeyword() {
        XCTAssertEqual(HeuristicParser.account(in: "debited from a/c 9187XXXX7345 today"), "7345")
        XCTAssertEqual(HeuristicParser.account(in: "بطاقة 1234 خصم"), "1234")
        XCTAssertEqual(HeuristicParser.account(in: "card no. 5678 used"), "5678")
    }

    func testAccountFromMaskedRunWithoutKeyword() {
        XCTAssertEqual(HeuristicParser.account(in: "debit 9063********7251 done"), "7251")
    }

    // MARK: - Merchant

    func testMerchantFromKeyword() {
        XCTAssertEqual(HeuristicParser.merchant(in: "used for OMR 6.432 at RAINLANTERN BOOKS, LTD. JP on 21/08/2024"),
                       "RAINLANTERN BOOKS, LTD. JP")
    }

    func testMerchantFromLongestAllCapsRun() {
        XCTAssertEqual(HeuristicParser.merchant(in: "debited 1.000 PAPERMOON.TEST/SHOP KITEBOX.TEST JP balance 2.000"),
                       "PAPERMOON.TEST/SHOP KITEBOX.TEST JP")
    }

    func testMerchantExcludesBareCurrencyToken() {
        XCTAssertNil(HeuristicParser.merchant(in: "debited OMR 1.000 on 01/01/2026"),
                     "the bare OMR token is not a merchant")
    }

    // MARK: - Full parse + non-transaction rejection

    func testFullHeuristicParse() throws {
        let r = try XCTUnwrap(parse("NBO: 9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000"))
        XCTAssertEqual(r.amount.value?.amountMinor, 9_750)
        XCTAssertEqual(r.direction.value, .debit)
        XCTAssertEqual(r.accountRef.value, "5678")
        XCTAssertEqual(r.merchant.value, "MEGA MART")
        XCTAssertEqual(r.balance.value?.amountMinor, 100_000)
        XCTAssertNil(r.bankId, "the heuristic does not claim a specific bank")
        XCTAssertTrue(r.hasRequiredFields)
        XCTAssertEqual(r.overallConfidence.level, .medium, "heuristic results are inspectable, never high")
    }

    func testNonFinancialMessageIsRejected() {
        XCTAssertNil(parse("Your verification code is 4821, valid until 12:30"), "no direction keyword → nil")
    }

    // MARK: - Review-fix regressions

    func testTwoDigitYearResolvesToCurrentEra() throws {
        let date = try XCTUnwrap(HeuristicParser.date(in: "on 25/05/26 14:30"))
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "Asia/Muscat")!, from: date)
        XCTAssertEqual(c.year, 2026, "2-digit year must resolve to 2026, not 0026")
    }

    func testDotSeparatedDateIsNotReadAsAmount() {
        // MA-02: the labelled balance ("bal 88.250") is blanked before this scan (see
        // testDecimalNumbersIgnoreNonNumericDots); the date-blanking behaviour under test is
        // unaffected — the dd.MM.yyyy date still doesn't leak a phantom decimal.
        XCTAssertEqual(HeuristicParser.decimalNumbers(in: "OMR 12.500 on 25.05.2026 bal 88.250"), ["12.500"],
                       "a dd.MM.yyyy date must not seed a phantom amount/balance")
    }

    // MARK: - Secondary direction cues (nouns / alert labels, consulted after every verb tier)

    func testSecondaryDebitCues() {
        XCTAssertEqual(HeuristicParser.direction(in: "POS purchase of OMR 5.000 at SHOP"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "ATM withdrawal OMR 20 completed"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "Your card was charged USD 9.99"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "Debit Alert. Amount: 5.500"), .debit)
        XCTAssertEqual(HeuristicParser.direction(in: "سداد فاتورة الكهرباء بمبلغ 12.000 ر.ع"), .debit)
    }

    func testSecondaryCreditCues() {
        XCTAssertEqual(HeuristicParser.direction(in: "Salary for June received in your a/c"), .credit)
        XCTAssertEqual(HeuristicParser.direction(in: "Cash deposit of OMR 100 at branch"), .credit)
        XCTAssertEqual(HeuristicParser.direction(in: "Credit Alert. Amount: 30.000"), .credit)
        XCTAssertEqual(HeuristicParser.direction(in: "راتب شهر يونيو 500.000 ر.ع"), .credit)
    }

    func testCreditCardIsNotACreditCue() {
        // "credit card" names the instrument of a spend — the lookahead keeps it out of the credit set.
        XCTAssertEqual(HeuristicParser.direction(in: "purchase on your credit card at SHOP"), .debit)
    }

    func testSecondaryCluesClashRefusesToGuess() {
        XCTAssertNil(HeuristicParser.direction(in: "purchase using your deposit account"),
                     "secondary debit + secondary credit → refuse to guess")
    }

    func testPrimaryVerbStillBeatsSecondaryCue() {
        // "credited" (primary) must win even when a secondary debit noun ("purchase") is present.
        XCTAssertEqual(HeuristicParser.direction(in: "amount credited for your purchase"), .credit)
    }

    // MARK: - Transfers to the user's own account are credits (possessive context)

    func testTransferToYourOwnAccountIsCredit() {
        XCTAssertEqual(HeuristicParser.direction(in: "OMR 500.000 transferred to your account"), .credit)
        XCTAssertEqual(HeuristicParser.direction(in: "تم تحويل مبلغ 500.000 ر.ع الى حسابك"), .credit)
        // A third-party destination keeps the debit reading (ACC-15 behaviour unchanged).
        XCTAssertEqual(HeuristicParser.direction(in: "OMR 5 transferred to ACME"), .debit)
    }

    // MARK: - Date families beyond dd/MM/yyyy (ISO + month-name)

    func testISODateParses() throws {
        let date = try XCTUnwrap(HeuristicParser.date(in: "on 2026-05-25 14:30 done"))
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "Asia/Muscat")!, from: date)
        XCTAssertEqual(c.year, 2026); XCTAssertEqual(c.month, 5); XCTAssertEqual(c.day, 25)
        XCTAssertEqual(c.hour, 14); XCTAssertEqual(c.minute, 30)
    }

    func testMonthNameDateParses() throws {
        let date = try XCTUnwrap(HeuristicParser.date(in: "at SHOP on 16 JUN 2026 19:14"))
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "Asia/Muscat")!, from: date)
        XCTAssertEqual(c.year, 2026); XCTAssertEqual(c.month, 6); XCTAssertEqual(c.day, 16)
        XCTAssertEqual(c.hour, 19); XCTAssertEqual(c.minute, 14)
    }

    func testDashedMonthNameTwoDigitYearResolvesToCurrentEra() throws {
        let date = try XCTUnwrap(HeuristicParser.date(in: "on 16-Jun-26"))
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "Asia/Muscat")!, from: date)
        XCTAssertEqual(c.year, 2026, "a 2-digit year must resolve to 2026, not 0026")
        XCTAssertEqual(c.month, 6); XCTAssertEqual(c.day, 16)
    }

    func testMonthFirstDateParses() throws {
        let date = try XCTUnwrap(HeuristicParser.date(in: "on JUN 16, 2026 at your branch"))
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "Asia/Muscat")!, from: date)
        XCTAssertEqual(c.year, 2026); XCTAssertEqual(c.month, 6); XCTAssertEqual(c.day, 16)
    }

    func testYearlessMonthNameDateReanchorsAndKeepsTime() throws {
        // "19 JUN 10:00" — the hour must NOT be swallowed as a 2-digit year (year 2010).
        let date = try XCTUnwrap(HeuristicParser.date(in: "on 19 JUN 10:00"))
        let c = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "Asia/Muscat")!, from: date)
        XCTAssertEqual(c.month, 6); XCTAssertEqual(c.day, 19)
        XCTAssertEqual(c.hour, 10); XCTAssertEqual(c.minute, 0)
        XCTAssertGreaterThan(c.year ?? 0, 2020, "a year-less date re-anchors to the current era, not 2000/2010")
    }

    func testFullParseWithMonthNameDate() throws {
        let r = try XCTUnwrap(parse("debited OMR 6.432 at RAINLANTERN BOOKS on 21 Aug 2024 17:42. Bal 83.519"))
        XCTAssertEqual(r.amount.value?.amountMinor, 6_432)
        XCTAssertEqual(r.balance.value?.amountMinor, 83_519)
        XCTAssertNotNil(r.date.value, "a month-name date must no longer sink the parse")
    }

    func testMonthNameDayIsNotReadAsIntegerAmount() {
        // Whole-rial fallback: the day/year of "16 JUN 2026" must not become the amount.
        let r = parse("debited OMR 50 from a/c 1234 on 16 JUN 2026")
        XCTAssertEqual(r?.amount.value?.amountMinor, 50_000, "the amount is OMR 50, never the date's 16/2026")
    }

    // MARK: - Labelled amount beats position

    func testLabeledAmountBeatsFirstDecimal() throws {
        let r = try XCTUnwrap(parse("Transaction ref 12.345 debited on 25/05/2026. Amount OMR 5.000. Avl Bal 100.000"))
        XCTAssertEqual(r.amount.value?.amountMinor, 5_000,
                       "the bank's own Amount label beats the positional first decimal (the reference)")
        XCTAssertEqual(r.balance.value?.amountMinor, 100_000)
    }

    func testArabicLabeledAmount() throws {
        let r = try XCTUnwrap(parse("تم خصم المبلغ: 5.500 ر.ع من حسابك بتاريخ 25/05/2026 الرصيد 44.000"))
        XCTAssertEqual(r.amount.value?.amountMinor, 5_500)
        XCTAssertEqual(r.balance.value?.amountMinor, 44_000)
    }

    func testUppercaseBalanceLabelIsBlankedFromDecimals() {
        // The balance blank is case-insensitive — real SMS print "Avl Bal"/"Balance", not "bal".
        XCTAssertEqual(HeuristicParser.decimalNumbers(in: "debited OMR 3.250 Avl Bal OMR 9.000"), ["3.250"])
    }
}

// MARK: - Engine integration (templates → heuristic → AI)

final class HeuristicEngineIntegrationTests: XCTestCase {

    /// A message no launch template recognises (a non-launch bank, in a layout none of the six match),
    /// routed through the production engine, is recovered by the heuristic at medium confidence — and
    /// the heuristic is NOT consulted when a template already parsed the message.
    func testHeuristicRecoversWhatTemplatesMiss() async throws {
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates, heuristicParser: HeuristicParser())
        let msg = "NBO: 9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000"
        let r = try await engine.parse(rawMessage: msg, senderId: "NBO", source: .shortcutsSMS)
        let result = try XCTUnwrap(r, "heuristic should recover a non-templated message")
        XCTAssertNil(result.bankId)
        XCTAssertEqual(result.amount.value?.amountMinor, 9_750)
        XCTAssertEqual(result.direction.value, .debit)
        XCTAssertEqual(result.overallConfidence.level, .medium)
    }

    func testTemplateStillWinsOverHeuristic() async throws {
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates, heuristicParser: HeuristicParser())
        let muscat = try XCTUnwrap(try loadBankFixtures("BankMuscat", fileName: "format-samples.json").samples
            .first { $0.name == "english-card-used-for" })
        let r = try await engine.parse(rawMessage: muscat.raw, senderId: muscat.senderId, source: .shortcutsSMS)
        XCTAssertEqual(r?.bankId, "bank-muscat", "a template match must take precedence over the heuristic")
        XCTAssertEqual(r?.overallConfidence.level, .high)
    }

    func testWithoutHeuristicNonTemplatedMessageIsUnrecognised() async throws {
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates)  // no heuristic, AI off
        let msg = "NBO: 9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000"
        let r = try await engine.parse(rawMessage: msg, senderId: "NBO", source: .shortcutsSMS)
        XCTAssertNil(r, "without the heuristic (and AI off) the message stays unrecognised")
    }

    func testHeuristicResultIsStoredInspectable() async throws {
        let schema = Schema([TransactionDTO.self])
        let store = TransactionStore(modelContainer: try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates, heuristicParser: HeuristicParser())
        let acct = UUID()
        let service = IngestionService(parser: engine, repository: store, resolveAccountId: { _ in acct })

        // JI-16 (was ACC-26): reconciliation no longer self-corroborates the FIRST message on a chain —
        // it only boosts once a LATER message's stated balance checks out against a genuine,
        // message-external prior. Seed the chain with a prior debit (states balance 109.750), then send
        // the message the assertions are actually about, which reconciles against that seeded prior.
        _ = try await service.ingest(
            rawMessage: "NBO: 5.000 OMR debited from a/c 5678 at MEGA MART on 02/03/2026 10:00. Bal 109.750",
            senderId: "NBO", source: .shortcutsSMS)

        let outcome = try await service.ingest(
            rawMessage: "NBO: 9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000",
            senderId: "NBO", source: .shortcutsSMS)

        switch outcome {
        case .stored(let tx), .storedForReview(let tx, _):
            XCTAssertEqual(tx.amount.amountMinor, 9_750)
            // Reconciles against the seeded prior (109.750 − 9.750 == 100.000) → boosted to .high.
            XCTAssertEqual(tx.confidence.level, .high)
        default:
            XCTFail("expected the heuristic transaction to be stored, got \(outcome)")
        }
    }
}
