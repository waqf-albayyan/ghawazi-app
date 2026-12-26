// v0.13.6 — manual-entry conveniences: recent merchants + learned-category prediction.
import XCTest
@testable import Ghawazi

final class ManualEntrySuggestionsTests: XCTestCase {

    private let account = UUID()

    private func tx(_ merchant: String?, daysAgo: Int) -> Transaction {
        Transaction(
            accountId: account,
            amount: Money(amountMinor: 1_000, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSince1970: 1_700_000_000 - Double(daysAgo) * 86_400),
            merchantName: merchant
        )
    }

    func testRecentMerchantsAreDistinctNewestFirst() {
        let txns = [tx("Lulu", daysAgo: 1), tx("Starbucks", daysAgo: 0), tx("Lulu", daysAgo: 3), tx(nil, daysAgo: 2), tx("  ", daysAgo: 4)]
        let recents = ManualEntrySuggestions.recentMerchants(from: txns)
        XCTAssertEqual(recents, ["Starbucks", "Lulu"])   // newest first, de-duped, blanks dropped
    }

    func testRecentMerchantsRespectsLimit() {
        let txns = (0..<20).map { tx("Merchant\($0)", daysAgo: $0) }
        XCTAssertEqual(ManualEntrySuggestions.recentMerchants(from: txns, limit: 5).count, 5)
    }

    func testRecentMerchantsCaseInsensitiveDedup() {
        let txns = [tx("LULU", daysAgo: 0), tx("lulu", daysAgo: 1)]
        XCTAssertEqual(ManualEntrySuggestions.recentMerchants(from: txns), ["LULU"])
    }

    func testPredictedCategoryUsesLearnedRule() {
        var learner = RuleLearner(threshold: 1)
        let cat = UUID()
        _ = learner.recordCorrection(merchant: "Starbucks", categoryId: cat)
        XCTAssertEqual(ManualEntrySuggestions.predictedCategory(forMerchant: "Starbucks", using: learner), cat)
        XCTAssertNil(ManualEntrySuggestions.predictedCategory(forMerchant: "Unknown Shop", using: learner))
        XCTAssertNil(ManualEntrySuggestions.predictedCategory(forMerchant: "  ", using: learner))
    }
}
