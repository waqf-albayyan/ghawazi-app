// Last-4 assist (feature request, 2026-07-31) — integration tests through the real `IngestionService`
// pipeline for the `reattributeByReference` hook: the precedence rule (an existing sender→account mapping
// always wins — the hook must never even run for an already-resolved account) and the safety guarantee
// (a same-bank/same-last-4 ambiguity must leave the transaction unattributed AND must never have produced
// a balance adjustment). Synthetic messages only — no fixture reuse.
import XCTest
import SwiftData
@testable import Ghawazi

final class IngestionServiceLast4AttributionTests: XCTestCase {

    private func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }
    private func money(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: .omr) }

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

    /// Counts invocations so precedence (trap: mapper vs. last-4) can be asserted, not just inferred.
    private final class ReattributionSpy: @unchecked Sendable {
        private(set) var callCount = 0
        let accounts: [Account]
        init(accounts: [Account]) { self.accounts = accounts }

        func hook(_ transaction: Transaction, _ result: ParseResult) async -> Transaction {
            callCount += 1
            let institution = Institution.resolve(bankId: result.bankId)
            guard let matched = AccountReferenceAttributor.attribute(
                institution: institution, accountRef: result.accountRef.value, accounts: accounts
            ) else { return transaction }
            return transaction.withAccountId(matched.id)
        }
    }

    private func message(
        raw: String, amountMinor: Int64, direction: TransactionDirection, bankId: String, accountRef: String?,
        at t: TimeInterval
    ) -> ParseResult {
        ParseResult(
            rawMessage: raw, bankId: bankId, importSource: .shortcutsSMS,
            amount: ParsedField(value: money(amountMinor), confidence: .high),
            direction: ParsedField(value: direction, confidence: .high),
            date: ParsedField(value: at(t), confidence: .high),
            accountRef: ParsedField(value: accountRef, confidence: .high)
        )
    }

    private final class AlertRecorder: @unchecked Sendable {
        private(set) var alerts: [BalanceAdjustmentAlert] = []
        func record(_ alert: BalanceAdjustmentAlert) { alerts.append(alert) }
    }

    // MARK: - Unique last-4 match upgrades the unassigned inbox transaction to the real account

    func testUniqueLastFourUpgradesFromUnassignedToRealAccount() async throws {
        let store = try makeStore()
        let inbox = UUID()
        let realAccount = Account(name: "Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr, maskedReference: "****1234")
        let spy = ReattributionSpy(accounts: [realAccount])

        let msg = message(raw: "m1", amountMinor: 5_000, direction: .debit, bankId: "bank-muscat", accountRef: "1234", at: 1000)
        let service = IngestionService(
            parser: SequenceParser([msg]), repository: store,
            resolveAccountId: { _ in inbox },   // simulates AccountMapper: sender not yet mapped
            fallbackAccountId: inbox,
            reattributeByReference: spy.hook
        )
        let outcome = try await service.ingest(rawMessage: "m1")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.accountId, realAccount.id, "a unique last-4 match must upgrade the transaction off the shared inbox")
        XCTAssertEqual(spy.callCount, 1)
        let stored = try await store.fetch(id: tx.id)
        XCTAssertEqual(stored?.accountId, realAccount.id, "the first persisted row uses the attributed account")
    }

    // MARK: - Precedence (trap 3): an already-resolved (mapped) account never invokes the hook at all

    func testExplicitMappingPrecedenceHookNeverInvokedWhenAlreadyResolved() async throws {
        let store = try makeStore()
        let inbox = UUID()
        let mappedAccount = UUID()   // AccountMapper already resolved this sender to a real account
        let otherAccount = Account(name: "Some Other Card", bankName: "Bank Muscat", type: .debit, currency: .omr, maskedReference: "****1234")
        let spy = ReattributionSpy(accounts: [otherAccount])

        let msg = message(raw: "m1", amountMinor: 5_000, direction: .debit, bankId: "bank-muscat", accountRef: "1234", at: 1000)
        let service = IngestionService(
            parser: SequenceParser([msg]), repository: store,
            resolveAccountId: { _ in mappedAccount },   // NOT the fallback — an explicit mapping already exists
            fallbackAccountId: inbox,
            reattributeByReference: spy.hook
        )
        let outcome = try await service.ingest(rawMessage: "m1")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.accountId, mappedAccount, "an explicit sender→account mapping must win outright")
        XCTAssertEqual(spy.callCount, 0, "the last-4 fallback must never even run once a mapping already resolved the account")
    }

    // MARK: - Trap 2 safety: same-bank/same-last-4 ambiguity leaves it unattributed AND never adjusts a balance

    func testAmbiguousSameBankLeavesUnattributedAndNeverAdjustsABalance() async throws {
        let store = try makeStore()
        let inbox = UUID()
        let cardA = Account(name: "Card A", bankName: "Bank Muscat", type: .debit, currency: .omr, maskedReference: "****1234")
        let cardB = Account(name: "Card B", bankName: "Bank Muscat", type: .debit, currency: .omr, maskedReference: "****1234")
        let spy = ReattributionSpy(accounts: [cardA, cardB])
        let recorder = AlertRecorder()

        // A wildly disagreeing stated balance: if this message were ever (mis-)attributed to a real,
        // eligible account, `BankBalanceReconciler` would have every reason to fire an adjustment. It must
        // not get the chance to, because the message stays on the ambiguous/unassigned inbox throughout.
        let msg = ParseResult(
            rawMessage: "m1", bankId: "bank-muscat", importSource: .shortcutsSMS,
            amount: ParsedField(value: money(5_000), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: at(1000), confidence: .high),
            accountRef: ParsedField(value: "1234", confidence: .high),
            balance: ParsedField(value: money(1), confidence: .high)
        )
        let service = IngestionService(
            parser: SequenceParser([msg]), repository: store,
            resolveAccountId: { _ in inbox },
            lookupAccount: { id in [cardA, cardB].first { $0.id == id } },
            fallbackAccountId: inbox,
            recordBalanceAdjustment: { recorder.record($0) },
            reattributeByReference: spy.hook
        )
        let outcome = try await service.ingest(rawMessage: "m1")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.accountId, inbox, "an ambiguous same-bank/same-last-4 match must never be guessed")
        XCTAssertEqual(spy.callCount, 1, "the hook still runs (it's the one deciding not to guess)")
        XCTAssertTrue(recorder.alerts.isEmpty, "an unattributed transaction must never trigger a balance adjustment on either candidate account")
    }
}
