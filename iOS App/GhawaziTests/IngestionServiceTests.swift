// v0.3.0-alpha — Ingestion service.
// Done-when: feeding a raw message creates a stored transaction (or a ReviewItem if low-confidence),
// with dedupe applied. These tests drive the choke point with a stub parser (for precise control of
// confidence/duplicate cases) and once end-to-end through the real engine + in-memory SwiftData store.
import XCTest
import SwiftData
@testable import Ghawazi

final class IngestionServiceTests: XCTestCase {

    // MARK: - Fixtures

    /// In-memory SwiftData store (same pattern as PersistenceTests) — no disk, no isolation issues.
    private func makeStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return TransactionStore(modelContainer: container)
    }

    /// A parser returning a fixed result regardless of input — lets each test pin the exact
    /// `ParseResult` (or `nil`) the pipeline must handle.
    private struct StubParser: MessageParser {
        let result: ParseResult?
        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? {
            result
        }
    }

    /// A transaction-shaped `ParseResult`. `fieldConfidence` drives `overallConfidence` (and thus the
    /// stored transaction's confidence / review routing).
    private func txResult(
        raw: String = "raw",
        amountMinor: Int64 = 25_500,
        direction: TransactionDirection = .debit,
        date: Date = Date(timeIntervalSince1970: 1_700_000_000),
        accountRef: String? = "1234",
        merchant: String? = "LULU HYPERMARKET",
        fieldConfidence: Confidence = .high
    ) -> ParseResult {
        ParseResult(
            rawMessage: raw,
            senderId: nil,
            bankId: "bank-muscat",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: amountMinor, currency: .omr), confidence: fieldConfidence),
            direction: ParsedField(value: direction, confidence: fieldConfidence),
            date: ParsedField(value: date, confidence: fieldConfidence),
            merchant: ParsedField(value: merchant, confidence: fieldConfidence),
            accountRef: ParsedField(value: accountRef, confidence: fieldConfidence)
        )
    }

    private func makeService(
        parser: MessageParser,
        store: TransactionStore,
        accountId: UUID = UUID()
    ) -> IngestionService {
        IngestionService(parser: parser, repository: store, resolveAccountId: { _ in accountId })
    }

    // MARK: - Store path (the done-when)

    func testHighConfidenceMessageIsStored() async throws {
        let store = try makeStore()
        let accountId = UUID()
        let result = txResult(fieldConfidence: .high)
        let service = makeService(parser: StubParser(result: result), store: store, accountId: accountId)

        let outcome = try await service.ingest(rawMessage: "Bank Muscat: debited OMR 25.500")

        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.accountId, accountId, "account comes from the injected resolver")
        XCTAssertEqual(tx.amount.amountMinor, 25_500)
        XCTAssertEqual(tx.direction, .debit)
        XCTAssertEqual(tx.merchantName, "LULU HYPERMARKET", "parsed merchant carried through verbatim")
        XCTAssertEqual(tx.confidence.level, .high)
        XCTAssertEqual(tx.rawMessage, result.rawMessage, "the original source is retained for audit (v0.4.6)")

        let stored = try await store.fetchAll()
        XCTAssertEqual(stored, [tx], "exactly the returned transaction is persisted")
    }

    func testMediumConfidenceStoresWithoutReview() async throws {
        let store = try makeStore()
        let result = txResult(fieldConfidence: Confidence(level: .medium, score: 0.6))
        let service = makeService(parser: StubParser(result: result), store: store)

        let outcome = try await service.ingest(rawMessage: "m")

        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.confidence.level, .medium, "medium is accepted quietly — no review item")
        let storedMedium = try await store.fetchAll()
        XCTAssertEqual(storedMedium.count, 1)
    }

    func testLowConfidenceMessageIsStoredAndRoutedToReview() async throws {
        let store = try makeStore()
        let result = txResult(fieldConfidence: .low)
        let service = makeService(parser: StubParser(result: result), store: store)

        let outcome = try await service.ingest(rawMessage: "barely parseable")

        guard case .storedForReview(let tx, let review) = outcome else {
            return XCTFail("expected .storedForReview, got \(outcome)")
        }
        XCTAssertEqual(tx.confidence.level, .low)
        XCTAssertEqual(review.transactionId, tx.id, "review item points at the stored transaction")
        XCTAssertEqual(review.status, .pending)
        XCTAssertEqual(review.parseResult, result, "review retains the parse for the detail screen")

        // The low-confidence transaction is queryable immediately (accept-with-badge policy).
        let stored = try await store.fetchAll()
        XCTAssertEqual(stored, [tx])
    }

    // MARK: - Dedupe (re-submitting the same message yields no second transaction)

    func testIdenticalResendIsDuplicateAndStoresOnce() async throws {
        let store = try makeStore()
        let service = makeService(parser: StubParser(result: txResult()), store: store)
        let raw = "Bank Muscat: Your account XXXXXX1234 has been debited OMR 25.500"

        let first  = try await service.ingest(rawMessage: raw)
        let second = try await service.ingest(rawMessage: raw)

        guard case .stored = first else { return XCTFail("first should store, got \(first)") }
        XCTAssertEqual(second, .duplicate)
        let storedAfterResend = try await store.fetchAll()
        XCTAssertEqual(storedAfterResend.count, 1, "the re-send must not create a second transaction")
    }

    func testWhitespaceAndCaseVariantIsDuplicate() async throws {
        let store = try makeStore()
        let service = makeService(parser: StubParser(result: txResult()), store: store)

        _ = try await service.ingest(rawMessage: "OMR 25.500 debited at LULU")
        let second = try await service.ingest(rawMessage: "  omr 25.500   DEBITED at lulu\n")

        XCTAssertEqual(second, .duplicate, "trivial transport differences are not a new transaction")
        let storedAfterVariant = try await store.fetchAll()
        XCTAssertEqual(storedAfterVariant.count, 1)
    }

    func testForwardedSameTransactionIsDuplicateBySignature() async throws {
        let store = try makeStore()
        // Parser yields the same transaction fields for both inputs; only the incoming text differs.
        let service = makeService(parser: StubParser(result: txResult()), store: store)

        let first  = try await service.ingest(rawMessage: "Bank Muscat: debited OMR 25.500 at LULU")
        let second = try await service.ingest(rawMessage: "Fwd: debited OMR 25.500 via Shortcuts")

        guard case .stored = first else { return XCTFail("first should store, got \(first)") }
        XCTAssertEqual(second, .duplicate, "different text, identical transaction → one transaction")
        let storedAfterForward = try await store.fetchAll()
        XCTAssertEqual(storedAfterForward.count, 1)
    }

    // MARK: - Unrecognized input

    func testUnknownMessageStoresNothingThenDedupes() async throws {
        let store = try makeStore()
        let service = makeService(parser: StubParser(result: nil), store: store)  // parser declines

        let first  = try await service.ingest(rawMessage: "Your OTP is 123456")
        let second = try await service.ingest(rawMessage: "Your OTP is 123456")

        XCTAssertEqual(first, .unrecognized, "nothing storable → routed to manual entry")
        XCTAssertEqual(second, .duplicate, "identical unparseable text is not re-processed")
        let storedAfterUnknown = try await store.fetchAll()
        XCTAssertTrue(storedAfterUnknown.isEmpty)
    }

    func testBalanceOnlyNoticeIsUnrecognized() async throws {
        let store = try makeStore()
        // A recognized message that is not a transaction: no amount/direction/date.
        let balance = ParseResult(
            rawMessage: "balance is OMR 1,234.560",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: nil, confidence: .low),
            direction: ParsedField(value: nil, confidence: .low),
            date: ParsedField(value: nil, confidence: .low),
            balance: ParsedField(value: Money(amountMinor: 1_234_560, currency: .omr), confidence: .high)
        )
        let service = makeService(parser: StubParser(result: balance), store: store)

        let outcome = try await service.ingest(rawMessage: balance.rawMessage)

        XCTAssertEqual(outcome, .unrecognized, "a balance-only notice has no transaction to store")
        let storedAfterBalance = try await store.fetchAll()
        XCTAssertTrue(storedAfterBalance.isEmpty)
    }

    // MARK: - End-to-end through the real engine + store

    /// The done-when, exercised with the production `ParsingEngine` and a real (in-memory) store:
    /// a fixture SMS ingests once and stores a transaction; re-forwarding it stores nothing more.
    func testRealEngineIngestsFixtureOnceAndDedupesResend() async throws {
        let store = try makeStore()
        let engine = ParsingEngine(templates: [BankMuscatTemplate()])
        let service = makeService(parser: engine, store: store)

        let debit = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "debit" })

        let first  = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        let second = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)

        switch first {
        case .stored, .storedForReview:
            break  // confidence level depends on the template; either way it is stored
        default:
            XCTFail("first ingest should store a transaction, got \(first)")
        }
        XCTAssertEqual(second, .duplicate, "the same SMS forwarded twice is one transaction")
        let storedAfterRealResend = try await store.fetchAll()
        XCTAssertEqual(storedAfterRealResend.count, 1)
    }

    func testRealEngineKeepsDistinctFixtureMessages() async throws {
        let store = try makeStore()
        let engine = ParsingEngine(templates: [BankMuscatTemplate()])
        let service = makeService(parser: engine, store: store)

        let samples = try loadBankFixtures("BankMuscat").samples
        let debit  = try XCTUnwrap(samples.first { $0.type == "debit" })
        let credit = try XCTUnwrap(samples.first { $0.type == "credit" })

        _ = try await service.ingest(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        _ = try await service.ingest(rawMessage: credit.raw, senderId: credit.senderId, source: .shortcutsSMS)

        let storedDistinct = try await store.fetchAll()
        XCTAssertEqual(storedDistinct.count, 2, "a distinct credit is not a duplicate of the debit")
    }

    // MARK: - JI-06 regression: the injected ledger + persist closure are actually wired

    func testInjectedLedgerPersistsAndIsRecognizedAfterRelaunch() async throws {
        let store = try makeStore()
        let raw = "Bank Muscat: debited OMR 25.500 at LULU"
        var persisted: DuplicateLedger?

        // "Process 1": ingest once, capturing exactly what the composition root would write to disk.
        let first = IngestionService(
            parser: StubParser(result: txResult(raw: raw)), repository: store,
            resolveAccountId: { _ in UUID() },
            persistDuplicateLedger: { persisted = $0 }
        )
        let outcome1 = try await first.ingest(rawMessage: raw)
        guard case .stored = outcome1 else { return XCTFail("expected .stored, got \(outcome1)") }
        let ledgerOnDisk = try XCTUnwrap(persisted, "JI-06: every ingest must persist the ledger")

        // "Process 2" (after a simulated relaunch): a fresh service instance seeded with the persisted
        // ledger — exactly what `ledger: DuplicateLedgerStore.load()` gives the real composition root —
        // must recognize the same SMS as already-seen instead of double-counting it.
        let second = IngestionService(
            parser: StubParser(result: txResult(raw: raw)), repository: store,
            resolveAccountId: { _ in UUID() },
            ledger: ledgerOnDisk
        )
        let outcome2 = try await second.ingest(rawMessage: raw)
        XCTAssertEqual(outcome2, .duplicate, "JI-06: a re-forward after relaunch must be caught via the persisted ledger")
        let storedAfterRelaunch = try await store.fetchAll()
        XCTAssertEqual(storedAfterRelaunch.count, 1, "still exactly one transaction — not double-counted")
    }

    // MARK: - P-01 regression: content fingerprint collapses cross-source, not same-source, repeats

    /// A parser stub that returns a different, pre-baked `ParseResult` per raw input — needed so the two
    /// messages differ in raw text/exact timestamp (never a ledger-level duplicate) while still sharing a
    /// content fingerprint (same amount/day/merchant).
    private struct KeyedParser: MessageParser {
        let results: [String: ParseResult]
        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? {
            results[rawMessage]
        }
    }

    func testSameSourceContentRepeatIsStoredNotCollapsed() async throws {
        let store = try makeStore()
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let morning = txResult(raw: "raw-morning", date: day, accountRef: "1234", merchant: "LULU")
        let afternoon = txResult(raw: "raw-afternoon", date: day.addingTimeInterval(4 * 3600), accountRef: "1234", merchant: "LULU")
        let parser = KeyedParser(results: [morning.rawMessage: morning, afternoon.rawMessage: afternoon])
        let service = makeService(parser: parser, store: store)

        let first = try await service.ingest(rawMessage: morning.rawMessage, source: .shortcutsSMS)
        let second = try await service.ingest(rawMessage: afternoon.rawMessage, source: .shortcutsSMS)

        guard case .stored = first else { return XCTFail("expected .stored, got \(first)") }
        guard case .stored = second else {
            return XCTFail("P-01: a same-source same-day repeat must be stored, got \(second)")
        }
        let stored = try await store.fetchAll()
        XCTAssertEqual(stored.count, 2, "P-01: two genuine same-day purchases via one channel must both be stored")
    }

    func testCrossSourceContentRepeatIsCollapsedToDuplicate() async throws {
        let store = try makeStore()
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let morning = txResult(raw: "raw-morning-2", date: day, accountRef: "5678", merchant: "LULU")
        let afternoon = txResult(raw: "raw-afternoon-2", date: day.addingTimeInterval(4 * 3600), accountRef: "5678", merchant: "LULU")
        let parser = KeyedParser(results: [morning.rawMessage: morning, afternoon.rawMessage: afternoon])
        let service = makeService(parser: parser, store: store)

        let first = try await service.ingest(rawMessage: morning.rawMessage, source: .shortcutsSMS)
        let second = try await service.ingest(rawMessage: afternoon.rawMessage, source: .email)

        guard case .stored = first else { return XCTFail("expected .stored, got \(first)") }
        XCTAssertEqual(second, .duplicate, "P-01: a DIFFERENT import source reporting the same content is NF-026's cross-path collapse")
        let stored = try await store.fetchAll()
        XCTAssertEqual(stored.count, 1)
    }

    // MARK: - JI-16 regression: the first balance message never self-corroborates

    func testFirstBalanceMessageDoesNotSelfCorroborateToHigh() async throws {
        let store = try makeStore()
        let acct = UUID()
        // Every required field starts at MEDIUM — if reconciliation wrongly boosted this (the ACC-26
        // bug), the stored confidence would read `.high` instead.
        let mediumField = Confidence(level: .medium, score: 0.6)
        let result = ParseResult(
            rawMessage: "first balance message",
            importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 25_500, currency: .omr), confidence: mediumField),
            direction: ParsedField(value: .debit, confidence: mediumField),
            date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: mediumField),
            balance: ParsedField(value: Money(amountMinor: 100_000, currency: .omr), confidence: .high)
        )
        let service = IngestionService(parser: StubParser(result: result), repository: store, resolveAccountId: { _ in acct })

        let outcome = try await service.ingest(rawMessage: result.rawMessage)

        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.confidence.level, .medium,
                       "JI-16: the FIRST message on a balance chain must not self-corroborate to .high")
    }

    // MARK: - JI-07 regression: a retry after a failed insert must still store

    /// Delegates everything to `inner` except `insert`, which throws `failures` times before succeeding —
    /// simulating a transient store failure so the retry path can be exercised.
    private final class FailFirstInsertRepository: TransactionRepository, @unchecked Sendable {
        struct SimulatedFailure: Error {}
        private let inner: TransactionRepository
        private var remainingFailures: Int
        init(inner: TransactionRepository, failures: Int = 1) {
            self.inner = inner
            self.remainingFailures = failures
        }
        func insert(_ transaction: Transaction) async throws {
            if remainingFailures > 0 { remainingFailures -= 1; throw SimulatedFailure() }
            try await inner.insert(transaction)
        }
        func update(_ transaction: Transaction) async throws { try await inner.update(transaction) }
        func delete(id: UUID) async throws { try await inner.delete(id: id) }
        func deleteRawMessage(id: UUID) async throws { try await inner.deleteRawMessage(id: id) }
        func fetch(id: UUID) async throws -> Transaction? { try await inner.fetch(id: id) }
        func fetch(query: TransactionQuery) async throws -> [Transaction] { try await inner.fetch(query: query) }
        func fetchAll() async throws -> [Transaction] { try await inner.fetchAll() }
    }

    func testRetryAfterFailedInsertStillStores() async throws {
        let realStore = try makeStore()
        let failingRepo = FailFirstInsertRepository(inner: realStore, failures: 1)
        let raw = "Bank Muscat: debited OMR 25.500 at LULU"
        let service = IngestionService(
            parser: StubParser(result: txResult(raw: raw)), repository: failingRepo, resolveAccountId: { _ in UUID() }
        )

        do {
            _ = try await service.ingest(rawMessage: raw)
            XCTFail("expected the first attempt to throw (simulated insert failure)")
        } catch is FailFirstInsertRepository.SimulatedFailure {
            // expected
        }

        let retryOutcome = try await service.ingest(rawMessage: raw)
        guard case .stored = retryOutcome else {
            return XCTFail("JI-07: a retry after a failed insert must succeed, got \(retryOutcome)")
        }
        let stored = try await realStore.fetchAll()
        XCTAssertEqual(stored.count, 1, "JI-07: exactly one transaction after the retry — none lost, none duplicated")
    }

    // MARK: - AI-4: collect-then-batch AI-fallback pass (ingest(messages:) with the real ParsingEngine)

    /// Records how many times the SINGLE-message vs. BATCHED extraction entry points are called, and
    /// resolves each message via a fixed per-raw-text mapping so a test can pin distinct recovered
    /// transactions per message. `@unchecked Sendable`: only used single-threaded within one test.
    private final class BatchRecordingAIClient: AIClient, @unchecked Sendable {
        let availability: AIAvailability = .available
        private(set) var singleCallCount = 0
        private(set) var batchCallCount = 0
        private(set) var lastBatchSize = 0
        private let extractionsByMessage: [String: AIExtraction]

        init(extractionsByMessage: [String: AIExtraction]) {
            self.extractionsByMessage = extractionsByMessage
        }

        func extractTransaction(rawMessage: String, senderId: String?) async -> AIExtraction? {
            singleCallCount += 1
            return extractionsByMessage[rawMessage]
        }

        func extractTransactions(_ items: [(rawMessage: String, senderId: String?)]) async -> [AIExtraction?] {
            batchCallCount += 1
            lastBatchSize = items.count
            return items.map { extractionsByMessage[$0.rawMessage] }
        }
    }

    func testBatchIngestSendsOneAIRequestForAllFallbackMessages() async throws {
        let store = try makeStore()
        let messages = [
            "totally unparseable message one",
            "totally unparseable message two",
            "totally unparseable message three",
        ]
        let extractions = Dictionary(uniqueKeysWithValues: messages.enumerated().map { index, message in
            (message, AIExtraction(
                amount: Money(amountMinor: Int64(1000 + index), currency: .omr),
                direction: .debit,
                date: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                merchant: "AI MERCHANT \(index)",
                confidence: Confidence(level: .high, score: 0.9)
            ))
        })
        let aiClient = BatchRecordingAIClient(extractionsByMessage: extractions)
        let engine = ParsingEngine(templates: [], aiClient: aiClient)
        let service = makeService(parser: engine, store: store)

        let outcomes = try await service.ingest(messages: messages)

        XCTAssertEqual(outcomes.count, 3)
        for (index, outcome) in outcomes.enumerated() {
            guard case .stored(let tx) = outcome else { return XCTFail("expected .stored at \(index), got \(outcome)") }
            XCTAssertEqual(tx.amount.amountMinor, Int64(1000 + index))
            XCTAssertEqual(tx.merchantName, "AI MERCHANT \(index)")
        }

        XCTAssertEqual(aiClient.batchCallCount, 1, "all 3 messages needing AI fallback must be sent as ONE batched request")
        XCTAssertEqual(aiClient.lastBatchSize, 3)
        XCTAssertEqual(aiClient.singleCallCount, 0, "the batched pass must never fall back to per-message AI calls")
    }

    func testBatchIngestSkipsAIEntirelyWhenNoMessageNeedsFallback() async throws {
        let store = try makeStore()
        let aiClient = BatchRecordingAIClient(extractionsByMessage: [:])
        // A precise bank template resolves every message deterministically — no AI fallback needed.
        let engine = ParsingEngine(templates: [BankMuscatTemplate()], aiClient: aiClient)
        let service = makeService(parser: engine, store: store)

        let samples = try loadBankFixtures("BankMuscat").samples
        let debit = try XCTUnwrap(samples.first { $0.type == "debit" })
        let credit = try XCTUnwrap(samples.first { $0.type == "credit" })

        _ = try await service.ingest(messages: [debit.raw, credit.raw], senderId: debit.senderId)

        XCTAssertEqual(aiClient.batchCallCount, 0, "no message needed AI fallback, so no batched request is made")
        XCTAssertEqual(aiClient.singleCallCount, 0)
    }

    func testBatchIngestMixesDeterministicAndAIFallbackMessages() async throws {
        let store = try makeStore()
        let fallbackMessage = "totally unparseable filler text"
        let aiClient = BatchRecordingAIClient(extractionsByMessage: [
            fallbackMessage: AIExtraction(
                amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
                date: Date(timeIntervalSince1970: 1_650_000_000), merchant: "AI MERCHANT",
                confidence: Confidence(level: .high, score: 0.9)
            ),
        ])
        let engine = ParsingEngine(templates: [BankMuscatTemplate()], aiClient: aiClient)
        let service = makeService(parser: engine, store: store)

        let debit = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "debit" })
        let outcomes = try await service.ingest(messages: [debit.raw, fallbackMessage], senderId: debit.senderId)

        XCTAssertEqual(outcomes.count, 2)
        switch outcomes[0] {
        case .stored, .storedForReview: break
        default: XCTFail("expected the deterministic template match to store, got \(outcomes[0])")
        }
        guard case .stored(let aiTx) = outcomes[1] else {
            return XCTFail("expected the AI-recovered message to store, got \(outcomes[1])")
        }
        XCTAssertEqual(aiTx.merchantName, "AI MERCHANT")

        XCTAssertEqual(aiClient.batchCallCount, 1, "the one message needing AI fallback is still sent via the batched path")
        XCTAssertEqual(aiClient.lastBatchSize, 1)
        XCTAssertEqual(aiClient.singleCallCount, 0)
    }
}
