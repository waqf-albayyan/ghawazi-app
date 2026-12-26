// Tasks 81/79 — quick-add preset → Transaction, and the pure parameter planner.
import XCTest
@testable import Ghawazi

final class QuickAddPresetTests: XCTestCase {

    func testPresetBuildsHighConfidenceDebitTransaction() {
        let preset = QuickAddPreset(label: "Coffee", amountMinor: 1_500, currencyCode: "OMR",
                                    currencyScale: 3, isDebit: true, merchantName: "Cafe")
        let account = UUID()
        let now = Date(timeIntervalSince1970: 1_000)
        let tx = preset.makeTransaction(accountId: account, now: now)
        XCTAssertEqual(tx.accountId, account)
        XCTAssertEqual(tx.amount.amountMinor, 1_500)
        XCTAssertEqual(tx.amount.currency.code, "OMR")
        XCTAssertEqual(tx.amount.currency.minorUnitScale, 3)
        XCTAssertEqual(tx.direction, .debit)
        XCTAssertEqual(tx.confidence.level, .high)
        XCTAssertNil(tx.rawMessage)
        XCTAssertEqual(tx.merchantName, "Cafe")
        XCTAssertEqual(tx.date, now)
    }

    func testPresetMoneyHonorsStoredScale() {
        let preset = QuickAddPreset(label: "x", amountMinor: 1_250, currencyCode: "OMR",
                                    currencyScale: 3, isDebit: true)
        XCTAssertEqual(preset.money.formatted(), "OMR 1.250")
    }

    func testParameterPlannerConvertsViaMoneyParserOMR() {
        let preset = QuickAddPlanner.presetFromParameters(amount: 1.5, isExpense: true, merchant: " Cafe ")
        XCTAssertNotNil(preset)
        XCTAssertEqual(preset?.amountMinor, 1_500)
        XCTAssertEqual(preset?.currencyScale, 3)
        XCTAssertEqual(preset?.isDebit, true)
        XCTAssertEqual(preset?.merchantName, "Cafe")
    }

    func testParameterPlannerRejectsNonPositive() {
        XCTAssertNil(QuickAddPlanner.presetFromParameters(amount: 0, isExpense: true, merchant: nil))
        XCTAssertNil(QuickAddPlanner.presetFromParameters(amount: -5, isExpense: true, merchant: nil))
    }

    func testParameterPlannerCreditWhenNotExpense() {
        let preset = QuickAddPlanner.presetFromParameters(amount: 2.0, isExpense: false, merchant: nil)
        XCTAssertEqual(preset?.isDebit, false)
        XCTAssertNil(preset?.merchantName)
    }
}
