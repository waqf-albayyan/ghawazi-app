// Verifies v0.1.4 domain protocols: TransactionRepository (CRUD + query) and MessageParser.
// Uses lightweight in-memory doubles — no concrete persistence impl exists yet.
import XCTest
@testable import Ghawazi

// MARK: - In-memory test double

actor InMemoryTransactionRepository: TransactionRepository {
    private var store: [UUID: Transaction] = [:]

    func insert(_ transaction: Transaction) async throws {
        store[transaction.id] = transaction
    }

    func update(_ transaction: Transaction) async throws {
        guard let existing = store[transaction.id] else {
            throw RepositoryError.notFound(transaction.id)
        }
        // Mirror the real store's retention contract: update never changes rawMessage.
        var merged = transaction
        merged.rawMessage = existing.rawMessage
        store[transaction.id] = merged
    }

    func delete(id: UUID) async throws {
        guard store[id] != nil else {
            throw RepositoryError.notFound(id)
        }
        store.removeValue(forKey: id)
    }

    func deleteRawMessage(id: UUID) async throws {
        guard var transaction = store[id] else {
            throw RepositoryError.notFound(id)
        }
        transaction.rawMessage = nil
        store[id] = transaction
    }

    func fetch(id: UUID) async throws -> Transaction? {
        store[id]
    }

    func fetchAll() async throws -> [Transaction] {
        try await fetch(query: TransactionQuery())
    }

    func fetch(query: TransactionQuery) async throws -> [Transaction] {
        var results = Array(store.values)

        if let accountId = query.accountId {
            results = results.filter { $0.accountId == accountId }
        }
        if let categoryId = query.categoryId {
            results = results.filter { $0.categoryId == categoryId }
        }
        if let from = query.from {
            results = results.filter { $0.date >= from }
        }
        if let to = query.to {
            results = results.filter { $0.date <= to }
        }
        if let maxLevel = query.maxConfidenceLevel {
            let allowed = allowedLevels(upTo: maxLevel)
            results = results.filter { allowed.contains($0.confidence.level) }
        }
        if query.onlyUncategorized {
            results = results.filter { $0.categoryId == nil }
        }
        // perf-12 — honor the merchant/exact + NF-005 text/amount/direction predicates so the fake
        // filters identically to the SwiftData store's in-memory pass.
        if query.hasTextAmountDirectionFilter {
            results = results.filter { query.matchesTextAmountDirection($0) }
        }
        // J1-01/J1-02 — keyset cursor: strictly older than the cursor's `(date, createdAt)`, mirroring
        // `TransactionStore`'s predicate, so a test relying on this fake exercises the same paging cut.
        if let cursor = query.cursor {
            results = results.filter { $0.date < cursor.date || ($0.date == cursor.date && $0.createdAt < cursor.createdAt) }
        }
        // Repository ordering contract (PERF-11): newest-first (date desc, then createdAt desc), matching
        // TransactionStore.fetch(query:) — so the view model / makeRows never re-sort. Sort before the
        // limit so a windowed fetch returns the newest rows.
        results.sort { ($0.date, $0.createdAt) > ($1.date, $1.createdAt) }
        if let limit = query.limit {
            results = Array(results.prefix(limit))
        }
        return results
    }

    private func allowedLevels(upTo max: ConfidenceLevel) -> Set<ConfidenceLevel> {
        switch max {
        case .high:   return [.high, .medium, .low]
        case .medium: return [.medium, .low]
        case .low:    return [.low]
        }
    }
}

enum RepositoryError: Error {
    case notFound(UUID)
}

// MARK: - MessageParser test double

struct EchoParser: MessageParser {
    func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? {
        guard rawMessage.contains("debited") || rawMessage.contains("credited") else { return nil }
        return ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            importSource: source,
            amount: ParsedField(value: Money(amountMinor: 1000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(), confidence: .high)
        )
    }
}

// MARK: - Tests

final class ProtocolTests: XCTestCase {

    // MARK: TransactionRepository — CRUD

    func testInsertAndFetchById() async throws {
        let repo = InMemoryTransactionRepository()
        let tx = makeTransaction()
        try await repo.insert(tx)
        let fetched = try await repo.fetch(id: tx.id)
        XCTAssertEqual(fetched, tx)
    }

    func testUpdateReplacesExisting() async throws {
        let repo = InMemoryTransactionRepository()
        var tx = makeTransaction()
        try await repo.insert(tx)
        tx.merchantName = "Updated Merchant"
        try await repo.update(tx)
        let fetched = try await repo.fetch(id: tx.id)
        XCTAssertEqual(fetched?.merchantName, "Updated Merchant")
    }

    func testUpdateNonExistentThrows() async {
        let repo = InMemoryTransactionRepository()
        let tx = makeTransaction()
        do {
            try await repo.update(tx)
            XCTFail("Expected throw")
        } catch {
            XCTAssertTrue(error is RepositoryError)
        }
    }

    func testDeleteRemovesTransaction() async throws {
        let repo = InMemoryTransactionRepository()
        let tx = makeTransaction()
        try await repo.insert(tx)
        try await repo.delete(id: tx.id)
        let fetched = try await repo.fetch(id: tx.id)
        XCTAssertNil(fetched)
    }

