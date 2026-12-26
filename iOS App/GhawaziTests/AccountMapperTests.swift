// v0.3.3-alpha — Account mapping for senders.
// Done-when: a new sender prompts a one-time mapping; subsequent messages auto-map.
import XCTest
import SwiftData
@testable import Ghawazi

final class AccountMapperTests: XCTestCase {

    private let inbox = UUID()

    // MARK: - Fixtures

    private func makeMapper(store: any AccountMappingStore = InMemoryAccountMappingStore()) -> AccountMapper {
        AccountMapper(fallbackAccountId: inbox, store: store)
    }

    private func makeStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return TransactionStore(modelContainer: container)
    }

    private func result(
        raw: String = "raw",
        senderId: String? = "BankMuscat",
        bankId: String? = "bank-muscat",
        accountRef: String? = "1234",
        amountMinor: Int64 = 12_500,
        direction: TransactionDirection = .debit
    ) -> ParseResult {
        ParseResult(
            rawMessage: raw,
            senderId: senderId,
            bankId: bankId,
            importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: amountMinor, currency: .omr), confidence: .high),
            direction: ParsedField(value: direction, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: .high),
            accountRef: ParsedField(value: accountRef, confidence: .high)
        )
    }

    private enum TestError: Error { case notStored }

    private func storedTransaction(
        _ outcome: IngestionService.Outcome, file: StaticString = #filePath, line: UInt = #line
    ) throws -> Transaction {
        switch outcome {
        case .stored(let tx), .storedForReview(let tx, _):
            return tx
        default:
            XCTFail("expected a stored transaction, got \(outcome)", file: file, line: line)
            throw TestError.notStored
        }
    }

    // MARK: - Key derivation

    func testKeyUsesBankIdAndRef() {
        XCTAssertEqual(makeMapper().key(for: result()), "bank-muscat#1234")
    }

    func testKeyFallsBackToSenderWhenBankUnknown() {
        XCTAssertEqual(makeMapper().key(for: result(senderId: "Sohar", bankId: nil, accountRef: "9")), "sohar#9")
    }

    func testKeyIsBankOnlyWhenNoRef() {
        XCTAssertEqual(makeMapper().key(for: result(accountRef: nil)), "bank-muscat")
    }

    func testKeyNilWhenNoOrigin() {
        XCTAssertNil(makeMapper().key(for: result(senderId: nil, bankId: nil)))
    }

    func testKeyNormalizesCaseAndWhitespace() {
        let a = makeMapper().key(for: result(senderId: "  BANKMUSCAT ", bankId: nil, accountRef: "1234"))
        let b = makeMapper().key(for: result(senderId: "bankmuscat", bankId: nil, accountRef: "1234"))
        XCTAssertEqual(a, b)
        XCTAssertEqual(a, "bankmuscat#1234")
    }

    // MARK: - Resolution

    func testMappedAccountIdNilForUnknownAndRecordsNoPending() {
        let mapper = makeMapper()
        XCTAssertNil(mapper.mappedAccountId(for: result()))
        XCTAssertTrue(mapper.pendingMappings().isEmpty, "a pure read must not create a pending request")
    }

    func testResolveForIngestionUnknownReturnsInboxAndRecordsPending() {
        let mapper = makeMapper()
        XCTAssertEqual(mapper.resolveForIngestion(result()), inbox)
        let pending = mapper.pendingMappings()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.key, "bank-muscat#1234")
        XCTAssertEqual(pending.first?.displayName, "Bank Muscat •••• 1234")
    }

    func testRepeatedUnknownRecordsSinglePending() {
        let mapper = makeMapper()
        _ = mapper.resolveForIngestion(result(raw: "a"))
        _ = mapper.resolveForIngestion(result(raw: "b"))   // same sender+ref, different text
        XCTAssertEqual(mapper.pendingMappings().count, 1)
    }

    func testNoOriginResolvesToInboxWithoutPending() {
        let mapper = makeMapper()
        XCTAssertEqual(mapper.resolveForIngestion(result(senderId: nil, bankId: nil)), inbox)
        XCTAssertTrue(mapper.pendingMappings().isEmpty, "an unidentifiable sender can't be prompted for")
    }

    // MARK: - Assignment + auto-map

    func testAssignMapsSenderAndClearsPending() {
        let mapper = makeMapper()
        _ = mapper.resolveForIngestion(result())
        let account = UUID()

        mapper.assign(account, toKey: "bank-muscat#1234")

        XCTAssertEqual(mapper.mappedAccountId(for: result()), account)
        XCTAssertEqual(mapper.resolveForIngestion(result(raw: "later")), account, "subsequent messages auto-map")
        XCTAssertTrue(mapper.pendingMappings().isEmpty)
    }

    func testAsResolverUsesMappingsThenInbox() {
        let mapper = makeMapper()
        let resolver = mapper.asResolver
        XCTAssertEqual(resolver(result()), inbox)
        let account = UUID()
        mapper.assign(account, toKey: "bank-muscat#1234")
        XCTAssertEqual(resolver(result()), account)
    }

    // MARK: - Persistence across launches

    func testMappingPersistsAcrossMapperInstances() {
        let store = InMemoryAccountMappingStore()
        let account = UUID()

        AccountMapper(fallbackAccountId: inbox, store: store).assign(account, toKey: "bank-muscat#1234")
        let relaunched = AccountMapper(fallbackAccountId: inbox, store: store)   // simulates a fresh launch

        XCTAssertEqual(relaunched.mappedAccountId(for: result()), account)
    }

    // MARK: - End-to-end through IngestionService (the done-when)

    func testIngestionRoutesUnknownToInboxThenAutoMapsAfterAssignment() async throws {
        let store = try makeStore()
        let mapper = makeMapper()
        let engine = ParsingEngine(templates: [BankMuscatTemplate()])
        let service = IngestionService(parser: engine, repository: store, resolveAccountId: mapper.asResolver)

        let samples = try loadBankFixtures("BankMuscat").samples
        let debit = try XCTUnwrap(samples.first { $0.type == "debit" })
        let credit = try XCTUnwrap(samples.first { $0.type == "credit" })

        // 1) Unknown sender → inbox account, and a one-time mapping prompt appears.
        let first = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        XCTAssertEqual(try storedTransaction(first).accountId, inbox)
        let pending = mapper.pendingMappings()
        XCTAssertEqual(pending.count, 1)

        // 2) User maps that sender to a real account.
        let account = UUID()
        mapper.assign(account, to: try XCTUnwrap(pending.first))

        // 3) A subsequent message from the same sender+card auto-maps.
        let second = try await service.ingest(rawMessage: credit.raw, senderId: credit.senderId, source: .shortcutsSMS)
        XCTAssertEqual(try storedTransaction(second).accountId, account,
                       "subsequent messages auto-map to the assigned account")
        XCTAssertTrue(mapper.pendingMappings().isEmpty)
    }

    // MARK: - JI-09 re-home on assign (AccountMappingView.reassignInboxTransactions)

    func testReassignInboxTransactionsMovesOnlyInboxRows() async throws {
        let store = try makeStore()
        let engine = ParsingEngine(templates: [BankMuscatTemplate()])
        let mapper = makeMapper()
        let service = IngestionService(parser: engine, repository: store, resolveAccountId: mapper.asResolver)

        // One transaction lands in the shared inbox (unmapped sender).
        let samples = try loadBankFixtures("BankMuscat").samples
        let debit = try XCTUnwrap(samples.first { $0.type == "debit" })
        let outcome = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        let inboxTransaction = try storedTransaction(outcome)
        XCTAssertEqual(inboxTransaction.accountId, inbox)

        // A second transaction already lives on a real account and must be left alone by the sweep.
        let otherAccount = UUID()
        let untouched = Transaction(
            accountId: otherAccount, amount: Money(amountMinor: 1_000, currency: .omr),
            direction: .debit, date: Date()
        )
        try await store.insert(untouched)

        let target = UUID()
        await AccountMappingView.reassignInboxTransactions(to: target, inboxAccountId: inbox, repository: store)

        let all = try await store.fetchAll()
        let moved = try XCTUnwrap(all.first { $0.id == inboxTransaction.id })
        XCTAssertEqual(moved.accountId, target, "the inbox transaction is re-homed to the newly assigned account")
        let other = try XCTUnwrap(all.first { $0.id == untouched.id })
        XCTAssertEqual(other.accountId, otherAccount, "a transaction already on a real account is left untouched")
    }

    func testReassignInboxTransactionsNoOpWhenRepositoryIsntBatchCapable() async throws {
        // A repository that doesn't conform to BatchUpdatingTransactionRepository (e.g. the plain
        // in-memory test double) must be a safe no-op, not a crash — the view only casts optionally.
        let repo = InMemoryTransactionRepository()
        let unmoved = Transaction(accountId: inbox, amount: Money(amountMinor: 500, currency: .omr),
                                   direction: .debit, date: Date())
        try await repo.insert(unmoved)

        await AccountMappingView.reassignInboxTransactions(to: UUID(), inboxAccountId: inbox, repository: repo)

        let all = try await repo.fetchAll()
        XCTAssertEqual(all.first?.accountId, inbox, "no batch conformance ⇒ transactions are left exactly where they were")
    }

    func testReassignedToAccountPreservesEveryOtherField() {
        let original = Transaction(
            accountId: UUID(), amount: Money(amountMinor: 2_500, currency: .omr), direction: .credit,
            date: Date(timeIntervalSince1970: 1_700_000_000), merchantName: "LULU", categoryId: UUID(),
            confidence: .medium, note: "note", location: "Muscat", rawMessage: "raw",
            excludedFromReports: true, isBusiness: true, tags: ["gift"], reference: "REF-1"
        )
        let target = UUID()
        let moved = original.reassignedToAccount(target)

        XCTAssertEqual(moved.accountId, target)
        XCTAssertEqual(moved.id, original.id)
        XCTAssertEqual(moved.amount, original.amount)
        XCTAssertEqual(moved.direction, original.direction)
        XCTAssertEqual(moved.merchantName, original.merchantName)
        XCTAssertEqual(moved.categoryId, original.categoryId)
        XCTAssertEqual(moved.confidence, original.confidence)
        XCTAssertEqual(moved.note, original.note)
        XCTAssertEqual(moved.location, original.location)
        XCTAssertEqual(moved.rawMessage, original.rawMessage)
        XCTAssertEqual(moved.excludedFromReports, original.excludedFromReports)
        XCTAssertEqual(moved.isBusiness, original.isBusiness)
        XCTAssertEqual(moved.tags, original.tags)
        XCTAssertEqual(moved.reference, original.reference)
    }
}
