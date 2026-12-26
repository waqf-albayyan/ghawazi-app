// FB2-78 — a forwarded bank message must be parsed and LOGGED FOR REAL even when finance content is
// currently invisible (stealth balances, demo mode, app-switcher blur, or a Focus filter). Those are
// DISPLAY-only states; ingestion persists to the store independent of them.
import XCTest
import SwiftData
@testable import Ghawazi

final class IngestionVisibilityTests: XCTestCase {

    private func money(_ m: Int64) -> Money { Money(amountMinor: m, currency: .omr) }
    private func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }

    private func makeStore() throws -> TransactionStore {
        let container = try ModelContainer(for: Schema([TransactionDTO.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return TransactionStore(modelContainer: container)
    }

    private final class SingleParser: MessageParser, @unchecked Sendable {
        private let parsed: ParseResult?
        init(_ parsed: ParseResult?) { self.parsed = parsed }
        func parse(rawMessage: String, senderId: String?, source: ImportSource) async throws -> ParseResult? { parsed }
    }

    private func result(amount minor: Int64) -> ParseResult {
        ParseResult(
            rawMessage: "m", importSource: .shortcutsSMS,
            amount: ParsedField(value: money(minor), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: at(1000), confidence: .high),
            balance: ParsedField(value: money(100_000), confidence: .high)
        )
    }

    func testForwardedMessageIsLoggedForRealWhileFinanceContentHidden() async throws {
        // Turn stealth ON (the strongest "finance content hidden" display state we persist via defaults).
        let defaults = UserDefaults.standard
        let key = HomeViewModel.balanceHiddenDefaultsKey
        let prior = defaults.object(forKey: key)
        defaults.set(true, forKey: key)
        defer { if let prior { defaults.set(prior, forKey: key) } else { defaults.removeObject(forKey: key) } }

        let store = try makeStore()
        let acct = UUID()
        let service = IngestionService(parser: SingleParser(result(amount: 5_000)),
                                       repository: store, resolveAccountId: { _ in acct })

        let outcome = try await service.ingest(rawMessage: "m")
        guard case .stored = outcome else { return XCTFail("expected .stored, got \(outcome)") }

        // The transaction is actually in the persistent store — invisible ≠ not recorded.
        let all = try await store.fetchAll()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.amount.amountMinor, 5_000)
    }
}
