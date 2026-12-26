import XCTest
@testable import Ghawazi

final class BudgetGateTests: XCTestCase {
    func testBudgetsAlwaysAllowLocalUse() {
        for tier in Tier.allCases {
            XCTAssertTrue(EntitlementService(tier: tier).evaluate(.budgets).isAllowed)
        }
    }
}
