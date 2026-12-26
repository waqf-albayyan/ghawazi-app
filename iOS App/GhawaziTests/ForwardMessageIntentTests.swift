// v0.3.2-alpha — Shortcuts forwarding intake.
// Done-when: a Shortcut posting a message body results in a parsed, stored transaction with no
// manual steps. The AppIntent's `perform()` can't run headlessly, so these exercise the two parts
// it composes: the live ingestion wiring (launch templates → store) and the outcome → summary text
// the Shortcut speaks back.
import XCTest
import SwiftData
@testable import Ghawazi

final class ForwardMessageIntentTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return TransactionStore(modelContainer: container)
    }

    /// A service wired exactly like `IngestionComposition.shared`, but against an in-memory store.
    private func makeService(store: TransactionStore) -> IngestionService {
        IngestionService(
            parser: ParsingEngine(templates: IngestionComposition.launchTemplates),
            repository: store,
            resolveAccountId: { _ in IngestionComposition.unassignedAccountId }
        )
    }

    private func tx(amountMinor: Int64 = 25_500, direction: TransactionDirection = .debit) -> Transaction {
        Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: amountMinor, currency: .omr),
            direction: direction,
            date: Date(),
            confidence: .high
        )
    }

    private func reviewItem(for transaction: Transaction) -> ReviewItem {
        let pr = ParseResult(
            rawMessage: "x",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: transaction.amount, confidence: .low),
            direction: ParsedField(value: transaction.direction, confidence: .low),
            date: ParsedField(value: transaction.date, confidence: .low)
        )
        return ReviewItem(transactionId: transaction.id, parseResult: pr)
    }

    // MARK: - Composition

    func testLaunchTemplatesCoverSixBanksPlusThawaniAndOmanNet() {
        // The six Stage-2 launch banks, plus two non-launch real templates: Thawani (roadmap #13) and
        // the OmanNet utility/ROP/gov-bill SMS template (F1).
        let ids = Set(IngestionComposition.launchTemplates.map(\.bankId))
        XCTAssertEqual(IngestionComposition.launchTemplates.count, 8)
        for expected in ["bank-muscat", "alizz", "meethaq", "bank-nizwa", "bank-dhofar",
                         "sohar-international", "thawani", "omannet-bill"] {
            XCTAssertTrue(ids.contains(expected), "missing launch template: \(expected)")
        }
    }

    // MARK: - Summary wording (pure)

    func testSummaryForStoredDebit() {
        XCTAssertEqual(ForwardMessageIntent.summary(for: .stored(tx())), "Saved -OMR 25.500.")
    }

    func testSummaryForStoredCreditUsesPlusSign() {
        let credit = tx(amountMinor: 1_500_000, direction: .credit)
        XCTAssertEqual(ForwardMessageIntent.summary(for: .stored(credit)), "Saved +OMR 1500.000.")
    }

    func testSummaryForStoredForReview() {
        let t = tx()
        let outcome = IngestionService.Outcome.storedForReview(t, reviewItem(for: t))
        XCTAssertEqual(ForwardMessageIntent.summary(for: outcome), "Saved -OMR 25.500 — flagged for review.")
    }

    func testSummaryForDuplicate() {
        XCTAssertEqual(ForwardMessageIntent.summary(for: .duplicate), "Already recorded — skipped.")
    }

    func testSummaryForUnrecognized() {
        XCTAssertEqual(ForwardMessageIntent.summary(for: .unrecognized),
                       "Couldn't read that message. You can add it manually.")
    }

    // MARK: - Drift wording + resolver wiring (v0.12.1 / v0.12.2)

    func testSummaryForDriftNamesBankAndAsksForReport() {
        XCTAssertEqual(
            ForwardMessageIntent.summary(for: .unrecognized, bankName: "Bank Muscat"),
            "Couldn't read that Bank Muscat message — please report it so we can fix the format."
        )
    }

    func testCompositionResolverKnowsLaunchSendersDriftTolerantly() {
        XCTAssertTrue(IngestionComposition.senderResolver.isKnownSender("BankMuscat"))
        XCTAssertTrue(IngestionComposition.senderResolver.isKnownSender("bank muscat"))  // separator/case drift
        XCTAssertFalse(IngestionComposition.senderResolver.isKnownSender("HSBC"))
        XCTAssertFalse(IngestionComposition.senderResolver.isKnownSender(nil))
    }

    // MARK: - End-to-end (the done-when): forwarded message → parsed, stored transaction

    func testForwardedFixtureMessageIsParsedAndStored() async throws {
        let store = try makeStore()
        let service = makeService(store: store)
        let debit = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "debit" })

        // Exactly what ForwardMessageIntent.perform() does with the Shortcut's inputs.
        let outcome = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)

        switch outcome {
        case .stored(let stored), .storedForReview(let stored, _):
            XCTAssertEqual(stored.accountId, IngestionComposition.unassignedAccountId,
                           "auto-ingested transactions land in the inbox account until v0.3.3")
        default:
            return XCTFail("expected a stored transaction, got \(outcome)")
        }
        let storedAll = try await store.fetchAll()
        XCTAssertEqual(storedAll.count, 1, "one forwarded SMS → one stored transaction")
        XCTAssertTrue(ForwardMessageIntent.summary(for: outcome).hasPrefix("Saved "))
    }

    func testResendThroughIntentPathIsDeduped() async throws {
        let store = try makeStore()
        let service = makeService(store: store)
        let debit = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "debit" })

        _ = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        let second = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)

        XCTAssertEqual(second, .duplicate)
        XCTAssertEqual(ForwardMessageIntent.summary(for: second), "Already recorded — skipped.")
        let dedupedAll = try await store.fetchAll()
        XCTAssertEqual(dedupedAll.count, 1, "re-forwarding the same SMS adds nothing")
    }

    func testUnknownMessageStoresNothing() async throws {
        let store = try makeStore()
        let service = makeService(store: store)

        let outcome = try await service.ingest(rawMessage: "Your OTP is 123456", senderId: nil, source: .shortcutsSMS)

        XCTAssertEqual(outcome, .unrecognized)
        let unknownAll = try await store.fetchAll()
        XCTAssertTrue(unknownAll.isEmpty)
    }
}
