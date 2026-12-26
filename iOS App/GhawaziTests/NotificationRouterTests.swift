// Feature B — "deep-link taps to the right destination". Pure routing tests: no UNUserNotificationCenter,
// no navigation host — just the (categoryIdentifier, requestIdentifier) → destination mapping.
import XCTest
@testable import Ghawazi

final class NotificationRouterTests: XCTestCase {

    func testTransactionParsedRoutesToItsTransactionDetail() {
        let id = UUID()
        let destination = NotificationRouter.destination(
            categoryIdentifier: AlertKind.transactionParsed.rawValue, requestIdentifier: "parsed.\(id.uuidString)"
        )
        XCTAssertEqual(destination, .transactionDetail(id))
    }

    func testParseNeedsReviewRoutesToReviewQueue() {
        let destination = NotificationRouter.destination(
            categoryIdentifier: AlertKind.parseNeedsReview.rawValue, requestIdentifier: "needsreview.\(UUID().uuidString)"
        )
        XCTAssertEqual(destination, .reviewQueue)
    }

    func testReviewQueueNudgeRoutesToReviewQueue() {
        let destination = NotificationRouter.destination(
            categoryIdentifier: AlertKind.reviewQueueNudge.rawValue, requestIdentifier: "review.5"
        )
        XCTAssertEqual(destination, .reviewQueue)
    }

    func testLargeTransactionRoutesToItsTransactionDetail() {
        let id = UUID()
        let destination = NotificationRouter.destination(
            categoryIdentifier: AlertKind.largeTransaction.rawValue, requestIdentifier: "large.\(id.uuidString)"
        )
        XCTAssertEqual(destination, .transactionDetail(id))
    }

    func testUnknownCategoryFallsBackToHome() {
        let destination = NotificationRouter.destination(categoryIdentifier: "not-a-real-kind", requestIdentifier: "whatever")
        XCTAssertEqual(destination, .home)
    }

    func testMalformedIdentifierFallsBackToHomeInsteadOfCrashing() {
        let destination = NotificationRouter.destination(
            categoryIdentifier: AlertKind.transactionParsed.rawValue, requestIdentifier: "parsed.not-a-uuid"
        )
        XCTAssertEqual(destination, .home)
    }

    func testDuplicateAndDigestAndUntrackedBalanceFallBackToHome() {
        for kind: AlertKind in [.duplicateDetected, .spendDigest, .untrackedBalanceChange, .plannedPaymentReminder] {
            XCTAssertEqual(
                NotificationRouter.destination(categoryIdentifier: kind.rawValue, requestIdentifier: "x"), .home
            )
        }
    }
}
