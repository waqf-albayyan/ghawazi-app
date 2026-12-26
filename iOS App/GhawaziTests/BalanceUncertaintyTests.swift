// FB1-33 — when (and only when) to surface the "confirm your balance" prompt, plus the user-confirm anchor.
import XCTest
@testable import Ghawazi

final class BalanceUncertaintyTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private func money(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: .omr) }
    private func account() -> Account { Account(name: "Main", type: .cash, currency: .omr) }
    private func tx(_ acct: UUID, _ minor: Int64, daysAgo: Double) -> Transaction {
        Transaction(accountId: acct, amount: money(minor), direction: .debit,
                    date: now.addingTimeInterval(-daysAgo * 86_400))
    }
    private func snapshot(_ acct: UUID, _ minor: Int64, daysAgo: Double) -> BalanceSnapshot {
        BalanceSnapshot(accountId: acct, balance: money(minor),
                        capturedAt: now.addingTimeInterval(-daysAgo * 86_400), source: .shortcutsSMS)
    }

    // MARK: - User-confirm anchor

    func testUserConfirmBecomesAnchor() {
        let acct = UUID()
        var ledger = BalanceLedger()
        ledger.userConfirm(accountId: acct, balance: money(123_456), date: now)
        XCTAssertEqual(ledger.knownBalance(accountId: acct), money(123_456))
        XCTAssertEqual(ledger.knownBalanceDate(accountId: acct), now)
        let snap = ledger.snapshots().first { $0.accountId == acct }
        XCTAssertEqual(snap?.balance, money(123_456))
        XCTAssertEqual(snap?.capturedAt, now)
    }

    // MARK: - Uncertainty triggers (single-account only)

    func testNoAnchorWithActivityPrompts() {
        let a = account()
        let result = BalanceReconciliation.uncertainty(
            scope: .account(a.id), accounts: [a], snapshots: [],
            transactions: [tx(a.id, 5_000, daysAgo: 2)], lastDismissed: nil, now: now)
        XCTAssertEqual(result, .noAnchor)
    }

    func testStaleAnchorWithLaterActivityPrompts() {
        let a = account()
        let result = BalanceReconciliation.uncertainty(
            scope: .account(a.id), accounts: [a],
            snapshots: [snapshot(a.id, 100_000, daysAgo: 50)],     // older than 45-day staleness
            transactions: [tx(a.id, 5_000, daysAgo: 10)],          // landed after the anchor
            lastDismissed: nil, now: now)
        XCTAssertEqual(result, .staleAnchor(since: now.addingTimeInterval(-50 * 86_400)))
    }

    func testFreshAnchorIsConfident() {
        let a = account()
        let result = BalanceReconciliation.uncertainty(
            scope: .account(a.id), accounts: [a],
            snapshots: [snapshot(a.id, 100_000, daysAgo: 10)],
            transactions: [tx(a.id, 5_000, daysAgo: 5)],
            lastDismissed: nil, now: now)
        XCTAssertNil(result)
    }

    func testNoActivityNeverPrompts() {
        let a = account()
        let result = BalanceReconciliation.uncertainty(
            scope: .account(a.id), accounts: [a], snapshots: [], transactions: [],
            lastDismissed: nil, now: now)
        XCTAssertNil(result)
    }

    func testCombinedScopeNeverPrompts() {
        let a = account(), b = account()
        let result = BalanceReconciliation.uncertainty(
            scope: .combinedAll, accounts: [a, b], snapshots: [],
            transactions: [tx(a.id, 5_000, daysAgo: 2)], lastDismissed: nil, now: now)
        XCTAssertNil(result)   // two accounts ⇒ "your balance is X" is ambiguous ⇒ no prompt
    }

    func testRecentDismissalSnoozesPrompt() {
        let a = account()
        let result = BalanceReconciliation.uncertainty(
            scope: .account(a.id), accounts: [a], snapshots: [],
            transactions: [tx(a.id, 5_000, daysAgo: 2)],
            lastDismissed: now.addingTimeInterval(-5 * 86_400),   // within the 30-day snooze
            now: now)
        XCTAssertNil(result)
    }

    func testOldDismissalNoLongerSnoozes() {
        let a = account()
        let result = BalanceReconciliation.uncertainty(
            scope: .account(a.id), accounts: [a], snapshots: [],
            transactions: [tx(a.id, 5_000, daysAgo: 2)],
            lastDismissed: now.addingTimeInterval(-40 * 86_400),   // past the snooze window
            now: now)
        XCTAssertEqual(result, .noAnchor)
    }
}
