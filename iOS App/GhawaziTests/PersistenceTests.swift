// Verifies v0.1.5 persistence: Transaction saves to SwiftData and re-fetches identically.
// All tests use an in-memory container — no disk I/O, no test isolation issues.
import XCTest
import SwiftData
@testable import Ghawazi

final class PersistenceTests: XCTestCase {

    // MARK: - Fixture

    func testConditionalPairRejectsCounterpartEditWithoutChangingEitherLeg() async throws {
        let repo = try makeStore()
        let accounts = AccountStore(modelContainer: repo.modelContainer)
        let from = Account(name: "Source", type: .debit, currency: .omr)
        let to = Account(name: "Destination", type: .debit, currency: .omr)
        try await accounts.insert(from)
        try await accounts.insert(to)
        let amount = Money(amountMinor: 7_500, currency: .omr)
        let debit = Transaction(accountId: from.id, amount: amount, direction: .debit, date: Date())
        let credit = Transaction(accountId: to.id, amount: amount, direction: .credit, date: Date())
        try await repo.insert(debit)
        try await repo.insert(credit)
        var editedCredit = credit
        editedCredit.note = "User changed this row"
        try await repo.update(editedCredit)
        var pairedDebit = debit
        var pairedCredit = credit
        pairedDebit.linkedTransferId = credit.id
        pairedCredit.linkedTransferId = debit.id
        do {
            try await repo.updatePair(pairedDebit, pairedCredit, ifUnchangedFrom: debit, and: credit)
            XCTFail("stale pair was accepted")
        } catch TransactionStoreError.stalePair {
            let persistedDebit = try await repo.fetch(id: debit.id)
            let persistedCredit = try await repo.fetch(id: credit.id)
            XCTAssertNil(persistedDebit?.linkedTransferId)
            XCTAssertEqual(persistedCredit?.note, editedCredit.note)
            XCTAssertNil(persistedCredit?.linkedTransferId)
        }
    }

    func testConditionalPairRejectsAnAccountArchivedAfterPreview() async throws {
        let repo = try makeStore()
        let accounts = AccountStore(modelContainer: repo.modelContainer)
        let from = Account(name: "Source", type: .debit, currency: .omr)
        var to = Account(name: "Destination", type: .debit, currency: .omr)
        try await accounts.insert(from)
        try await accounts.insert(to)
        let debit = makeTransaction(accountId: from.id, direction: .debit)
        let credit = makeTransaction(accountId: to.id, direction: .credit)
        try await repo.insert(debit)
        try await repo.insert(credit)
        to.isArchived = true
        try await accounts.update(to)
        var linkedDebit = debit
        linkedDebit.linkedTransferId = credit.id
        var linkedCredit = credit
        linkedCredit.linkedTransferId = debit.id
        do {
            try await repo.updatePair(linkedDebit, linkedCredit, ifUnchangedFrom: debit, and: credit)
            XCTFail("archived account was linked")
        } catch TransactionStoreError.stalePair {
            let persisted = try await repo.fetchAll()
            XCTAssertTrue(persisted.allSatisfy { $0.linkedTransferId == nil })
        }
        to.isArchived = false
        try await accounts.update(to)
        try await repo.updatePair(linkedDebit, linkedCredit, ifUnchangedFrom: debit, and: credit)
        let persisted = try await TransactionStore(modelContainer: repo.modelContainer).fetchAll()
        XCTAssertEqual(Set(persisted.compactMap(\.linkedTransferId)), Set([debit.id, credit.id]))
    }

