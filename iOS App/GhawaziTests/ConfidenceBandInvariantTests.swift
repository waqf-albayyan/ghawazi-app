// P1-C — the review-queue band invariant: "ReviewQueueView's filter level >= reviewRequiredConfidence's
// level" was previously untestable because `.low` was an inline literal duplicated across
// ReviewQueueView (2 sites), IngestionService (2 sites), RootTabView, and HomeView, with nothing tying
// them together. All six sites now consume the single `Confidence.reviewQueueLevel` constant; these
// tests pin the invariant that constant is supposed to guarantee — that anything the deterministic
// parser flags as "needs review" actually bands into the level the queue queries for.
import XCTest
import SwiftData
@testable import Ghawazi

final class ConfidenceBandInvariantTests: XCTestCase {

    // MARK: - The constant itself

    /// Sanity anchor: the queue is defined by `.low`, matching the shipped behaviour contract on
    /// `ConfidenceLevel` ("low: accept, flag with a badge, surface in the review queue").
    func testReviewQueueLevelIsLow() {
        XCTAssertEqual(Confidence.reviewQueueLevel, .low)
    }

    // MARK: - BankMuscatTemplate.reviewRequiredConfidence

    /// `BankMuscatTemplate.reviewRequiredConfidence` is what a template hands a required field it parsed but
    /// wants verified (ACC-11/ACC-13). Its level must be the same band the review queue queries for, or
    /// a "review required" field would silently never reach the reviewer.
    func testReviewRequiredConfidenceBandsToTheQueueLevel() {
        XCTAssertEqual(BankMuscatTemplate.reviewRequiredConfidence.level, Confidence.reviewQueueLevel)
    }

    /// Its score must sit strictly under `Confidence.reviewCeiling` (0.49) — the score gate that keeps a
    /// review-required field's level pinned at `.low` rather than silently re-deriving to the quiet,
    /// non-routing `.medium` (see `Confidence.reviewCeiling`'s doc comment).
    func testReviewRequiredConfidenceScoreIsUnderTheReviewCeiling() {
        XCTAssertLessThan(BankMuscatTemplate.reviewRequiredConfidence.score, Confidence.reviewCeiling)
    }

    /// The default user-tunable thresholds (`ConfidenceThresholds.default`, the shipped 0.8/0.5 banding)
    /// must re-derive the same level from that score, so `IngestionService.makeTransaction`'s re-banding
    /// step (Settings Advanced #115) leaves a fresh install's routing unchanged from the parser's own
    /// `reviewRequiredConfidence` preset.
    func testDefaultThresholdsBandReviewRequiredScoreToTheQueueLevel() {
        let banded = ConfidenceThresholds.default.level(forScore: BankMuscatTemplate.reviewRequiredConfidence.score)
        XCTAssertEqual(banded, Confidence.reviewQueueLevel)
    }

    // MARK: - BankMuscatTemplate.demotedToReview (P1-B)

    /// `demotedToReview` (the shared ACC-11/ACC-13 foreign-currency / padded-fraction demotion reused by
    /// six templates) must also land in the queue's band, driven end-to-end through an invented foreign-
    /// currency Bank Muscat message rather than a hand-built `ParseResult` — or a demoted parse could
    /// silently escape the review queue despite the template correctly flagging it as unverified.
    func testDemotedToReviewBandsToTheQueueLevel() throws {
        let msg = "تم خصم USD 29.74 من حسابك XXXX7684 وإيداعه في حسابك XXXX5429 في 2024/09/16 17:53:26"
        let result = try XCTUnwrap(
            BankMuscatTemplate().extract(rawMessage: msg, senderId: "Bank Muscat", source: .shortcutsSMS)
        )
        XCTAssertEqual(result.amount.confidence.level, Confidence.reviewQueueLevel)
        XCTAssertEqual(result.direction.confidence.level, Confidence.reviewQueueLevel)
        XCTAssertEqual(result.date.confidence.level, Confidence.reviewQueueLevel)
        XCTAssertEqual(result.overallConfidence.level, Confidence.reviewQueueLevel,
                        "a demoted (foreign-currency) parse must have its overall confidence in the queue's band")
    }

    // MARK: - IngestionService actually routes it (the full chain, not just the level)

    /// The chain from a demoted `ParseResult` to `IngestionService`'s accept/review split: a transaction
    /// whose confidence level is `Confidence.reviewQueueLevel` must classify as `.storedForReview`, the
    /// branch `ReviewQueueView`'s query subsequently picks up.
    func testIngestionServiceRoutesTheQueueLevelToReview() async throws {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        let store = TransactionStore(modelContainer: container)

        let msg = "تم خصم USD 29.74 من حسابك XXXX7684 وإيداعه في حسابك XXXX5429 في 2024/09/16 17:53:26"
        let parsed = try XCTUnwrap(
            BankMuscatTemplate().extract(rawMessage: msg, senderId: "Bank Muscat", source: .shortcutsSMS)
        )
        XCTAssertEqual(parsed.overallConfidence.level, Confidence.reviewQueueLevel,
                        "fixture precondition: the parse must actually be in the queue's band")

        struct StubParser: MessageParser {
            let result: ParseResult?
            func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? {
                result
            }
        }
        let service = IngestionService(
            parser: StubParser(result: parsed),
            repository: store,
            resolveAccountId: { _ in UUID() }
        )
        let outcome = try await service.ingest(rawMessage: msg, source: .shortcutsSMS)

        guard case .storedForReview = outcome else {
            XCTFail("a transaction banded at Confidence.reviewQueueLevel must classify as .storedForReview, got \(outcome)")
            return
        }
    }
}
