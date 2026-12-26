// Bank-balance-supersedes-ledger (founder requirement, 2026-07-31) — integration tests through the real
// `IngestionService` pipeline: confidence gating, account-resolution gating, idempotent re-ingest, and
// OMR 3-decimal scaling. Synthetic messages only — no fixture reuse.
import XCTest
import SwiftData
@testable import Ghawazi

final class IngestionServiceBankBalanceTests: XCTestCase {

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

    /// Records every alert handed to `recordBalanceAdjustment`. `@unchecked Sendable` mirrors the other
    /// test-only recorder types in this suite (e.g. `SequenceParser`) — single-threaded test usage only.
    private final class AlertRecorder: @unchecked Sendable {
        private(set) var alerts: [BalanceAdjustmentAlert] = []
        func record(_ alert: BalanceAdjustmentAlert) { alerts.append(alert) }
    }

    /// Records every point handed to `recordBalanceHistoryPoint`. `@unchecked Sendable` — same
    /// single-threaded test-only usage as `AlertRecorder`.
    private final class HistoryPointRecorder: @unchecked Sendable {
        private(set) var points: [(accountId: UUID, balanceMinor: Int64, date: Date)] = []
        func record(_ accountId: UUID, _ balance: Money, _ date: Date) {
            points.append((accountId, balance.amountMinor, date))
        }
    }

    /// A message with amount/direction/date at `fieldConfidence` and a stated balance at
    /// `balanceConfidence` (independently controllable — `overallConfidence`/transaction routing only
    /// ever derives from amount/direction/date, matching `ParseResult.deriveOverallConfidence`).
    private func message(
        raw: String, amountMinor: Int64, direction: TransactionDirection, balanceMinor: Int64,
        at t: TimeInterval, fieldConfidence: Confidence = .high, balanceConfidence: Confidence = .high
    ) -> ParseResult {
        ParseResult(
            rawMessage: raw, importSource: .shortcutsSMS,
            amount: ParsedField(value: money(amountMinor), confidence: fieldConfidence),
            direction: ParsedField(value: direction, confidence: fieldConfidence),
            date: ParsedField(value: at(t), confidence: fieldConfidence),
            balance: ParsedField(value: money(balanceMinor), confidence: balanceConfidence)
        )
    }

    /// `static` (not an instance method) so it can be referenced from an `@escaping @Sendable` closure
    /// below without capturing `self` (an `XCTestCase` is not `Sendable`).
    private static func account(id: UUID, type: AccountType = .debit) -> Account {
        Account(id: id, name: "Test", type: type, currency: .omr)
    }

    // MARK: - Agree → no adjustment recorded

