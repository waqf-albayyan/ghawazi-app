// SEC-184/344 — under stealth mode, notification content must be neutral (no amount/merchant on a banner).
import XCTest
import UserNotifications
@testable import Ghawazi

@MainActor
final class NotificationStealthMaskingTests: XCTestCase {

    private func decisionWithAmount() -> AlertDecision {
        AlertDecision(
            kind: .largeTransaction,
            id: "test-1",
            titleKey: "notif.large.title",
            bodyKey: "notif.large.body",
            bodyArguments: ["OMR 1,250.000", "Carrefour"]
        )
    }

    func testStealthMasksAmountAndMerchant() {
        let service = NotificationService(preferences: NotificationPreferences(), isStealth: { true })
        let content = service.makeContent(for: decisionWithAmount())
        XCTAssertFalse(content.body.contains("1,250"), "Stealth must not show the amount")
        XCTAssertFalse(content.body.contains("Carrefour"), "Stealth must not show the merchant")
        XCTAssertEqual(content.title, LocalizedTestString.string("notif.masked.title"))   // neutral masked title
    }

    func testNonStealthUsesDecisionContent() {
        // Non-stealth must NOT collapse to the masked title — it renders the decision's own copy.
        let service = NotificationService(preferences: NotificationPreferences(), isStealth: { false })
        let content = service.makeContent(for: decisionWithAmount())
        XCTAssertNotEqual(content.title, "Ghawazi")
    }
}