    // MARK: TransactionRepository — raw-message retention (v0.4.6)

    func testDeleteRawMessageClearsItButKeepsTransaction() async throws {
        let repo = InMemoryTransactionRepository()
        var tx = makeTransaction()
        tx.rawMessage = "raw source"
        try await repo.insert(tx)

        try await repo.deleteRawMessage(id: tx.id)

        let fetched = try await repo.fetch(id: tx.id)
        XCTAssertNotNil(fetched, "transaction kept")
        XCTAssertNil(fetched?.rawMessage, "raw purged")
    }

    func testDeleteRawMessageUnknownThrows() async {
        let repo = InMemoryTransactionRepository()
        do {
            try await repo.deleteRawMessage(id: UUID())
            XCTFail("Expected throw")
        } catch {
            XCTAssertTrue(error is RepositoryError)
        }
    }

    func testUpdatePreservesRawMessage() async throws {
        let repo = InMemoryTransactionRepository()
        var tx = makeTransaction()
        tx.rawMessage = "keep"
        try await repo.insert(tx)

        tx.merchantName = "Edited"
        tx.rawMessage = "spoofed"   // an update must not change the retained source
        try await repo.update(tx)

        let fetched = try await repo.fetch(id: tx.id)
        XCTAssertEqual(fetched?.merchantName, "Edited")
        XCTAssertEqual(fetched?.rawMessage, "keep", "the double honors the same retention contract as the store")
    }

    func testFetchAllReturnsInserted() async throws {
        let repo = InMemoryTransactionRepository()
        let t1 = makeTransaction()
        let t2 = makeTransaction()
        try await repo.insert(t1)
        try await repo.insert(t2)
        let all = try await repo.fetchAll()
        XCTAssertEqual(all.count, 2)
    }

    // MARK: TransactionRepository — query filtering

    func testQueryFilterByAccountId() async throws {
        let repo = InMemoryTransactionRepository()
        let accountA = UUID()
        let accountB = UUID()
        try await repo.insert(makeTransaction(accountId: accountA))
        try await repo.insert(makeTransaction(accountId: accountA))
        try await repo.insert(makeTransaction(accountId: accountB))

        let results = try await repo.fetch(query: TransactionQuery(accountId: accountA))
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.accountId == accountA })
    }

    func testQueryFilterByDateRange() async throws {
        let repo = InMemoryTransactionRepository()
        let base = Date(timeIntervalSinceReferenceDate: 0)
        try await repo.insert(makeTransaction(date: base.addingTimeInterval(-86400))) // yesterday
        try await repo.insert(makeTransaction(date: base))                            // epoch
        try await repo.insert(makeTransaction(date: base.addingTimeInterval(86400)))  // tomorrow

        let q = TransactionQuery(from: base, to: base.addingTimeInterval(86400))
        let results = try await repo.fetch(query: q)
        XCTAssertEqual(results.count, 2)
    }

    func testQueryFilterByMaxConfidenceLow() async throws {
        let repo = InMemoryTransactionRepository()
        try await repo.insert(makeTransaction(confidence: .high))
        try await repo.insert(makeTransaction(confidence: .medium))
        try await repo.insert(makeTransaction(confidence: .low))

        let results = try await repo.fetch(query: TransactionQuery(maxConfidenceLevel: .low))
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.confidence.level, .low)
    }

    func testQueryFilterByMaxConfidenceMedium() async throws {
        let repo = InMemoryTransactionRepository()
        try await repo.insert(makeTransaction(confidence: .high))
        try await repo.insert(makeTransaction(confidence: .medium))
        try await repo.insert(makeTransaction(confidence: .low))

        let results = try await repo.fetch(query: TransactionQuery(maxConfidenceLevel: .medium))
        XCTAssertEqual(results.count, 2)
    }

    func testQueryLimit() async throws {
        let repo = InMemoryTransactionRepository()
        for _ in 0..<5 { try await repo.insert(makeTransaction()) }
        let results = try await repo.fetch(query: TransactionQuery(limit: 3))
        XCTAssertEqual(results.count, 3)
    }

    // MARK: MessageParser

    func testParserReturnsResultForKnownMessage() async throws {
        let parser = EchoParser()
        let result = try await parser.parse(
            rawMessage: "Your account was debited OMR 5.500",
            senderId: "BankMuscat-OM",
            source: .shortcutsSMS
        )
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.hasRequiredFields)
    }

    func testParserReturnsNilForUnrecognizedMessage() async throws {
        let parser = EchoParser()
        let result = try await parser.parse(
            rawMessage: "Your OTP is 123456. Do not share it.",
            senderId: "BankMuscat-OM",
            source: .shortcutsSMS
        )
        XCTAssertNil(result)
    }

    // MARK: - Helpers

    private func makeTransaction(
        accountId: UUID = UUID(),
        date: Date = Date(timeIntervalSinceReferenceDate: 0),
        confidence: Confidence = .high
    ) -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: 5500, currency: .omr),
            direction: .debit,
            date: date,
            confidence: confidence,
            createdAt: Date(timeIntervalSinceReferenceDate: 0)
        )
    }
}