    func testAgreeingBalanceRecordsNoAdjustment() async throws {
        let store = try makeStore()
        let acct = UUID()
        let recorder = AlertRecorder()
        let seed = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 1000)
        // Expected after seed: 100.000. Next debit of 3.000 ⇒ expected 97.000, and the bank agrees.
        let agree = message(raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 97_000, at: 2000)
        let service = IngestionService(
            parser: SequenceParser([seed, agree]), repository: store,
            resolveAccountId: { _ in acct },
            lookupAccount: { id in id == acct ? Self.account(id: acct) : nil },
            recordBalanceAdjustment: { recorder.record($0) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        _ = try await service.ingest(rawMessage: "m2")
        XCTAssertTrue(recorder.alerts.isEmpty)
    }

    // MARK: - Disagree → adjustment recorded, bank's number wins

    func testDisagreeingBalanceRecordsAdjustment() async throws {
        let store = try makeStore()
        let acct = UUID()
        let recorder = AlertRecorder()
        let historyRecorder = HistoryPointRecorder()
        let seed = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 1000)
        // Expected 97.000, bank says 80.000 ⇒ an untracked 17.000 left the account.
        let disagree = message(raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 80_000, at: 2000)
        let service = IngestionService(
            parser: SequenceParser([seed, disagree]), repository: store,
            resolveAccountId: { _ in acct },
            lookupAccount: { id in id == acct ? Self.account(id: acct) : nil },
            recordBalanceAdjustment: { recorder.record($0) },
            recordBalanceHistoryPoint: { historyRecorder.record($0, $1, $2) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        _ = try await service.ingest(rawMessage: "m2")
        XCTAssertEqual(recorder.alerts.count, 1)
        let alert = try XCTUnwrap(recorder.alerts.first)
        XCTAssertEqual(alert.accountId, acct)
        XCTAssertEqual(alert.deltaMinor, -17_000)
        XCTAssertEqual(alert.newBalanceMinor, 80_000)

        // The correction must also land on the balance-history timeline (an explicit, auditable point).
        XCTAssertEqual(historyRecorder.points.count, 1)
        XCTAssertEqual(historyRecorder.points.first?.accountId, acct)
        XCTAssertEqual(historyRecorder.points.first?.balanceMinor, 80_000)
    }

    // MARK: - Out-of-order messages never overwrite / never re-warn

    func testOlderMessageNeverProducesAnAdjustment() async throws {
        let store = try makeStore()
        let acct = UUID()
        let recorder = AlertRecorder()
        // Newest first, then an OLDER message with a wildly different balance.
        let newest = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 2000)
        let older = message(raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 1_000, at: 1000)
        let service = IngestionService(
            parser: SequenceParser([newest, older]), repository: store,
            resolveAccountId: { _ in acct },
            lookupAccount: { id in id == acct ? Self.account(id: acct) : nil },
            recordBalanceAdjustment: { recorder.record($0) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        _ = try await service.ingest(rawMessage: "m2")
        XCTAssertTrue(recorder.alerts.isEmpty, "an older message must never re-litigate a newer balance")
    }

    // MARK: - Idempotent re-ingest: duplicate never produces a second adjustment

    func testReingestingSameMessageNeverDoubleAdjusts() async throws {
        let store = try makeStore()
        let acct = UUID()
        let recorder = AlertRecorder()
        let seed = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 1000)
        let disagree = message(raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 80_000, at: 2000)
        // The SAME parser instance replays: index 0→seed, 1→disagree, 2→disagree again (as if the SMS
        // were re-forwarded) — but the dedupe ledger claims "m2" on the first ingest, so the second
        // `ingest(rawMessage: "m2")` short-circuits to `.duplicate` before reconciliation ever runs again.
        let service = IngestionService(
            parser: SequenceParser([seed, disagree, disagree]), repository: store,
            resolveAccountId: { _ in acct },
            lookupAccount: { id in id == acct ? Self.account(id: acct) : nil },
            recordBalanceAdjustment: { recorder.record($0) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        let first = try await service.ingest(rawMessage: "m2")
        let second = try await service.ingest(rawMessage: "m2")   // identical raw text ⇒ dedupe claims it
        guard case .stored = first else { return XCTFail("expected first ingest to store") }
        guard case .duplicate = second else { return XCTFail("expected re-ingest to be a duplicate") }
        XCTAssertEqual(recorder.alerts.count, 1, "a duplicate re-ingest must never produce a second adjustment")
    }

    // MARK: - Low-confidence balance must NOT silently rewrite

    func testLowConfidenceBalanceNeverProducesAnAdjustment() async throws {
        let store = try makeStore()
        let acct = UUID()
        let recorder = AlertRecorder()
        let seed = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 1000)
        // Amount/direction/date are HIGH (so the transaction itself stores normally, unrelated to this
        // gate), but the BALANCE field itself is salvage/low-confidence and disagrees wildly.
        let salvageBalance = message(
            raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 1, at: 2000,
            fieldConfidence: .high, balanceConfidence: .low
        )
        let service = IngestionService(
            parser: SequenceParser([seed, salvageBalance]), repository: store,
            resolveAccountId: { _ in acct },
            lookupAccount: { id in id == acct ? Self.account(id: acct) : nil },
            recordBalanceAdjustment: { recorder.record($0) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        let outcome = try await service.ingest(rawMessage: "m2")
        guard case .stored(let tx) = outcome else { return XCTFail("expected .stored, got \(outcome)") }
        XCTAssertEqual(tx.confidence.level, .high, "amount/direction/date confidence is unaffected by the balance gate")
        XCTAssertTrue(recorder.alerts.isEmpty, "a low-confidence balance field must never trigger an adjustment")
    }

    // MARK: - Ambiguous / unmapped account must NOT adjust

    func testAmbiguousUnmappedAccountNeverProducesAnAdjustment() async throws {
        let store = try makeStore()
        let inbox = UUID()   // the "fallback" account — messages that couldn't be mapped to exactly one account
        let recorder = AlertRecorder()
        let seed = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 1000)
        let disagree = message(raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 1, at: 2000)
        let service = IngestionService(
            parser: SequenceParser([seed, disagree]), repository: store,
            resolveAccountId: { _ in inbox },   // every message resolves to the unmapped inbox
            lookupAccount: { id in Self.account(id: id) },
            fallbackAccountId: inbox,
            recordBalanceAdjustment: { recorder.record($0) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        _ = try await service.ingest(rawMessage: "m2")
        XCTAssertTrue(recorder.alerts.isEmpty, "an ambiguous/unmapped account must never adjust")
    }

    // MARK: - Credit-card (liability) accounts are excluded end-to-end

    func testCreditCardAccountNeverProducesAnAdjustment() async throws {
        let store = try makeStore()
        let acct = UUID()
        let recorder = AlertRecorder()
        let seed = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 1000)
        let disagree = message(raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 1, at: 2000)
        let service = IngestionService(
            parser: SequenceParser([seed, disagree]), repository: store,
            resolveAccountId: { _ in acct },
            lookupAccount: { id in id == acct ? Self.account(id: acct, type: .credit) : nil },
            recordBalanceAdjustment: { recorder.record($0) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        _ = try await service.ingest(rawMessage: "m2")
        XCTAssertTrue(recorder.alerts.isEmpty)
    }

    // MARK: - OMR 3-decimal scaling end-to-end

    func testOMRSubBaisaGapIsDetectedThroughIngestion() async throws {
        let store = try makeStore()
        let acct = UUID()
        let recorder = AlertRecorder()
        let seed = message(raw: "m1", amountMinor: 5_000, direction: .debit, balanceMinor: 100_000, at: 1000)
        // Expected 97.000; bank states 96.999 — a single-baisa (0.001 OMR) gap.
        let subBaisaGap = message(raw: "m2", amountMinor: 3_000, direction: .debit, balanceMinor: 96_999, at: 2000)
        let service = IngestionService(
            parser: SequenceParser([seed, subBaisaGap]), repository: store,
            resolveAccountId: { _ in acct },
            lookupAccount: { id in id == acct ? Self.account(id: acct) : nil },
            recordBalanceAdjustment: { recorder.record($0) }
        )
        _ = try await service.ingest(rawMessage: "m1")
        _ = try await service.ingest(rawMessage: "m2")
        let alert = try XCTUnwrap(recorder.alerts.first)
        XCTAssertEqual(alert.deltaMinor, -1)
    }
}
