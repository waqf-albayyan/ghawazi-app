import SwiftData
import XCTest
@testable import Ghawazi

final class AlertParserReconciliationTests: XCTestCase {
    private func muscat(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Muscat"))
        return try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day)))
    }

    private func engine() throws -> ParsingEngine {
        let reference = try muscat(2026, 12, 19)
        return ParsingEngine(templates: [BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(), BankNizwaTemplate()],
                             heuristicParser: HeuristicParser(), genericTemplate: GenericBankTemplate(),
                             now: { reference })
    }

    private func alert(_ date: String) -> String {
        "Your account XXXX1234 was debited OMR 2.000 at SHOP on \(date). Avl Bal OMR 10.000"
    }

    func testExplicitYearRejectionIsTerminalForExactAndFallbackTiers() async throws {
        let parser = try engine()
        for token in ["15/10/1447", "12/04/2031", "12/04/2031T10:00", "29/02/2025", "31/04/2026", "١٥/١٠/١٤٤٧"] {
            let raw = alert(token)
            XCTAssertNil(parser.parseDeterministically(rawMessage: raw, senderId: "BankMuscat", source: .shortcutsSMS))
            for sender: String? in ["BankMuscat", nil, "Other"] {
                guard case .notATransaction = await parser.parseBeforeAIFallback(
                    rawMessage: raw, senderId: sender, source: .shortcutsSMS
                ) else { return XCTFail("Unsafe date reached ingestion or AI: \(token)") }
            }
            let generic = try await parser.parse(rawMessage: "Payment debited USD 3.00 on \(token)",
                                                 senderId: nil, source: .manual)
            XCTAssertNil(generic)
        }
    }

    func testPreviewCannotRecoverRejectedDatesThroughAFuzzyTier() {
        let preview = DryRunParser(customTemplates: [], templates: [BankMuscatTemplate()])
        XCTAssertEqual(preview.preview(alert("15/10/1447"), senderId: "BankMuscat"), .unrecognized)
        XCTAssertEqual(preview.preview(alert("31/04/2026"), senderId: "BankMuscat"), .unrecognized)
    }

    func testInvalidAlertCannotCreateAReceiptTimeOrHistoricalLedgerRow() async throws {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        let store = TransactionStore(modelContainer: container)
        let account = UUID()
        let service = IngestionService(parser: try engine(), repository: store, resolveAccountId: { _ in account })
        for token in ["15/10/1447", "12/04/2031", "29/02/2025"] {
            let outcome = try await service.ingest(rawMessage: alert(token), senderId: "BankMuscat")
            XCTAssertEqual(outcome, .unrecognized)
        }
        let rows = try await store.fetchAll()
        XCTAssertTrue(rows.isEmpty)
    }

    func testHistoricalImportsAndMuscatWindowBoundaries() throws {
        let parser = try engine()
        func parse(_ token: String, _ source: ImportSource) -> ParseResult? {
            parser.parseDeterministically(rawMessage: alert(token), senderId: "BankMuscat", source: source)
        }
        for source in [ImportSource.csv, .statement] {
            XCTAssertEqual(parse("19/12/2001", source)?.date.value, try muscat(2001, 12, 19))
            XCTAssertNil(parse("18/12/2001", source))
            XCTAssertEqual(parse("29/02/2012", source)?.date.value, try muscat(2012, 2, 29))
        }
        for source in [ImportSource.shortcutsSMS, .email, .manual] {
            XCTAssertNil(parse("18/12/2021", source))
            XCTAssertEqual(parse("19/12/2021", source)?.date.value, try muscat(2021, 12, 19))
            XCTAssertEqual(parse("29/02/2024", source)?.overallConfidence.level, .high)
        }
        for source in [ImportSource.shortcutsSMS, .statement] {
            XCTAssertEqual(parse("21/12/2026 00:00:00", source)?.date.value, try muscat(2026, 12, 21))
            XCTAssertNil(parse("21/12/2026 00:00:01", source))
        }
        let undated = try XCTUnwrap(parser.parseDeterministically(
            rawMessage: "Your account XXXX1234 was debited OMR 2.000 at SHOP",
            senderId: "BankMuscat", source: .shortcutsSMS))
        XCTAssertNil(undated.date.value)
        XCTAssertEqual(undated.overallConfidence.level, .low)
    }

    func testNamedMonthISOAndEmailYearsAreNotTruncatedOrReanchored() throws {
        let parser = try engine()
        func email(_ date: String) -> ParseResult? {
            let raw = "Your account XXXX1234 with Meethaq has been credited by OMR 2.000 with value date \(date)."
            return parser.parseDeterministically(rawMessage: raw, senderId: "Meethaq", source: .email)
        }
        XCTAssertEqual(email("03/18/26")?.date.value, try muscat(2026, 3, 18))
        XCTAssertEqual(email("03/18/2026")?.date.value, try muscat(2026, 3, 18))
        XCTAssertNil(email("03/18/2031"))
        let iso = "OMR 2.000 has been debited from your account XXXX1234 on 2031-04-12 12:00:00"
        XCTAssertNil(parser.parseDeterministically(rawMessage: iso, senderId: "Alizz", source: .shortcutsSMS))
        let named = "Card of a/c XXXX1234 used for OMR 2.000 at SHOP on 15 OCT 1447 10:00. Avl Bal OMR 20.000."
        XCTAssertNil(parser.parseDeterministically(rawMessage: named, senderId: "BankMuscat", source: .shortcutsSMS))
    }

    func testRegistryScaleAndTokenBoundaries() {
        for (code, scale) in Currency.knownScales {
            let expected = Currency(code: code, minorUnitScale: scale)
            XCTAssertEqual(TemplateRegex.detectCurrency(in: "\(code) 125"), expected)
            XCTAssertEqual(TemplateRegex.detectCurrency(in: "125\(code)"), expected)
            XCTAssertEqual(TemplateRegex.detectCurrency(in: "125 \(code)SHOP"), .omr)
        }
    }

    func testZeroScaleAmountsAcrossGenericAndLayeredParsers() async throws {
        let parser = try engine()
        for (token, code) in [("JPY 12,750", "JPY"), ("١٢٬٧٥٠ krw", "KRW"), ("VND۱۲٬۷۵۰", "VND")] {
            let raw = "Card debited \(token) at SHOP on 12/04/2026"
            let expected = Money(amountMinor: 12_750, currency: Currency(code: code, minorUnitScale: 0))
            let result = try await parser.parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
            XCTAssertEqual(result?.amount.value, expected, token)
            let layered = HeuristicParser().parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
            XCTAssertEqual(layered?.amount.value, expected, token)
        }
        XCTAssertEqual(TemplateRegex.detectCurrency(in: "OMR 2.000 at JPYSHOP 42"), .omr)
        XCTAssertEqual(TemplateRegex.detectCurrency(in: "OMR 2.000 at KRW MARKET"), .omr)
    }

    func testExactCardAmountAndBalanceUseTheirOwnScales() throws {
        let parser = try engine()
        for code in ["JPY", "KRW", "VND"] {
            let raw = "Card of a/c XXXX1234 used for \(code) 12,750 at SHOP on 16 JUN 2026 19:14. Avl Bal OMR 10.125."
            let result = try XCTUnwrap(parser.parseDeterministically(
                rawMessage: raw, senderId: "BankMuscat", source: .shortcutsSMS))
            XCTAssertEqual(result.amount.value, Money(amountMinor: 12_750, currency: Currency(code: code)))
            XCTAssertEqual(result.balance.value, Money(amountMinor: 10_125, currency: .omr))
            XCTAssertEqual(result.overallConfidence.level, .low)
        }
    }

    func testArabicCreditWithSuffixDoesNotDefaultToRials() throws {
        let parser = try engine()
        for (sender, balance) in [("Meethaq", "رصيدك الحالي هو"), ("BankNizwa", "الرصيد المتوفر هو")] {
            let raw = "تم إيداع ١٢٬٧٥٠ JPY في حسابك رقم XXXX1234. \(balance) ١٠٫١٢٥ OMR"
            let result = try XCTUnwrap(parser.parseDeterministically(
                rawMessage: raw, senderId: sender, source: .shortcutsSMS))
            XCTAssertEqual(result.amount.value, Money(amountMinor: 12_750, currency: Currency(code: "JPY")))
            XCTAssertEqual(result.balance.value, Money(amountMinor: 10_125, currency: .omr))
            XCTAssertEqual(result.overallConfidence.level, .low)
        }
    }

    func testNonzeroFractionCannotBecomeWholeYenOrRials() async throws {
        let parser = try engine()
        let result = try await parser.parse(rawMessage: "Card debited JPY 12,750.50 at SHOP on 12/04/2026",
                                            senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(result?.amount.value)
    }
}
