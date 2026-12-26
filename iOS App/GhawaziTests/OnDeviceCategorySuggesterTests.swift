// The on-device categorization assist's deterministic half — the parts that decide what the model may
// pick from and what its reply is allowed to mean.
//
// The generation itself needs Apple Intelligence on a real device and is not unit-testable, which is
// exactly why every decision that could produce a WRONG category lives in pure helpers instead: the
// direction filter (a debit must never get an income category) and the reply resolver (a number outside
// the list we sent, or "none", must never become a suggestion).
import XCTest
@testable import Ghawazi

final class OnDeviceCategorySuggesterTests: XCTestCase {

    private let catalog = SampleData.categories

    // MARK: - Direction filter

    func testDebitOffersOnlyExpenseAndTransferCategories() {
        let candidates = OnDeviceCategorySuggester.candidates(for: .debit, from: catalog)
        XCTAssertFalse(candidates.isEmpty)
        XCTAssertTrue(candidates.allSatisfy { $0.direction == .expense || $0.direction == .transfer })
        XCTAssertFalse(candidates.contains { $0.id == SampleData.catSalaryId },
                       "a debit must never be offered an income category")
    }

    func testCreditOffersOnlyIncomeAndTransferCategories() {
        let candidates = OnDeviceCategorySuggester.candidates(for: .credit, from: catalog)
        XCTAssertFalse(candidates.isEmpty)
        XCTAssertTrue(candidates.allSatisfy { $0.direction == .income || $0.direction == .transfer })
        XCTAssertFalse(candidates.contains { $0.id == SampleData.catGroceryId },
                       "a credit must never be offered an expense category")
    }

    func testTransferOffersOnlyTransferCategories() {
        let candidates = OnDeviceCategorySuggester.candidates(for: .transfer, from: catalog)
        XCTAssertTrue(candidates.allSatisfy { $0.direction == .transfer })
    }

    /// An unrecovered direction can't be narrowed — every category stays a candidate, matching the cloud
    /// path, which sends the whole catalog when the parse has no direction.
    func testUnknownDirectionKeepsTheWholeCatalog() {
        let candidates = OnDeviceCategorySuggester.candidates(for: nil, from: catalog)
        XCTAssertEqual(candidates.count, catalog.count)
    }

    // MARK: - Reply resolution

    func testResolveMapsAOneBasedNumberOntoTheCandidate() {
        let candidates = OnDeviceCategorySuggester.candidates(for: .debit, from: catalog)
        let suggestion = OnDeviceCategorySuggester.resolve(
            number: "2", confidenceLabel: "high", candidates: candidates
        )
        XCTAssertEqual(suggestion?.categoryId, candidates[1].id)
        XCTAssertEqual(suggestion?.confidence.level, .high)
    }

    func testResolveTreatsZeroAsNoSuggestion() {
        XCTAssertNil(OnDeviceCategorySuggester.resolve(number: "0", confidenceLabel: "high", candidates: catalog),
                     "\"none of these\" must leave the deterministic categorization standing")
    }

    func testResolveRejectsANumberOutsideTheList() {
        XCTAssertNil(OnDeviceCategorySuggester.resolve(
            number: String(catalog.count + 1), confidenceLabel: "high", candidates: catalog
        ))
        XCTAssertNil(OnDeviceCategorySuggester.resolve(number: "-1", confidenceLabel: "high", candidates: catalog))
    }

    func testResolveRejectsANonNumericReply() {
        XCTAssertNil(OnDeviceCategorySuggester.resolve(number: "Grocery", confidenceLabel: "high", candidates: catalog))
        XCTAssertNil(OnDeviceCategorySuggester.resolve(number: "", confidenceLabel: "high", candidates: catalog))
    }

    func testResolveToleratesSurroundingWhitespace() {
        let suggestion = OnDeviceCategorySuggester.resolve(
            number: " 1 ", confidenceLabel: " Medium ", candidates: catalog
        )
        XCTAssertEqual(suggestion?.categoryId, catalog[0].id)
        XCTAssertEqual(suggestion?.confidence.level, .medium)
    }

    // MARK: - Confidence banding (must match the cloud tier and the server)

    func testConfidenceBandsMatchTheCloudTier() {
        XCTAssertEqual(OnDeviceCategorySuggester.confidence("high").level, .high)
        XCTAssertEqual(OnDeviceCategorySuggester.confidence("medium").level, .medium)
        XCTAssertEqual(OnDeviceCategorySuggester.confidence("low").level, .low)
    }

    /// An unrecognised label bands low, so the transaction routes to review rather than being trusted.
    func testUnknownConfidenceLabelBandsLow() {
        XCTAssertEqual(OnDeviceCategorySuggester.confidence("very sure").level, .low)
        XCTAssertEqual(OnDeviceCategorySuggester.confidence("").level, .low)
    }

    // MARK: - Prompt list

    func testNumberedListIsOneBasedAndCoversEveryCandidate() {
        let candidates = Array(catalog.prefix(3))
        let list = OnDeviceCategorySuggester.numberedList(candidates)
        XCTAssertEqual(list.split(separator: "\n").count, 3)
        XCTAssertTrue(list.hasPrefix("1. \(candidates[0].nameEn)"))
        XCTAssertTrue(list.contains("3. \(candidates[2].nameEn)"))
    }

    // MARK: - Entry-point guards

    func testEmptyMerchantIsNeverSentToTheModel() async {
        let suggestion = await OnDeviceCategorySuggester.suggest(
            merchant: "   ", direction: .debit, from: catalog
        )
        XCTAssertNil(suggestion)
    }

    func testEmptyCandidateListIsNeverSentToTheModel() async {
        let suggestion = await OnDeviceCategorySuggester.suggest(
            merchant: "Lulu Hypermarket", direction: .debit, from: []
        )
        XCTAssertNil(suggestion)
    }
}
