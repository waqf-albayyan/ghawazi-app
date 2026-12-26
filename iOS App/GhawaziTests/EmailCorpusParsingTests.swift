// Invented multiline Bank Muscat and Meethaq emails shared with the server parity tests.
import XCTest
@testable import Ghawazi

final class EmailCorpusParsingTests: XCTestCase {

    private let engine = ParsingEngine(templates: IngestionComposition.launchTemplates)

    /// Every email sample, routed by its full From address with `source: .email`, parses to the right
    /// bank and fields. Disambiguation by local part (both share bankmuscat.com) is exercised here.
    func testEmailSamplesParse() throws {
        for bank in [("BankMuscat", "bank-muscat"), ("Meethaq", "meethaq")] {
            let fixtures = try loadBankFixtures(bank.0, fileName: "email-samples.json")
            XCTAssertTrue(fixtures.synthetic)
            XCTAssertFalse(fixtures.samples.isEmpty)
            for s in fixtures.samples {
                let r = engine.parseDeterministically(rawMessage: s.raw, senderId: s.senderId, source: .email)
                let result = try XCTUnwrap(r, "\(bank.1)/\(s.name) returned nil")
                XCTAssertEqual(result.bankId, bank.1, "\(s.name) routed to the wrong bank (local-part disambiguation)")
                XCTAssertTrue(result.hasRequiredFields, "\(s.name) missing a required field")
                let e = s.expect
                if let dir = e.direction { XCTAssertEqual(result.direction.value?.rawValue, dir, "direction in \(s.name)") }
                if let minor = e.amountMinor {
                    XCTAssertEqual(result.amount.value?.amountMinor, minor, "amount in \(s.name)")
                    XCTAssertEqual(result.amount.value?.currency.code, e.currency, "currency in \(s.name)")
                }
                if let acct = e.accountRef { XCTAssertEqual(result.accountRef.value, acct, "accountRef in \(s.name)") }
                if let m = e.merchant { XCTAssertEqual(result.merchant.value, m, "merchant in \(s.name)") }
            }
        }
    }

    /// The Bank Muscat email's non-Oman transaction country demotes it to review (.low, the band that
    /// actually routes into the review queue — .medium is stored-but-quiet), not high.
    func testForeignCountryEmailIsReviewed() throws {
        let s = try XCTUnwrap(try loadBankFixtures("BankMuscat", fileName: "email-samples.json").samples.first)
        let r = engine.parseDeterministically(rawMessage: s.raw, senderId: s.senderId, source: .email)
        XCTAssertEqual(r?.overallConfidence.level, .low, "a foreign transaction country routes to review")
    }

    /// The Meethaq email address shares bankmuscat.com with Bank Muscat but must route to Meethaq, not
    /// Bank Muscat — the full local-part@domain key disambiguates.
    func testMeethaqEmailDoesNotRouteToBankMuscat() throws {
        let s = try XCTUnwrap(try loadBankFixtures("Meethaq", fileName: "email-samples.json").samples.first)
        let r = engine.parseDeterministically(rawMessage: s.raw, senderId: s.senderId, source: .email)
        XCTAssertEqual(r?.bankId, "meethaq")
    }
}
