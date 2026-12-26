// Task 53 — the advanced/entitlement gate for the spend-nudge card (pure, like AdvancedChartsView.state).
import XCTest
@testable import Ghawazi

final class MerchantSpendNudgeGateTests: XCTestCase {

    private func nudge() -> MerchantInsights.SpendNudge {
        MerchantInsights.SpendNudge(merchant: "Coffee", currency: .omr,
                                    recentTotal: Money(amountMinor: 30_000, currency: .omr),
                                    baseline: Money(amountMinor: 10_000, currency: .omr), ratio: 3.0)
    }

    func testHiddenWhenAdvancedOff() {
        XCTAssertNil(MerchantSpendNudgeView.visibleNudges(advancedMode: false, isEntitled: true, nudges: [nudge()]))
    }

    func testHiddenWhenNotEntitled() {
        XCTAssertNil(MerchantSpendNudgeView.visibleNudges(advancedMode: true, isEntitled: false, nudges: [nudge()]))
    }

    func testHiddenWhenNoNudges() {
        XCTAssertNil(MerchantSpendNudgeView.visibleNudges(advancedMode: true, isEntitled: true, nudges: []))
    }

    func testVisibleAndCapped() {
        let many = (0..<5).map { _ in nudge() }
        let visible = MerchantSpendNudgeView.visibleNudges(advancedMode: true, isEntitled: true, nudges: many, limit: 3)
        XCTAssertEqual(visible?.count, 3)
    }
}
