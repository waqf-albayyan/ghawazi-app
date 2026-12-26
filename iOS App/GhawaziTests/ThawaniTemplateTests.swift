// v0.13.8 — Thawani / Mojab (موجب) template: AR/EN card purchases + declined-attempt suppression.
import XCTest
@testable import Ghawazi

final class ThawaniTemplateTests: XCTestCase {

    private let template = ThawaniTemplate()
    private let engine = ParsingEngine(templates: IngestionComposition.launchTemplates)

    func testIdentity() {
        XCTAssertEqual(template.bankId, "thawani")
        XCTAssertTrue(template.recognises(senderId: "Thawani"))
        XCTAssertTrue(template.recognises(senderId: "ثواني"))
    }

    /// Each invented purchase parses to a posted Thawani debit with its fields.
    func testPurchasesParse() throws {
        let fixtures = try loadBankFixtures("Thawani", fileName: "format-samples.json")
        XCTAssertTrue(fixtures.synthetic)
        let purchases = fixtures.samples.filter { $0.type != "declined" }
        XCTAssertFalse(purchases.isEmpty)
        for s in purchases {
            let r = engine.parseDeterministically(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS)
            let result = try XCTUnwrap(r, "\(s.name) returned nil")
            XCTAssertEqual(result.bankId, "thawani", "\(s.name) routed to wrong bank")
            XCTAssertTrue(result.hasRequiredFields, "\(s.name) missing a required field")
            XCTAssertEqual(result.status, .posted, "\(s.name) should be posted")
            let e = s.expect
            if let dir = e.direction { XCTAssertEqual(result.direction.value?.rawValue, dir, "direction in \(s.name)") }
            if let minor = e.amountMinor {
                XCTAssertEqual(result.amount.value?.amountMinor, minor, "amount in \(s.name)")
                XCTAssertEqual(result.amount.value?.currency.code, e.currency, "currency in \(s.name)")
            }
            if let acct = e.accountRef { XCTAssertEqual(result.accountRef.value, acct, "accountRef in \(s.name)") }
            if let m = e.merchant { XCTAssertEqual(result.merchant.value, m, "merchant in \(s.name)") }
            if let bal = e.balanceMinor { XCTAssertEqual(result.balance.value?.amountMinor, bal, "balance in \(s.name)") }
        }
    }

    /// A declined attempt is recognized (`status: .declined`) but produces no usable transaction —
    /// money did not move, so it must never become a phantom debit.
    func testDeclineIsSuppressed() throws {
        let s = try XCTUnwrap(try loadBankFixtures("Thawani", fileName: "format-samples.json")
            .samples.first(where: { $0.type == "declined" }))
        let r = template.extract(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS)
        let result = try XCTUnwrap(r, "decline should be recognized (not nil) so its status is testable")
        XCTAssertEqual(result.status, .declined)
        XCTAssertFalse(result.hasRequiredFields, "a decline has no usable amount/direction → suppressed")
    }

    /// End-to-end: the decline flows through the engine and yields no stored transaction.
    func testDeclineProducesNoTransactionEndToEnd() async throws {
        let s = try XCTUnwrap(try loadBankFixtures("Thawani", fileName: "format-samples.json")
            .samples.first(where: { $0.type == "declined" }))
        let result = try await engine.parse(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS)
        // The parse is non-nil (recognized decline) but carries no required fields.
        XCTAssertEqual(result?.status, .declined)
        XCTAssertFalse(result?.hasRequiredFields ?? true)
    }
}
