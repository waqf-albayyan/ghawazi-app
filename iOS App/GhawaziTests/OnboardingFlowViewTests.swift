// UES-4/E-16 — `RestoreOnFreshInstallView.restoreFailureMessage` maps a restore `BackupError` to an
// actionable, localized message. Previously `.importTooLarge` and `.noBackupFound` fell through to the
// `default` branch's bare `error.localizedDescription`, which for a plain (non-`LocalizedError`)
// `BackupError` renders as the generic Cocoa "(BackupError error N.)" rather than anything a user can act
// on. These tests pin the mapping for every case the switch handles explicitly, including the two new
// ones and `.wrongPassword` (now reachable via the D-03 encrypted-restore passphrase prompt).
import XCTest
@testable import Ghawazi

final class OnboardingFlowViewTests: XCTestCase {

    private func result(_ message: String, minor: Int64 = 3125) -> ParseResult {
        ParseResult(rawMessage: message, importSource: .manual,
                    amount: .init(value: Money(amountMinor: minor, currency: .omr), confidence: .high),
                    direction: .init(value: .debit, confidence: .high),
                    date: .init(value: nil, confidence: .low))
    }

    func testStalePreviewAndOutOfOrderParseCannotSave() throws {
        var draft = GuidedMessageDraft()
        draft.edit("A")
        let first = try XCTUnwrap(draft.beginPreview())
        draft.finishPreview(first, result: result("A"))
        XCTAssertNotNil(draft.preview)
        draft.edit("B")
        XCTAssertNil(draft.preview)
        XCTAssertNil(draft.beginSave())
        draft.edit("A")
        draft.finishPreview(first, result: result("A"))
        XCTAssertNil(draft.beginSave())
    }

    func testSampleIsReadOnlyAndCopiedDemoCannotSave() {
        var draft = GuidedMessageDraft()
        draft.edit("  " + GuidedMessageDraft.sampleMessage + "  ")
        XCTAssertNil(draft.beginPreview())
        draft.edit(GuidedMessageDraft.sampleMessage + " changed")
        XCTAssertNil(draft.beginPreview())
        XCTAssertNil(draft.beginSave())
    }

    func testSaveFreezesEditsAndRequiresReviewOfChangedLiveResult() throws {
        var draft = GuidedMessageDraft()
        draft.edit("A")
        let request = try XCTUnwrap(draft.beginPreview())
        draft.finishPreview(request, result: result("A"))
        let reviewed = try XCTUnwrap(draft.beginSave())
        XCTAssertNil(draft.beginSave())
        draft.edit("B")
        XCTAssertEqual(draft.message, "A")
        XCTAssertThrowsError(try reviewed.validate(nil))
        do {
            _ = try reviewed.validate(result("A", minor: 4000))
            XCTFail("A changed amount cannot be committed")
        } catch let change as GuidedReviewChange {
            draft.requireReview(change)
        }
        let revised = try XCTUnwrap(draft.beginSave())
        XCTAssertEqual(try revised.validate(result("A", minor: 4000)), request.receivedAt)
        draft.finishSave(success: false)
        XCTAssertEqual(draft.message, "A")
        XCTAssertNotNil(draft.beginSave())
        draft.finishSave(success: true)
        XCTAssertEqual(draft.message, "")
        XCTAssertNil(draft.beginSave())
    }

    func testChangedParseCannotClaimMessageBeforeSecondApproval() async throws {
        struct FixedParser: MessageParser {
            let live: ParseResult
            func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? {
                live
            }
        }

        let repository = InMemoryTransactionRepository()
        let accountID = UUID()
        let body = "Spent OMR 4.000 at Fixture"
        let service = IngestionService(parser: FixedParser(live: result(body, minor: 4000)),
                                       repository: repository, resolveAccountId: { _ in accountID })
        var draft = GuidedMessageDraft()
        draft.edit(body)
        let request = try XCTUnwrap(draft.beginPreview())
        draft.finishPreview(request, result: result(body))
        let first = try XCTUnwrap(draft.beginSave())
        do {
            _ = try await service.ingest(rawMessage: body, source: .manual, review: { try first.validate($0) })
            return XCTFail("The live parse changed")
        } catch let change as GuidedReviewChange {
            draft.requireReview(change)
        }
        let before = try await repository.fetchAll()
        XCTAssertTrue(before.isEmpty)
        let second = try XCTUnwrap(draft.beginSave())
        _ = try await service.ingest(rawMessage: body, source: .manual, review: { try second.validate($0) })
        let after = try await repository.fetchAll()
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.amount.amountMinor, 4000)
        XCTAssertEqual(after.first?.date, request.receivedAt)
    }

    func testUnsupportedFormatVersionPointsAtUpdatingTheApp() {
        let message = RestoreOnFreshInstallView.restoreFailureMessage(for: BackupError.unsupportedFormatVersion(99))
        XCTAssertEqual(message, LocalizedTestString.string("onboarding.restore.newerVersion"),
                        "should distinguish a newer-app-version file from a corrupt one")
    }

    func testDecodeFailedReadsAsNotABackup() {
        let message = RestoreOnFreshInstallView.restoreFailureMessage(for: BackupError.decodeFailed)
        XCTAssertEqual(message, LocalizedTestString.string("onboarding.restore.notABackup"))
    }

    func testReferentialIntegrityReadsAsNotABackup() {
        let message = RestoreOnFreshInstallView.restoreFailureMessage(for: BackupError.referentialIntegrity)
        XCTAssertEqual(message, LocalizedTestString.string("onboarding.restore.notABackup"))
    }

    // MARK: - UES-4/E-16 — previously-uncovered cases

    func testImportTooLargeHasSpecificCopy() {
        let message = RestoreOnFreshInstallView.restoreFailureMessage(for: BackupError.importTooLarge)
        XCTAssertFalse(message.contains("BackupError"), "must never leak the raw enum description")
        XCTAssertEqual(message, LocalizedTestString.string("onboarding.restore.tooLarge"))
    }

    func testNoBackupFoundHasSpecificCopy() {
        let message = RestoreOnFreshInstallView.restoreFailureMessage(for: BackupError.noBackupFound)
        XCTAssertFalse(message.contains("BackupError"), "must never leak the raw enum description")
        XCTAssertEqual(message, LocalizedTestString.string("onboarding.restore.noBackupFound"))
    }

    func testWrongPasswordHasSpecificCopy() {
        // D-03: reachable now that the onboarding restore step can attempt an encrypted import.
        let message = RestoreOnFreshInstallView.restoreFailureMessage(for: BackupError.wrongPassword)
        XCTAssertFalse(message.contains("BackupError"), "must never leak the raw enum description")
        XCTAssertEqual(message, LocalizedTestString.string("onboarding.restore.wrongPassphrase"))
    }

    func testNonBackupErrorFallsBackToLocalizedDescription() {
        struct DummyError: LocalizedError {
            var errorDescription: String? { "dummy failure" }
        }
        let message = RestoreOnFreshInstallView.restoreFailureMessage(for: DummyError())
        XCTAssertEqual(message, "dummy failure")
    }
}
