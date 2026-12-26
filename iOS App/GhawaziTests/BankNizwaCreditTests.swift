// Invented Bank Nizwa Arabic credits and English alerts, including credits without a transaction date.
import XCTest
@testable import Ghawazi

final class BankNizwaCreditTests: XCTestCase {

    private let template = BankNizwaTemplate()

    /// Every credit-family sample extracts the right direction, amount, balance, and account ref. Dated
    /// shapes (the EN debits) also produce a date; the dateless deposits leave it absent (ingestion
    /// stamps the receipt time downstream).
    func testCreditFamilyParses() throws {
        let datedSamples: Set<String> = ["english-debit-acc", "english-wallet-topup", "english-mobile-payment"]
        let fixtures = try loadBankFixtures("BankNizwa", fileName: "credit-samples.json")
        XCTAssertTrue(fixtures.synthetic)
        XCTAssertFalse(fixtures.samples.isEmpty)
        for s in fixtures.samples {
            let r = template.extract(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS)
            let result = try XCTUnwrap(r, "\(s.name) returned nil")
            XCTAssertEqual(result.bankId, "bank-nizwa", "\(s.name) bankId")
            let e = s.expect
            if let dir = e.direction { XCTAssertEqual(result.direction.value?.rawValue, dir, "direction in \(s.name)") }
            if let minor = e.amountMinor {
                XCTAssertEqual(result.amount.value?.amountMinor, minor, "amount in \(s.name)")
                XCTAssertEqual(result.amount.value?.currency.code, e.currency, "currency in \(s.name)")
            }
            if let acct = e.accountRef { XCTAssertEqual(result.accountRef.value, acct, "accountRef in \(s.name)") }
            if let merchant = e.merchant { XCTAssertEqual(result.merchant.value, merchant, "merchant in \(s.name)") }
            if let bal = e.balanceMinor { XCTAssertEqual(result.balance.value?.amountMinor, bal, "balance in \(s.name)") }

            if datedSamples.contains(s.name) {
                XCTAssertNotNil(result.date.value, "\(s.name) should carry a date")
            } else {
                XCTAssertNil(result.date.value, "\(s.name) is dateless (ingestion stamps receipt time)")
            }
        }
    }

    /// The app-download footer must stay out of the captured counterparty and balance.
    func testFooterIsStripped() throws {
        let s = try XCTUnwrap(try loadBankFixtures("BankNizwa", fileName: "credit-samples.json")
            .samples.first(where: { $0.name == "arabic-credit-internal" }))
        let r = try XCTUnwrap(template.extract(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS))
        XCTAssertTrue(s.raw.contains("https://nizwa-fixture.invalid/app"))
        XCTAssertEqual(r.merchant.value, try XCTUnwrap(s.expect.merchant))
        XCTAssertEqual(r.balance.value?.amountMinor, try XCTUnwrap(s.expect.balanceMinor))
    }

    /// A dateless deposit must reach the review confidence band with its date unset.
    func testDatelessDepositParsesForReview() async throws {
        let s = try XCTUnwrap(try loadBankFixtures("BankNizwa", fileName: "credit-samples.json")
            .samples.first(where: { $0.name == "arabic-salary" }))
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates)
        let result = try await engine.parse(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS)
        let parsed = try XCTUnwrap(result)
        XCTAssertEqual(parsed.amount.value?.amountMinor, try XCTUnwrap(s.expect.amountMinor))
        XCTAssertEqual(parsed.direction.value, .credit)
        XCTAssertNil(parsed.date.value)
        XCTAssertEqual(parsed.overallConfidence.level, .low, "dateless → low confidence → review")
    }
}
