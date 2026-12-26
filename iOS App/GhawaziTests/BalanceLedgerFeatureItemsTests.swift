// Covers the additive BalanceLedger / BalanceHistory feature items:
//   NF-039 (persisted balance-history timeline), NF-041 (recurring-aware projection),
//   NF-047 (manual balance adjustment delta), NF-082 (reconciliation-gap drilldown).
import XCTest
@testable import Ghawazi

final class BalanceLedgerFeatureItemsTests: XCTestCase {

    private func money(_ minor: Int64, _ currency: Currency = .omr) -> Money { Money(amountMinor: minor, currency: currency) }
    private func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }

    // MARK: - NF-047 manual adjustment

    func testManualAdjustmentReturnsSignedDeltaAndReanchors() {
        var ledger = BalanceLedger()
        let acct = UUID()
        // First adjustment with no prior anchor → whole figure is the delta.
        let first = ledger.applyManualAdjustment(accountId: acct, target: money(50_000), date: at(1000))
        XCTAssertEqual(first, money(50_000))
        XCTAssertEqual(ledger.knownBalance(accountId: acct), money(50_000))

        // Correct downward: 50.000 → 38.500 ⇒ delta −11.500.
        let second = ledger.applyManualAdjustment(accountId: acct, target: money(38_500), date: at(2000))
        XCTAssertEqual(second, money(-11_500))
        XCTAssertEqual(ledger.knownBalance(accountId: acct), money(38_500))
    }

    func testManualAdjustmentCrossCurrencyHasNoDeltaButReanchors() {
        var ledger = BalanceLedger()
        let acct = UUID()
        _ = ledger.applyManualAdjustment(accountId: acct, target: money(10_000, .omr), date: at(1000))
        let delta = ledger.applyManualAdjustment(accountId: acct, target: money(10_000, .aed), date: at(2000))
        XCTAssertNil(delta)
        XCTAssertEqual(ledger.knownBalance(accountId: acct), money(10_000, .aed))
    }

    // MARK: - NF-041 recurring-aware projection

    func testProjectionWalksRecurringOccurrences() {
        var ledger = BalanceLedger()
        let acct = UUID()
        ledger.userConfirm(accountId: acct, balance: money(100_000), date: at(0))

        let now = at(0)
        // A monthly rent debit of 30.000 due in 5 days, and a monthly salary credit of 200.000 due in 25 days.
        let cal = Calendar(identifier: .gregorian)
        let rent = RecurringItem(name: "Rent", amount: money(30_000), frequency: .monthly,
                                 direction: .debit, accountId: acct,
                                 nextDueDate: now.addingTimeInterval(5 * 86_400))
        let salary = RecurringItem(name: "Salary", amount: money(200_000), frequency: .monthly,
                                   direction: .credit, accountId: acct,
                                   nextDueDate: now.addingTimeInterval(25 * 86_400))

        let projection = ledger.projectedBalance(accountId: acct, items: [rent, salary],
                                                 days: 30, from: now, calendar: cal)
        let unwrapped = try? XCTUnwrap(projection)
        XCTAssertEqual(unwrapped?.points.count, 2)
        // 100.000 − 30.000 + 200.000 = 270.000
        XCTAssertEqual(unwrapped?.ending, money(270_000))
        // Points are in date order: rent first (lower), then salary.
        XCTAssertEqual(unwrapped?.points.first?.balance, money(70_000))
    }

    func testFirstShortfallDateDetectsDipBelowZero() {
        var ledger = BalanceLedger()
        let acct = UUID()
        ledger.userConfirm(accountId: acct, balance: money(20_000), date: at(0))
        let now = at(0)
        let cal = Calendar(identifier: .gregorian)
        let bigBill = RecurringItem(name: "Bill", amount: money(50_000), frequency: .monthly,
                                    direction: .debit, accountId: acct,
                                    nextDueDate: now.addingTimeInterval(3 * 86_400))
        let shortfall = ledger.firstShortfallDate(accountId: acct, items: [bigBill], days: 30,
                                                  from: now, calendar: cal)
        XCTAssertNotNil(shortfall)
    }

    func testProjectionNilWithoutAnchor() {
        let ledger = BalanceLedger()
        let result = ledger.projectedBalance(accountId: UUID(), items: [], days: 30)
        XCTAssertNil(result)
    }

    // MARK: - NF-082 reconciliation-gap drilldown

    func testReconciliationGapsFlagsDivergentDay() {
        let acct = UUID()
        // Opening anchor 100.000 at t=0; a true debit of 10.000 at t=1; bank says 80.000 at t=2.
        // Computed = 100 − 10 = 90.000; bank = 80.000 ⇒ gap +10.000 (ledger ahead → a missed debit).
        let snaps = [
            BalanceSnapshot(accountId: acct, balance: money(100_000), capturedAt: at(0), source: .shortcutsSMS),
            BalanceSnapshot(accountId: acct, balance: money(80_000), capturedAt: at(2), source: .shortcutsSMS)
        ]
        let txns = [
            Transaction(accountId: acct, amount: money(10_000), direction: .debit, date: at(1))
        ]
        let gaps = BalanceLedger.reconciliationGaps(accountId: acct, currency: .omr,
                                                    transactions: txns, snapshots: snaps)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?.differenceMinor, 10_000)
        XCTAssertEqual(gaps.first?.computed, money(90_000))
        XCTAssertEqual(gaps.first?.stated, money(80_000))
    }

    func testReconciliationNoGapsWhenLedgerMatches() {
        let acct = UUID()
        let snaps = [
            BalanceSnapshot(accountId: acct, balance: money(100_000), capturedAt: at(0), source: .shortcutsSMS),
            BalanceSnapshot(accountId: acct, balance: money(90_000), capturedAt: at(2), source: .shortcutsSMS)
        ]
        let txns = [Transaction(accountId: acct, amount: money(10_000), direction: .debit, date: at(1))]
        let gaps = BalanceLedger.reconciliationGaps(accountId: acct, currency: .omr,
                                                    transactions: txns, snapshots: snaps)
        XCTAssertTrue(gaps.isEmpty)
    }

    // MARK: - NF-039 balance-history timeline

    func testBalanceHistoryRecordsTrendAndNetChange() {
        var history = BalanceHistory()
        let acct = UUID()
        let cal = Calendar(identifier: .gregorian)
        history.record(accountId: acct, balance: money(100_000), date: at(0), calendar: cal)
        history.record(accountId: acct, balance: money(120_000), date: at(86_400), calendar: cal)
        history.record(accountId: acct, balance: money(90_000), date: at(2 * 86_400), calendar: cal)

        XCTAssertEqual(history.points(accountId: acct).count, 3)
        XCTAssertTrue(history.hasTrend(accountId: acct))
        // newest − oldest = 90.000 − 100.000 = −10.000
        XCTAssertEqual(history.netChange(accountId: acct), money(-10_000))
    }

    func testBalanceHistoryCoalescesSameDayRepeats() {
        var history = BalanceHistory()
        let acct = UUID()
        let cal = Calendar(identifier: .gregorian)
        history.record(accountId: acct, balance: money(100_000), date: at(0), calendar: cal)
        // Same balance, same calendar day → coalesced (no new point).
        history.record(accountId: acct, balance: money(100_000), date: at(3600), calendar: cal)
        XCTAssertEqual(history.points(accountId: acct).count, 1)
    }

    // MARK: - PF-H BalanceCheckpoint (pure struct / on-disk store — end-to-end scenarios live in
    // BalanceCheckpointTests.swift)

    func testBalanceCheckpointRoundTripsThroughJSON() throws {
        let acct = UUID()
        let checkpoint = BalanceCheckpoint(
            storeUUID: UUID(), epoch: 7,
            accountBalances: [acct: CheckpointAccountBalance(amountMinor: 12_345, currencyCode: "OMR")]
        )
        let data = try JSONEncoder().encode(checkpoint)
        let decoded = try JSONDecoder().decode(BalanceCheckpoint.self, from: data)
        XCTAssertEqual(decoded, checkpoint)
        XCTAssertEqual(decoded.schemaVersion, BalanceCheckpoint.schemaVersion)
    }

    func testBalanceCheckpointStoreSavesLoadsAndClearsAtAnInjectedURL() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("balance-checkpoint-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertNil(BalanceCheckpointStore.load(fileURL: url), "nothing written yet")

        let acct = UUID()
        let checkpoint = BalanceCheckpoint(
            storeUUID: UUID(), epoch: 3,
            accountBalances: [acct: CheckpointAccountBalance(amountMinor: 99_000, currencyCode: "OMR")]
        )
        BalanceCheckpointStore.save(checkpoint, fileURL: url)
        XCTAssertEqual(BalanceCheckpointStore.load(fileURL: url), checkpoint)

        BalanceCheckpointStore.clear(fileURL: url)
        XCTAssertNil(BalanceCheckpointStore.load(fileURL: url), "cleared ⇒ absent, a safe cache-miss state")
    }

    func testBalanceCheckpointStoreReturnsNilOnCorruptFile() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("balance-checkpoint-corrupt-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try? Data("not valid json".utf8).write(to: url)
        XCTAssertNil(BalanceCheckpointStore.load(fileURL: url), "undecodable ⇒ a pure cache-miss, never a crash")
    }
}
