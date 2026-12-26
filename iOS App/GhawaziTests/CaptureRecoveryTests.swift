import SwiftData
import UIKit
import XCTest
@testable import Ghawazi

@MainActor
final class CaptureRecoveryTests: XCTestCase {
    private let amount = Money(amountMinor: 3125, currency: .omr)
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private let account = Account(name: "Test", type: .cash, currency: .omr)
    private struct Parser: MessageParser {
        let result: ParseResult
        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? { result }
    }

    private func fixture(_ raw: String, date: Date? = nil) -> ParseResult {
        ParseResult(rawMessage: raw, importSource: .shortcutsSMS,
                    amount: ParsedField(value: amount, confidence: .high),
                    direction: ParsedField(value: .debit, confidence: .high),
                    date: ParsedField(value: date ?? self.date, confidence: .high))
    }

    private func container() throws -> ModelContainer {
        try ModelContainer(for: Schema([TransactionDTO.self, AccountDTO.self]),
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    private func service(_ container: ModelContainer, _ parsed: ParseResult,
                         ledger: DuplicateLedger = DuplicateLedger()) -> IngestionService {
        let id = account.id
        return IngestionService(parser: Parser(result: parsed), repository: TransactionStore(modelContainer: container),
                                resolveAccountId: { _ in id }, ledger: ledger)
    }

    func testLegacyOrphanDoesNotSuppressAndTwoFreshWritersDoNotDoublePost() async throws {
        let db = try container()
        try await AccountStore(modelContainer: db).insert(account)
        let parsed = fixture("synthetic debit")
        var ledger = DuplicateLedger()
        ledger.registerIfNew(parsed)
        let first = service(db, parsed, ledger: ledger)
        let second = service(db, parsed, ledger: ledger)
        async let app = first.ingest(rawMessage: parsed.rawMessage)
        async let shortcut = second.ingest(rawMessage: parsed.rawMessage)
        let results = try await [app, shortcut]
        XCTAssertEqual(results.filter { $0 == .duplicate }.count, 1)
        let rows = try await TransactionStore(modelContainer: db).fetchAll()
        XCTAssertEqual(rows.map(\.amount), [amount])
    }

    func testInterruptedJournalReconcilesEveryBoundary() async throws {
        for boundary in CaptureClaimJournal.Boundary.allCases {
            let db = try container()
            try await AccountStore(modelContainer: db).insert(account)
            let parsed = fixture("synthetic retry")
            let first = service(db, parsed)
            do {
                _ = try await CaptureClaimJournal.$interruptAt.withValue(boundary) {
                    try await first.ingest(rawMessage: parsed.rawMessage)
                }
                XCTFail("Expected injected failure at \(boundary)")
            } catch is CancellationError {}
            _ = try await service(db, parsed).ingest(rawMessage: parsed.rawMessage)
            let result = try await service(db, parsed).ingest(messages: [parsed.rawMessage])
            XCTAssertEqual(result, [.duplicate])
            let rows = try await TransactionStore(modelContainer: db).fetchAll()
            XCTAssertEqual(rows.count, 1)
        }
    }

    func testSameSecondChargesWithDifferentBalanceRemainDistinct() async throws {
        let db = try container()
        try await AccountStore(modelContainer: db).insert(account)
        for cents in [9000, 5875] {
            let parsed = ParseResult(
                rawMessage: "Test balance \(cents)", importSource: .shortcutsSMS,
                amount: ParsedField(value: amount, confidence: .high),
                direction: ParsedField(value: .debit, confidence: .high),
                date: ParsedField(value: date, confidence: .high),
                balance: ParsedField(value: Money(amountMinor: Int64(cents), currency: .omr), confidence: .high)
            )
            _ = try await service(db, parsed).ingest(rawMessage: parsed.rawMessage)
        }
        let rows = try await TransactionStore(modelContainer: db).fetchAll()
        XCTAssertEqual(rows.count, 2)
    }

    func testKeepRetriesSameItemAfterCancellationAndDiskFailure() async throws {
        let row = Transaction(accountId: account.id, amount: amount, direction: .debit, date: date)
        actor Writer {
            var calls = 0
            func save(_ row: Transaction) throws -> IngestionService.Outcome {
                calls += 1
                if calls == 1 { throw CancellationError() }
                if calls == 2 { throw CocoaError(.fileWriteOutOfSpace) }
                return .stored(row)
            }
        }
        let writer = Writer()
        let store = SkippedDuplicateStore(reingest: { _, _, _ in try await writer.save(row) })
        store.record(rawMessage: "synthetic", senderId: nil, source: .shortcutsSMS, summary: "Test")
        let item = try XCTUnwrap(store.recentlySkipped.first)
        for expected in [ReinstatementResult.cancelled, .failed, .saved(row.id), .missing] {
            let result = await store.reinstate(item)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(store.recentlySkipped, expected == .cancelled || expected == .failed ? [item] : [])
        }
        let calls = await writer.calls
        XCTAssertEqual(calls, 3)
    }

    func testReceiptPhotoRetrySeparatePurchasesAndLaterSMS() async throws {
        let db = try container()
        let accounts = AccountStore(modelContainer: db)
        let rows = TransactionStore(modelContainer: db)
        try await accounts.insert(Account(name: "Other", type: .cash, currency: Currency(code: "USD")))
        try await accounts.insert(account)
        var attempts = 0
        let receipts = ReceiptDecisionService(transactions: rows, accounts: accounts, savePhoto: { _, _ in
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        })
        let outcome = ReceiptParseOutcome(result: fixture("synthetic receipt"), merchantGuess: "Test")
        let draft = try await receipts.prepare(outcome: outcome)
        XCTAssertEqual(draft.accounts.map(\.id), [account.id])
        let before = try await rows.fetchAll()
        XCTAssertTrue(before.isEmpty)
        do {
            _ = try await receipts.commit(draft, decision: .purchase(account.id), image: UIImage())
            XCTFail("Expected photo failure")
        } catch ReceiptDecisionService.Failure.photoSave {}
        let id = try await receipts.commit(draft, decision: .purchase(account.id), image: UIImage())
        XCTAssertEqual(id, draft.id)
        let sms = try await service(db, fixture("Bank alert")).ingest(rawMessage: "Bank alert")
        XCTAssertEqual(sms, .duplicate)
        let again = try await receipts.prepare(outcome: outcome)
        XCTAssertEqual(again.matches.map(\.id), [id])
        _ = try await receipts.commit(again, decision: .purchase(account.id), image: UIImage())
        let final = try await rows.fetchAll()
        XCTAssertEqual(Set(final.map(\.id)), [draft.id, again.id])
    }

    func testReceiptMustRefreshAfterSMSAndCannotLinkDecline() async throws {
        let db = try container()
        let accounts = AccountStore(modelContainer: db)
        let rows = TransactionStore(modelContainer: db)
        try await accounts.insert(account)
        let receipts = ReceiptDecisionService(transactions: rows, accounts: accounts, savePhoto: { _, _ in })
        let outcome = ReceiptParseOutcome(result: fixture("synthetic receipt"), merchantGuess: nil)
        let stale = try await receipts.prepare(outcome: outcome)
        let tx = Transaction(accountId: account.id, amount: amount, direction: .debit, date: date)
        try await rows.insert(tx)
        try await rows.insert(Transaction(accountId: account.id, amount: amount, direction: .debit,
                                          date: date, status: .declined))
        do {
            _ = try await receipts.commit(stale, decision: .purchase(account.id), image: UIImage())
            XCTFail("A new candidate requires another decision")
        } catch ReceiptDecisionService.Failure.stale {}
        let draft = try await receipts.prepare(outcome: outcome)
        XCTAssertEqual(draft.matches.map(\.id), [tx.id])
        let id = try await receipts.commit(draft, decision: .link(tx.id), image: UIImage())
        XCTAssertEqual(id, tx.id)
        let final = try await rows.fetchAll()
        XCTAssertEqual(final.count, 2)
    }

    func testDiskRestartAfterInsertReusesExactIDAndNeverRestoresPurgedRaw() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let oldURL = TransactionStore.mutationStateFileURLOverride
        TransactionStore.mutationStateFileURLOverride = directory.appendingPathComponent("identity.json")
        defer {
            TransactionStore.mutationStateFileURLOverride = oldURL
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("fixture.store")
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let parsed = fixture("synthetic private bank alert")
        let id: UUID
        do {
            let db = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
            try await AccountStore(modelContainer: db).insert(account)
            let first = service(db, parsed)
            do {
                _ = try await CaptureClaimJournal.$interruptAt.withValue(.inserted) {
                    try await first.ingest(rawMessage: parsed.rawMessage)
                }
                XCTFail("Expected interruption")
            } catch is CancellationError {}
            let rows = TransactionStore(modelContainer: db)
            let saved = try await rows.fetchAll()
            id = try XCTUnwrap(saved.first?.id)
            try await rows.deleteRawMessage(id: id)
        }
        let disk = try Data(contentsOf: url.appendingPathExtension("capture-claims"))
        XCTAssertFalse(String(decoding: disk, as: UTF8.self).contains(parsed.rawMessage))
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
        let result = try await service(reopened, parsed).ingest(rawMessage: parsed.rawMessage)
        XCTAssertEqual(result, .duplicate)
        let final = try await TransactionStore(modelContainer: reopened).fetchAll()
        XCTAssertEqual(final.map(\.id), [id])
        XCTAssertNil(final.first?.rawMessage)
    }

    func testAmbiguousDeclineCannotPostThroughBulkReview() async throws {
        let db = try container()
        try await AccountStore(modelContainer: db).insert(account)
        let parsed = ParseResult(rawMessage: "synthetic ambiguous", importSource: .shortcutsSMS,
                                 amount: ParsedField(value: amount, confidence: .high),
                                 direction: ParsedField(value: .debit, confidence: .high),
                                 date: ParsedField(value: date, confidence: .high), needsDeclineConfirmation: true)
        let result = try await service(db, parsed).ingest(rawMessage: parsed.rawMessage)
        guard case .storedForReview(let row, _) = result else { return XCTFail("Missing review") }
        XCTAssertFalse(row.status.affectsBalance)
        let rows = TransactionStore(modelContainer: db)
        let queue = ReviewQueueViewModel(repository: rows, accounts: [account])
        await queue.load()
        _ = await queue.confirmAll()
        _ = await queue.correctAll(ids: [row.id], toCategory: UUID())
        let pending = try await rows.fetch(id: row.id)
        XCTAssertEqual(pending?.confidence.level, .low)
        XCTAssertEqual(pending?.status, .declined)
        let success = await queue.resolveSettlement(id: row.id, posted: true)
        XCTAssertTrue(success)
        let final = try await rows.fetch(id: row.id)
        XCTAssertEqual(final?.status, .posted)
        XCTAssertEqual(final?.confidence.level, .high)
    }

    func testKeepAfterPostInterruptionUsesStableOperationID() async throws {
        let db = try container()
        try await AccountStore(modelContainer: db).insert(account)
        let parsed = fixture("synthetic repeat")
        let ingestion = service(db, parsed)
        _ = try await ingestion.ingest(rawMessage: parsed.rawMessage)
        let store = SkippedDuplicateStore(reingest: { raw, sender, source in
            try await ingestion.reinstateAsNew(rawMessage: raw, senderId: sender, source: source)
        })
        store.record(rawMessage: parsed.rawMessage, senderId: nil, source: .shortcutsSMS, summary: "Repeat")
        let item = try XCTUnwrap(store.recentlySkipped.first)
        let interrupted = await CaptureClaimJournal.$interruptAt.withValue(.inserted) {
            await store.reinstate(item)
        }
        XCTAssertEqual(interrupted, .cancelled)
        XCTAssertEqual(store.recentlySkipped, [item])
        let accepted = await store.reinstate(item)
        XCTAssertEqual(accepted, .saved(item.id))
        let rows = try await TransactionStore(modelContainer: db).fetchAll()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.contains(where: { $0.id == item.id }))
        XCTAssertTrue(store.recentlySkipped.isEmpty)
    }

    func testOptOutAndDismissCannotReingest() async throws {
        let optedOut = SkippedDuplicateStore(retentionAllowed: { false }, reingest: { _, _, _ in
            XCTFail("Unexpected retry")
            return .unrecognized
        })
        optedOut.record(rawMessage: "Test", senderId: nil, source: .shortcutsSMS, summary: "Test")
        XCTAssertTrue(optedOut.recentlySkipped.isEmpty)
        let store = SkippedDuplicateStore(retentionAllowed: { true }, reingest: { _, _, _ in
            XCTFail("Unexpected retry")
            return .unrecognized
        })
        store.record(rawMessage: "Test", senderId: nil, source: .shortcutsSMS, summary: "Test")
        let item = try XCTUnwrap(store.recentlySkipped.first)
        store.dismiss(item)
        let result = await store.reinstate(item)
        XCTAssertEqual(result, .missing)
    }

    func testRetiredEmailCannotFetchOrAcknowledge() async throws {
        let jobs = try await EmailInboxService().pollAndImport()
        XCTAssertTrue(jobs.isEmpty)
    }

    func testLegacyDuplicateCacheReencodesWithoutSource() throws {
        let marker = "synthetic private message"
        let data = try JSONSerialization.data(withJSONObject: [
            "seenRawFingerprints": [marker], "fingerprintOrder": [marker],
            "seenSignatures": [], "signatureOrder": []
        ])
        let ledger = try JSONDecoder().decode(DuplicateLedger.self, from: data)
        XCTAssertTrue(ledger.isDuplicate(rawMessage: marker))
        let saved = try JSONEncoder().encode(ledger)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(marker))
        XCTAssertTrue(try JSONDecoder().decode(DuplicateLedger.self, from: saved).isDuplicate(rawMessage: marker))
    }
}
