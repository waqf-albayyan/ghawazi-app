// Task 77 — pure pass.json builder (flat brand color, integer-minor-unit amounts, bilingual).
import XCTest
@testable import Ghawazi

final class WalletPassBuilderTests: XCTestCase {

    private let builder = WalletPassBuilder(teamIdentifier: "TEAM123")
    private func model(_ balances: [WidgetMoney]) -> BalancePassModel {
        BalancePassModel(serialNumber: "sn-1", scopeLabel: "All accounts",
                         balances: balances, updatedAt: Date(timeIntervalSince1970: 0))
    }

    func testPassDictionaryCoreFields() {
        let dict = builder.passDictionary(for: model([WidgetMoney(amountMinor: 1_250, currencyCode: "OMR", scale: 3)]))
        XCTAssertEqual(dict["formatVersion"] as? Int, 1)
        XCTAssertEqual(dict["serialNumber"] as? String, "sn-1")
        XCTAssertEqual(dict["teamIdentifier"] as? String, "TEAM123")
        XCTAssertEqual(dict["backgroundColor"] as? String, WalletPassBuilder.brandBackground)
    }

    func testPrimaryBalanceFormattedFromMinorUnits() throws {
        let dict = builder.passDictionary(
            for: model([WidgetMoney(amountMinor: 1_250, currencyCode: "OMR", scale: 3)]),
            locale: Locale(identifier: "en")
        )
        let generic = try XCTUnwrap(dict["generic"] as? [String: Any])
        let primary = try XCTUnwrap(generic["primaryFields"] as? [[String: Any]])
        XCTAssertEqual(primary.first?["value"] as? String, "OMR 1.250")
    }

    func testSecondaryFieldsForExtraCurrencies() throws {
        let dict = builder.passDictionary(for: model([
            WidgetMoney(amountMinor: 1_250, currencyCode: "OMR", scale: 3),
            WidgetMoney(amountMinor: 420, currencyCode: "USD", scale: 2)
        ]))
        let generic = try XCTUnwrap(dict["generic"] as? [String: Any])
        let secondary = try XCTUnwrap(generic["secondaryFields"] as? [[String: Any]])
        XCTAssertEqual(secondary.count, 1)
        XCTAssertEqual(secondary.first?["label"] as? String, "USD")
        XCTAssertEqual(secondary.first?["value"] as? String, "4.20")
    }

    func testArabicLocaleLabels() throws {
        let dict = builder.passDictionary(
            for: model([WidgetMoney(amountMinor: 0, currencyCode: "OMR", scale: 3)]),
            locale: Locale(identifier: "ar")
        )
        let generic = try XCTUnwrap(dict["generic"] as? [String: Any])
        let primary = try XCTUnwrap(generic["primaryFields"] as? [[String: Any]])
        XCTAssertEqual(primary.first?["label"] as? String, "الرصيد")
    }

    func testJSONSerializesDeterministically() throws {
        let m = model([WidgetMoney(amountMinor: 1_250, currencyCode: "OMR", scale: 3)])
        let a = try builder.passJSON(for: m, locale: Locale(identifier: "en"))
        let b = try builder.passJSON(for: m, locale: Locale(identifier: "en"))
        XCTAssertEqual(a, b)   // sorted keys → stable bytes for the manifest hash
    }
}
