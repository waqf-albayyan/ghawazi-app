// S18 — a manual balance adjustment writes only a ledger snapshot (no transaction, no openingBalance).
// recomputeBalances used to short-circuit to empty before loading snapshots, so a fresh wallet's adjusted
// balance never showed. These exercise the relaxed guard via the injectable snapshot source.
import XCTest
@testable import Ghawazi

@MainActor
final class AccountBalanceSnapshotTests: XCTestCase {

    func testManualSnapshotShowsBalanceWithNoTransactionsOrOpening() async {
        let accountId = UUID()
        let account = Account(id: accountId, name: "Wallet", bankName: nil, type: .cash, currency: .omr)
        let snapshot = BalanceSnapshot(
            accountId: accountId,
            balance: Money(amountMinor: 25_000, currency: .omr),
            capturedAt: Date(),
            source: .shortcutsSMS
        )
        let vm = AccountListViewModel(
            fetchAccounts: { [account] },
            fetchTransactions: { [] },
            fetchSnapshots: { [snapshot] }
        )
        await vm.load()
        XCTAssertEqual(vm.balancesById[accountId]?.amountMinor, 25_000,
                       "a manual ledger anchor must surface even with no transactions / opening balance")
    }

    func testNoBalanceEvidenceStillYieldsEmpty() async {
        let account = Account(name: "Empty", bankName: "Bank", type: .debit, currency: .omr)
        let vm = AccountListViewModel(
            fetchAccounts: { [account] },
            fetchTransactions: { [] },
            fetchSnapshots: { [] }
        )
        await vm.load()
        XCTAssertTrue(vm.balancesById.isEmpty, "no transactions, opening, or snapshot → no computed balance")
    }
}
