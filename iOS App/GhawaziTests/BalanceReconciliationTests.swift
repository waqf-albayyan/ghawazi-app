// v0.13.7 — balance reconciliation: prior_balance ± amount == stated balance → boost to high confidence.
import XCTest
import SwiftData
@testable import Ghawazi

final class BalanceReconciliationTests: XCTestCase {

    private let omr = Currency.omr
    private func money(_ minor: Int64, _ currency: Currency = .omr) -> Money { Money(amountMinor: minor, currency: currency) }
    private func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }

    // MARK: - Pure ledger

    func testReconcilesWhenBalanceMatches() {
        var ledger = BalanceLedger()
        let acct = UUID()
        // JI-16 (was ACC-26): the first message on a chain seeds it — back-computing the implied prior
        // (parsedBalance − delta) — but is NOT self-corroborated: there is nothing outside the message
        // itself to check it against, so it returns `nil` (no boost, no penalty), not `true`.
        XCTAssertNil(ledger.reconcile(accountId: acct, amount: money(5_000), direction: .debit,
                                      parsedBalance: money(100_000), date: at(1000)))
        // Debit 3.000 from 100.000 → 97.000; the message states 97.000 and now has a genuine,
        // message-external prior (seeded above) to reconcile against → `true`.
        XCTAssertEqual(ledger.reconcile(accountId: acct, amount: money(3_000), direction: .debit,
                                        parsedBalance: money(97_000), date: at(2000)), true)
    }

    func testCreditReconciles() {
        var ledger = BalanceLedger()
        let acct = UUID()
        _ = ledger.reconcile(accountId: acct, amount: money(5_000), direction: .debit, parsedBalance: money(100_000), date: at(1000))
        XCTAssertEqual(ledger.reconcile(accountId: acct, amount: money(50_000), direction: .credit,
                                        parsedBalance: money(150_000), date: at(2000)), true)
    }

    func testMismatchReturnsFalse() {
        var ledger = BalanceLedger()
        let acct = UUID()
        _ = ledger.reconcile(accountId: acct, amount: money(5_000), direction: .debit, parsedBalance: money(100_000), date: at(1000))
        // Expected 97.000, but the message states 95.000 → contradiction.
        XCTAssertEqual(ledger.reconcile(accountId: acct, amount: money(3_000), direction: .debit,
                                        parsedBalance: money(95_000), date: at(2000)), false)
    }

    func testNoBalanceReturnsNil() {
        var ledger = BalanceLedger()
        XCTAssertNil(ledger.reconcile(accountId: UUID(), amount: money(5_000), direction: .debit, parsedBalance: nil, date: at(1000)))
    }

    func testOutOfOrderDoesNotReconcileOrOverwriteNewerBalance() {
        var ledger = BalanceLedger()
        let acct = UUID()
        _ = ledger.reconcile(accountId: acct, amount: money(5_000), direction: .debit, parsedBalance: money(100_000), date: at(2000))
        // An older message: doesn't reconcile and must not overwrite the newer known balance.
        XCTAssertNil(ledger.reconcile(accountId: acct, amount: money(3_000), direction: .debit,
                                      parsedBalance: money(90_000), date: at(1000)))
        XCTAssertEqual(ledger.knownBalance(accountId: acct)?.amountMinor, 100_000)
    }

    func testCodableRoundTrip() throws {
        var ledger = BalanceLedger()
        let acct = UUID()
        _ = ledger.reconcile(accountId: acct, amount: money(5_000), direction: .debit, parsedBalance: money(100_000), date: at(1000))
        let restored = try JSONDecoder().decode(BalanceLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertEqual(restored.knownBalance(accountId: acct)?.amountMinor, 100_000)
    }

    // MARK: - Integration through IngestionService

    private func makeStore() throws -> TransactionStore {
        let container = try ModelContainer(for: Schema([TransactionDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return TransactionStore(modelContainer: container)
    }

    private final class SequenceParser: MessageParser, @unchecked Sendable {
        private var results: [ParseResult?]
        private var index = 0
        init(_ results: [ParseResult?]) { self.results = results }
        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? {
            defer { index += 1 }
            return index < results.count ? results[index] : nil
        }
    }

    private func result(raw: String, amount minor: Int64, direction: TransactionDirection,
                        balance: Int64, at t: TimeInterval, confidence: Confidence) -> ParseResult {
        ParseResult(
            rawMessage: raw, importSource: .shortcutsSMS,
            amount: ParsedField(value: money(minor), confidence: confidence),
            direction: ParsedField(value: direction, confidence: confidence),
            date: ParsedField(value: at(t), confidence: confidence),
            balance: ParsedField(value: money(balance), confidence: confidence)
        )
    }

    func testReconcilingParseIsBoostedToHighAndAutoAccepted() async throws {
        let store = try makeStore()
        let acct = UUID()
        let seed = result(raw: "m1", amount: 5_000, direction: .debit, balance: 100_000, at: 1000, confidence: .high)
        // Medium confidence, but it reconciles (100.000 − 3.000 == 97.000) → should boost to high.
        let reconciling = result(raw: "m2", amount: 3_000, direction: .debit, balance: 97_000, at: 2000,
                                 confidence: Confidence(level: .medium, score: 0.6))
        let service = IngestionService(parser: SequenceParser([seed, reconciling]), repository: store,
                                       resolveAccountId: { _ in acct })
        _ = try await service.ingest(rawMessage: "m1")          // seeds the running balance
        let outcome = try await service.ingest(rawMessage: "m2")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.confidence.level, .high)
    }

    func testNonReconcilingLowConfidenceStillGoesToReview() async throws {
        let store = try makeStore()
        let acct = UUID()
        let seed = result(raw: "m1", amount: 5_000, direction: .debit, balance: 100_000, at: 1000, confidence: .high)
        // Low confidence AND the balance doesn't reconcile → confidence untouched → routes to review.
        let mismatch = result(raw: "m2", amount: 3_000, direction: .debit, balance: 90_000, at: 2000, confidence: .low)
        let service = IngestionService(parser: SequenceParser([seed, mismatch]), repository: store,
                                       resolveAccountId: { _ in acct })
        _ = try await service.ingest(rawMessage: "m1")
        let outcome = try await service.ingest(rawMessage: "m2")
        guard case .storedForReview = outcome else { return XCTFail("expected .storedForReview, got \(outcome)") }
    }
}