    private func makeStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return TransactionStore(modelContainer: container)
    }

    private func makeTransaction(
        accountId: UUID = UUID(),
        amountMinor: Int64 = 5_500,
        direction: TransactionDirection = .debit,
        date: Date = Date(timeIntervalSinceReferenceDate: 1_000_000),
        merchantName: String? = "Carrefour",
        confidence: Confidence = Confidence(level: .high, score: 0.95),
        note: String? = nil,
        rawMessage: String? = nil
    ) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: amountMinor, currency: .omr),
            direction: direction,
            date: date,
            merchantName: merchantName,
            confidence: confidence,
            note: note,
            rawMessage: rawMessage,
            createdAt: Date(timeIntervalSinceReferenceDate: 0)
        )
    }

    // MARK: - Round-trip (the v0.1.5 done-when criterion)

    func testInsertAndFetchByIdReturnsIdenticalTransaction() async throws {
        let store = try makeStore()
        let tx = makeTransaction()

        try await store.insert(tx)
        let fetched = try await store.fetch(id: tx.id)

        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched, tx)
    }

    func testInsertPreservesAllScalarFields() async throws {
        let store = try makeStore()
        let categoryId = UUID()
        let tx = makeTransaction(
            amountMinor: 12_345,
            direction: .credit,
            merchantName: "شركة الوفاء",
            confidence: Confidence(level: .medium, score: 0.63),
            note: "reimbursement"
        )
        var txWithCategory = tx
        // Rebuild with categoryId (Transaction is a value type; reconstruct it)
        let full = Transaction(
            id: tx.id,
            accountId: tx.accountId,
            amount: tx.amount,
            direction: tx.direction,
            date: tx.date,
            merchantName: tx.merchantName,
            categoryId: categoryId,
            confidence: tx.confidence,
            note: tx.note,
            createdAt: tx.createdAt
        )

        try await store.insert(full)
        let fetched = try await store.fetch(id: full.id)

        XCTAssertEqual(fetched?.amount.amountMinor,       12_345)
        XCTAssertEqual(fetched?.amount.currency.code,     "OMR")
        XCTAssertEqual(fetched?.direction,                .credit)
        XCTAssertEqual(fetched?.merchantName,             "شركة الوفاء")
        XCTAssertEqual(fetched?.categoryId,               categoryId)
        XCTAssertEqual(fetched?.confidence.level,         .medium)
        XCTAssertEqual(fetched?.confidence.score ?? 0,    0.63, accuracy: 0.001)
        XCTAssertEqual(fetched?.note,                     "reimbursement")
    }

    // MARK: - CRUD

    func testFetchByIdReturnsNilForUnknownId() async throws {
        let store = try makeStore()
        let result = try await store.fetch(id: UUID())
        XCTAssertNil(result)
    }

    func testFetchAllReturnsAllInserted() async throws {
        let store = try makeStore()
        let t1 = makeTransaction()
        let t2 = makeTransaction()
        let t3 = makeTransaction()
        try await store.insert(t1)
        try await store.insert(t2)
        try await store.insert(t3)

        let all = try await store.fetchAll()
        XCTAssertEqual(all.count, 3)
    }

    func testUpdateMutatesStoredTransaction() async throws {
        let store = try makeStore()
        let tx = makeTransaction(merchantName: "Original")
        try await store.insert(tx)

        let updated = Transaction(
            id: tx.id,
            accountId: tx.accountId,
            amount: tx.amount,
            direction: tx.direction,
            date: tx.date,
            merchantName: "Updated",
            confidence: tx.confidence,
            createdAt: tx.createdAt
        )
        try await store.update(updated)

        let fetched = try await store.fetch(id: tx.id)
        XCTAssertEqual(fetched?.merchantName, "Updated")
    }

    func testUpdateNonExistentThrows() async throws {
        let store = try makeStore()
        let tx = makeTransaction()
        do {
            try await store.update(tx)
            XCTFail("Expected TransactionStoreError.notFound")
        } catch TransactionStoreError.notFound(let id) {
            XCTAssertEqual(id, tx.id)
        }
    }

    func testDeleteRemovesTransaction() async throws {
        let store = try makeStore()
        let tx = makeTransaction()
        try await store.insert(tx)
        try await store.delete(id: tx.id)

        let fetched = try await store.fetch(id: tx.id)
        XCTAssertNil(fetched)
    }

    func testDeleteNonExistentThrows() async throws {
        let store = try makeStore()
        do {
            try await store.delete(id: UUID())
            XCTFail("Expected TransactionStoreError.notFound")
        } catch is TransactionStoreError {
            // expected
        }
    }

    // MARK: - Query filtering

    func testQueryByAccountId() async throws {
        let store = try makeStore()
        let accountA = UUID()
        let accountB = UUID()
        try await store.insert(makeTransaction(accountId: accountA))
        try await store.insert(makeTransaction(accountId: accountA))
        try await store.insert(makeTransaction(accountId: accountB))

        let results = try await store.fetch(query: TransactionQuery(accountId: accountA))
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.accountId == accountA })
    }

    func testQueryByDateRange() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSinceReferenceDate: 0)
        try await store.insert(makeTransaction(date: base.addingTimeInterval(-86_400)))  // before
        try await store.insert(makeTransaction(date: base))                              // start
        try await store.insert(makeTransaction(date: base.addingTimeInterval(86_400)))   // inside
        try await store.insert(makeTransaction(date: base.addingTimeInterval(200_000)))  // after

        let q = TransactionQuery(from: base, to: base.addingTimeInterval(86_400))
        let results = try await store.fetch(query: q)
        XCTAssertEqual(results.count, 2)
    }

    func testQueryByMaxConfidenceLow() async throws {
        let store = try makeStore()
        try await store.insert(makeTransaction(confidence: .high))
        try await store.insert(makeTransaction(confidence: .medium))
        try await store.insert(makeTransaction(confidence: .low))

        let results = try await store.fetch(query: TransactionQuery(maxConfidenceLevel: .low))
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.confidence.level, .low)
    }

    func testQueryLimit() async throws {
        let store = try makeStore()
        for _ in 0..<6 { try await store.insert(makeTransaction()) }
        let results = try await store.fetch(query: TransactionQuery(limit: 4))
        XCTAssertEqual(results.count, 4)
    }

    // MARK: - J1-01/J1-02: keyset cursor paging — page 2+ must never fetch the whole table

    func testCursorQueryReturnsOnlyRowsStrictlyAfterCursor() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var ids: [UUID] = []
        for i in 0..<5 {
            let tx = makeTransaction(date: base.addingTimeInterval(TimeInterval(-i)))
            try await store.insert(tx)
            ids.append(tx.id)
        }
        // First page (limit 2): newest 2 rows.
        let first = try await store.fetch(query: TransactionQuery(limit: 2))
        XCTAssertEqual(first.map(\.id), Array(ids.prefix(2)))

        // Page 2 via the last row's cursor — must continue strictly after it, never repeating page 1.
        let cursor = TransactionCursor(date: first[1].date, createdAt: first[1].createdAt, id: first[1].id)
        let second = try await store.fetch(query: TransactionQuery(limit: 2, cursor: cursor))
        XCTAssertEqual(second.map(\.id), Array(ids[2..<4]))
        XCTAssertFalse(second.contains { $0.id == first[0].id || $0.id == first[1].id }, "no overlap across pages")
    }

    /// J1-02 — a run of rows sharing the same `date` (CSV/SMS imports that carry only a date, no time)
    /// must still page deterministically by tie-breaking on `createdAt` (matching the store's own sort),
    /// instead of a same-date row being duplicated or silently skipped across the cursor cut.
    func testCursorQueryTieBreaksSameDateRowsByCreatedAt() async throws {
        let store = try makeStore()
        let sameDate = Date(timeIntervalSinceReferenceDate: 2_000_000)
        var ids: [UUID] = []
        for i in 0..<4 {
            let tx = Transaction(
                accountId: UUID(),
                amount: Money(amountMinor: 1_000, currency: .omr),
                direction: .debit,
                date: sameDate,
                createdAt: Date(timeIntervalSinceReferenceDate: 1_000 - Double(i))   // descending createdAt
            )
            try await store.insert(tx)
            ids.append(tx.id)
        }
        let first = try await store.fetch(query: TransactionQuery(limit: 2))
        XCTAssertEqual(first.map(\.id), Array(ids.prefix(2)), "same-date rows still ordered by createdAt desc")

        let cursor = TransactionCursor(date: first[1].date, createdAt: first[1].createdAt, id: first[1].id)
        let second = try await store.fetch(query: TransactionQuery(limit: 10, cursor: cursor))
        XCTAssertEqual(second.map(\.id), Array(ids[2...]), "continues strictly after the cursor's createdAt")
    }

    // MARK: - J1-03: store-side search finds matches without a whole-table fetchLimit

    func testSearchTextFiltersInTheStoreItself() async throws {
        let store = try makeStore()
        try await store.insert(makeTransaction(merchantName: "Carrefour"))
        try await store.insert(makeTransaction(merchantName: "Lulu Hypermarket"))
        let results = try await store.fetch(query: TransactionQuery(searchText: "lulu"))
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.merchantName, "Lulu Hypermarket")
    }

    // MARK: - Raw-message retention (v0.4.6 — the done-when: delete raw, keep the transaction)

    func testRawMessageRoundTrips() async throws {
        let store = try makeStore()
        let tx = makeTransaction(rawMessage: "Bank Muscat: debited OMR 5.500 at LULU")
        try await store.insert(tx)
        let fetched = try await store.fetch(id: tx.id)
        XCTAssertEqual(fetched?.rawMessage, "Bank Muscat: debited OMR 5.500 at LULU")
    }

    func testDeleteRawMessageClearsTextButKeepsTransaction() async throws {
        let store = try makeStore()
        let tx = makeTransaction(merchantName: "Carrefour", rawMessage: "original source text")
        try await store.insert(tx)

        try await store.deleteRawMessage(id: tx.id)

        let fetched = try await store.fetch(id: tx.id)
        XCTAssertNotNil(fetched, "the structured transaction is kept")
        XCTAssertNil(fetched?.rawMessage, "the raw source is purged")
        XCTAssertEqual(fetched?.merchantName, "Carrefour", "structured fields survive")
        XCTAssertEqual(fetched?.amount.amountMinor, tx.amount.amountMinor)
    }

    func testDeleteRawMessageIsIdempotentWhenAlreadyNil() async throws {
        let store = try makeStore()
        let tx = makeTransaction(rawMessage: nil)
        try await store.insert(tx)
        try await store.deleteRawMessage(id: tx.id)   // nothing to purge — still succeeds
        let fetched = try await store.fetch(id: tx.id)
        XCTAssertNotNil(fetched)
        XCTAssertNil(fetched?.rawMessage)
    }

    func testDeleteRawMessageOnUnknownIdThrows() async throws {
        let store = try makeStore()
        do {
            try await store.deleteRawMessage(id: UUID())
            XCTFail("Expected TransactionStoreError.notFound")
        } catch is TransactionStoreError {
            // expected
        }
    }

    func testUpdateDoesNotChangeRawMessage() async throws {
        let store = try makeStore()
        let tx = makeTransaction(merchantName: "Original", rawMessage: "keep me")
        try await store.insert(tx)

        // An edit that carries a *different* rawMessage must not change the retained source.
        let edited = Transaction(
            id: tx.id,
            accountId: tx.accountId,
            amount: tx.amount,
            direction: tx.direction,
            date: tx.date,
            merchantName: "Edited",
            confidence: tx.confidence,
            rawMessage: "spoofed",
            createdAt: tx.createdAt
        )
        try await store.update(edited)

        let fetched = try await store.fetch(id: tx.id)
        XCTAssertEqual(fetched?.merchantName, "Edited", "ordinary fields update")
        XCTAssertEqual(fetched?.rawMessage, "keep me", "raw is retention-controlled — update leaves it")
    }

    // MARK: - DTO mapping correctness (OMR 3-decimal scale)

    func testOMRAmountPreservesThreeDecimalPlaces() async throws {
        let store = try makeStore()
        // OMR 1.250 = 1250 minor units — the 3-decimal scale must survive the DTO round-trip
        let tx = makeTransaction(amountMinor: 1_250)
        try await store.insert(tx)
        let fetched = try await store.fetch(id: tx.id)
        XCTAssertEqual(fetched?.amount.amountMinor, 1_250)
        XCTAssertEqual(fetched?.amount.currency.minorUnitScale, 3)
        XCTAssertEqual(fetched?.amount.decimalString, "1.250")
    }
}
