// PF-H — BalanceLedger running-total checkpoint: pins the checkpoint (fast) path against a full recompute
// across a mixed mutation sequence, and covers the explicit fail-safe cases the design calls out:
//   • store-present / checkpoint-absent  → falls back to a full scan (and self-heals a fresh checkpoint)
//   • checkpoint with a FOREIGN storeUUID → falls back, does NOT silently accept the cached figure
//   • a stealth session does not poison a checkpoint read/write (SH-031 — checkpoint bypasses the
//     display-time stealth gate entirely, by construction)
// Uses a REAL in-memory `TransactionStore` (not a fake) because the epoch/storeUUID invalidation lives on
// the SwiftData-backed actor itself — the whole point being pinned here.
import XCTest
import SwiftData
@testable import Ghawazi

final class BalanceCheckpointTests: XCTestCase {

    private let acctId = UUID()
    private let secondAcctId = UUID()

    private var mutationStateURL: URL!
    private var checkpointURL: URL!
    private var ledgerURL: URL!

    override func setUp() {
        super.setUp()
        // Isolate BOTH PF-H files per test so parallel/successive test runs never share state — including
        // with the real on-device Application Support location.
        mutationStateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("balance-checkpoint-tests-mutation-\(UUID().uuidString).json")
        checkpointURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("balance-checkpoint-tests-checkpoint-\(UUID().uuidString).json")
        TransactionStore.mutationStateFileURLOverride = mutationStateURL
        BalanceCheckpointStore.fileURLOverride = checkpointURL
        ledgerURL = FileManager.default.temporaryDirectory.appendingPathComponent("balance-checkpoint-ledger-\(UUID().uuidString).json")
        BalanceLedgerStore.fileURLOverride = ledgerURL
    }

    override func tearDown() {
        TransactionStore.mutationStateFileURLOverride = nil
        BalanceCheckpointStore.fileURLOverride = nil
        BalanceLedgerStore.fileURLOverride = nil
        try? FileManager.default.removeItem(at: mutationStateURL)
        try? FileManager.default.removeItem(at: checkpointURL)
        try? FileManager.default.removeItem(at: ledgerURL)
        mutationStateURL = nil
        checkpointURL = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makeStore() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    private func tx(_ accountId: UUID, _ minor: Int64, _ direction: TransactionDirection, date: Date,
                    id: UUID = UUID(), currency: Currency = .omr) -> Transaction {
        Transaction(id: id, accountId: accountId, amount: Money(amountMinor: minor, currency: currency),
                    direction: direction, date: date)
    }

    private let base = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// Ground truth: a full, non-checkpointed recompute straight from the repository — what the
    /// checkpoint path must always agree with, by construction.
    private func fullRecompute(_ service: BalanceService, accounts: [Account], repo: TransactionStore) async throws -> Int64 {
        let all = try await repo.fetchAll()
        return service.balance(for: .combinedAll, accounts: accounts, transactions: all, snapshots: []).amount(in: .omr).amountMinor
    }

    /// The checkpoint-path figure for the same scope, via the public checkpoint-aware entry point.
    private func checkpointedTotal(_ service: BalanceService, accounts: [Account], repo: TransactionStore) async -> CheckpointedBalances {
        await service.checkpointedAccountBalances(accounts: accounts, snapshots: [], preloadedTransactions: nil, repository: repo)
    }

    // MARK: - Point 7 — checkpoint-path == full-recompute across a mixed mutation sequence

    func testAnchorOnlyChangeInvalidatesCheckpointWithoutTransactionMutation() async throws {
        let (repo, _) = try makeStore()
        let service = BalanceService()
        let accounts = [Account(id: acctId, name: "Wallet", bankName: nil, type: .cash, currency: .omr)]
        try await repo.insert(tx(acctId, 10_000, .credit, date: base))
        let initial = await service.checkpointedAccountBalances(accounts: accounts, repository: repo)
        XCTAssertEqual(initial.accountBalances[acctId]?.amountMinor, 10_000)
        let identity = await repo.checkpointIdentity()
        let anchor = BalanceSnapshot(accountId: acctId, balance: Money(amountMinor: 70_000, currency: .omr),
                                     capturedAt: base.addingTimeInterval(10), source: .manual)
        let changed = await service.checkpointedAccountBalances(accounts: accounts, snapshots: [anchor], repository: repo)
        XCTAssertEqual(changed.accountBalances[acctId]?.amountMinor, 70_000)
        let after = await repo.checkpointIdentity()
        XCTAssertEqual(after.epoch, identity.epoch)
        XCTAssertEqual(after.storeUUID, identity.storeUUID)
        XCTAssertNotEqual(initial.accountBalances, changed.accountBalances)
    }

    @MainActor
    func testHomeConfirmedAnchorRecomputesImmediatelyAndSurvivesReload() async throws {
        let (repo, accounts) = try makeStore()
        let account = Account(id: acctId, name: "Wallet", bankName: nil, type: .cash, currency: .omr)
        try await accounts.insert(account)
        try await repo.insert(tx(acctId, 10_000, .credit, date: base))
        let suite = "balance-checkpoint-home-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = HomeViewModel(transactionRepository: repo, accountRepository: accounts,
                                 scope: .account(acctId), defaults: defaults)
        await home.load()
        XCTAssertEqual(home.balance.amount(in: .omr).amountMinor, 10_000)
        home.confirmBalance(Money(amountMinor: 250_000, currency: .omr))
        XCTAssertEqual(home.balance.amount(in: .omr).amountMinor, 250_000, "Confirmation must replace the in-memory cached map")
        await home.load()
        XCTAssertEqual(home.balance.amount(in: .omr).amountMinor, 250_000, "Reload must reject the on-disk pre-anchor cache")
    }

    func testMultiAccountCheckpointScopesTransactionsAndAnchorsBeforeCaching() async throws {
        let (repo, _) = try makeStore()
        let service = BalanceService()
        let emptyAccount = Account(name: "Empty wallet", bankName: nil, type: .cash, currency: .omr)
        let anchoredCredit = Account(name: "Anchored credit", bankName: nil, type: .cash, currency: .omr)
        let debitOnly = Account(name: "Debit only", bankName: nil, type: .cash, currency: .omr)
        let anchoredDebit = Account(name: "Anchored debit", bankName: nil, type: .cash, currency: .omr)
        let accounts = [Account(id: acctId, name: "First", bankName: nil, type: .cash, currency: .omr),
                        Account(id: secondAcctId, name: "Second", bankName: nil, type: .cash, currency: .omr),
                        emptyAccount, anchoredCredit, debitOnly, anchoredDebit]
        try await repo.insert(tx(acctId, 100_000, .credit, date: base))
        try await repo.insert(tx(acctId, 20_000, .debit, date: base.addingTimeInterval(10)))
        try await repo.insert(tx(secondAcctId, 5_000, .debit, date: base.addingTimeInterval(20)))
        var refused = tx(secondAcctId, 50_000, .debit, date: base.addingTimeInterval(30))
        refused.status = .unpaid
        try await repo.insert(refused)
        try await repo.insert(tx(anchoredCredit.id, 10_000, .debit, date: base))
        try await repo.insert(tx(anchoredCredit.id, 2_000, .credit, date: base.addingTimeInterval(10)))
        try await repo.insert(tx(debitOnly.id, 9_000, .debit, date: base.addingTimeInterval(10)))
        try await repo.insert(tx(anchoredDebit.id, 1_000, .debit, date: base.addingTimeInterval(10)))
        let snapshots = [BalanceSnapshot(accountId: acctId, balance: Money(amountMinor: 200_000, currency: .omr),
                                         capturedAt: base.addingTimeInterval(5), source: .manual),
                         BalanceSnapshot(accountId: anchoredCredit.id, balance: Money(amountMinor: 30_000, currency: .omr),
                                         capturedAt: base.addingTimeInterval(5), source: .manual),
                         BalanceSnapshot(accountId: anchoredDebit.id, balance: Money(amountMinor: -4_000, currency: .omr),
                                         capturedAt: base.addingTimeInterval(5), source: .manual)]
        let rows = try await repo.fetchAll()
        let truth = service.balance(for: .combinedAll, accounts: accounts, transactions: rows, snapshots: snapshots)
        XCTAssertEqual(truth.amount(in: .omr).amountMinor, 193_000)
        let rebuilt = await service.checkpointedAccountBalances(accounts: accounts, snapshots: snapshots,
                                                               preloadedTransactions: rows, repository: repo)
        XCTAssertEqual(rebuilt.accountBalances[acctId]?.amountMinor, 180_000)
        XCTAssertEqual(rebuilt.accountBalances[secondAcctId]?.amountMinor, -5_000)
        XCTAssertEqual(rebuilt.accountBalances[emptyAccount.id]?.amountMinor, 0)
        XCTAssertEqual(rebuilt.accountBalances[anchoredCredit.id]?.amountMinor, 32_000)
        XCTAssertEqual(rebuilt.accountBalances[debitOnly.id]?.amountMinor, -9_000)
        XCTAssertEqual(rebuilt.accountBalances[anchoredDebit.id]?.amountMinor, -5_000)
        XCTAssertEqual(rebuilt.accountBalances.count, 6)
        XCTAssertEqual(service.balance(for: .combinedAll, accounts: accounts, accountBalances: rebuilt.accountBalances), truth)
        // A subsequent unchanged-store read must serve exactly the same correctly partitioned cache.
        let originalDigest = BalanceCheckpointStore.load(fileURL: checkpointURL)?.inputDigest
        let regenerated = snapshots.reversed().map { BalanceSnapshot(accountId: $0.accountId, balance: $0.balance, capturedAt: $0.capturedAt, source: $0.source) }
        let cached = await service.checkpointedAccountBalances(accounts: Array(accounts.reversed()), snapshots: regenerated, repository: repo)
        XCTAssertEqual(cached.accountBalances, rebuilt.accountBalances)
        XCTAssertNotNil(originalDigest)
        XCTAssertEqual(BalanceCheckpointStore.load(fileURL: checkpointURL)?.inputDigest, originalDigest,
                       "Same anchors with fresh generated IDs/order must retain cache validity")
    }

    func testVersionOnePoisonedCheckpointRebuildsWithSameStoreAndEpoch() async throws {
        let (repo, _) = try makeStore()
        let service = BalanceService()
        let accounts = [Account(id: acctId, name: "First", bankName: nil, type: .cash, currency: .omr),
                        Account(id: secondAcctId, name: "Second", bankName: nil, type: .cash, currency: .omr)]
        try await repo.insert(tx(acctId, 10_000, .credit, date: base))
        try await repo.insert(tx(secondAcctId, 3_000, .debit, date: base))
        let (storeUUID, epoch) = await repo.checkpointIdentity()
        var poisoned = BalanceCheckpoint(storeUUID: storeUUID, epoch: epoch, accountBalances: [
            acctId: CheckpointAccountBalance(amountMinor: 7_000, currencyCode: "OMR"),
            secondAcctId: CheckpointAccountBalance(amountMinor: 7_000, currencyCode: "OMR")])
        poisoned.schemaVersion = 1
        BalanceCheckpointStore.save(poisoned, fileURL: checkpointURL)
        let rebuilt = await service.checkpointedAccountBalances(accounts: accounts, repository: repo)
        XCTAssertEqual(rebuilt.accountBalances[acctId]?.amountMinor, 10_000)
        XCTAssertEqual(rebuilt.accountBalances[secondAcctId]?.amountMinor, -3_000)
        XCTAssertFalse(rebuilt.restoreDetected, "A cache algorithm upgrade is not a restored ledger")
        XCTAssertEqual(BalanceCheckpointStore.load(fileURL: checkpointURL)?.schemaVersion, 2)
    }

    func testCheckpointMatchesFullRecomputeAcrossMixedMutationSequence() async throws {
        let (repo, accountStore) = try makeStore()
        let service = BalanceService()
        try await accountStore.insert(Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr))
        let accounts = [Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr)]

        func assertAgrees(_ label: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let truth = try await fullRecompute(service, accounts: accounts, repo: repo)
            let checkpointed = await checkpointedTotal(service, accounts: accounts, repo: repo)
            let checkpointTotal = service.balance(for: .combinedAll, accounts: accounts, accountBalances: checkpointed.accountBalances)
                .amount(in: .omr).amountMinor
            XCTAssertEqual(checkpointTotal, truth, label, file: file, line: line)
        }

        // 1. insert
        let firstId = UUID()
        try await repo.insert(tx(acctId, 500_000, .credit, date: base, id: firstId))
        try await assertAgrees("after first insert")

        // 2. insert (a second, later transaction)
        let secondId = UUID()
        try await repo.insert(tx(acctId, 40_000, .debit, date: base.addingTimeInterval(86_400), id: secondId))
        try await assertAgrees("after second insert")

        // 3. backfill with an OLD date (older than everything inserted so far) — PF-H design point 3: no
        // date-windowed exception, this must still invalidate.
        let backfillId = UUID()
        try await repo.insert(tx(acctId, 20_000, .credit, date: base.addingTimeInterval(-30 * 86_400), id: backfillId))
        try await assertAgrees("after backdated backfill")

        // 4. edit (update) the first transaction's amount — `Transaction.amount` is immutable, so a real
        // edit is a whole new value with the SAME id.
        let edited = tx(acctId, 480_000, .credit, date: base, id: firstId)
        try await repo.update(edited)
        try await assertAgrees("after edit")

        // 5. out-of-order insert: dated BETWEEN the backfill and the first insert
        let outOfOrderId = UUID()
        try await repo.insert(tx(acctId, 15_000, .debit, date: base.addingTimeInterval(-15 * 86_400), id: outOfOrderId))
        try await assertAgrees("after out-of-order insert")

        // 6. delete
        try await repo.delete(id: secondId)
        try await assertAgrees("after delete")

        // 7. batch insert
        try await repo.insert([
            tx(acctId, 1_000, .debit, date: base.addingTimeInterval(2 * 86_400)),
            tx(acctId, 2_000, .credit, date: base.addingTimeInterval(3 * 86_400)),
        ])
        try await assertAgrees("after batch insert")

        // 8. a repeated read with NO intervening mutation (exercises the fast path) must still agree.
        try await assertAgrees("repeated read, no mutation (fast path)")
    }

    // MARK: - store-present / checkpoint-absent → falls back to a full scan

    func testCheckpointAbsentFallsBackToFullScan() async throws {
        let (repo, accountStore) = try makeStore()
        let service = BalanceService()
        try await accountStore.insert(Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr))
        let accounts = [Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr)]
        try await repo.insert(tx(acctId, 250_000, .credit, date: base))
        try await repo.insert(tx(acctId, 30_000, .debit, date: base.addingTimeInterval(3_600)))

        XCTAssertNil(BalanceCheckpointStore.load(fileURL: checkpointURL), "no checkpoint written yet")

        let result = await checkpointedTotal(service, accounts: accounts, repo: repo)
        let total = service.balance(for: .combinedAll, accounts: accounts, accountBalances: result.accountBalances)
        XCTAssertEqual(total.amount(in: .omr).amountMinor, 220_000, "falls back to a correct full scan")
        XCTAssertFalse(result.restoreDetected, "no prior checkpoint at all ⇒ not a restore, just a cold cache")

        // Self-heal: the fallback must have written a fresh, valid checkpoint for the next reader.
        let (storeUUID, epoch) = await repo.checkpointIdentity()
        let written = BalanceCheckpointStore.load(fileURL: checkpointURL)
        XCTAssertEqual(written?.storeUUID, storeUUID)
        XCTAssertEqual(written?.epoch, epoch)
    }

    // MARK: - checkpoint with a FOREIGN storeUUID → falls back, does not silently accept

    func testForeignStoreUUIDCheckpointFallsBackAndSignalsRestore() async throws {
        let (repo, accountStore) = try makeStore()
        let service = BalanceService()
        try await accountStore.insert(Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr))
        let accounts = [Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr)]
        try await repo.insert(tx(acctId, 100_000, .credit, date: base))

        let (_, epoch) = await repo.checkpointIdentity()
        // A decodable, correctly-versioned checkpoint that names a DIFFERENT store — carrying a WRONG
        // cached figure that must never be trusted — with the epoch deliberately matching so ONLY the
        // storeUUID mismatch is under test.
        let foreignCheckpoint = BalanceCheckpoint(
            storeUUID: UUID(), epoch: epoch,
            accountBalances: [acctId: CheckpointAccountBalance(amountMinor: 999_999_999, currencyCode: "OMR")]
        )
        BalanceCheckpointStore.save(foreignCheckpoint, fileURL: checkpointURL)

        let result = await checkpointedTotal(service, accounts: accounts, repo: repo)
        let total = service.balance(for: .combinedAll, accounts: accounts, accountBalances: result.accountBalances)
        XCTAssertEqual(total.amount(in: .omr).amountMinor, 100_000,
                       "must NOT silently accept the foreign checkpoint's cached figure")
        XCTAssertTrue(result.restoreDetected, "a foreign storeUUID alongside existing transactions is a detected restore")
    }

    /// A foreign-storeUUID checkpoint with NO existing transactions is just a cold start, not a restore —
    /// `restoreDetected` must stay false (guidance: "a new storeUUID appearing ALONGSIDE EXISTING
    /// transactions").
    func testForeignStoreUUIDWithNoTransactionsIsNotFlaggedAsRestore() async throws {
        let (repo, accountStore) = try makeStore()
        let service = BalanceService()
        try await accountStore.insert(Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr))
        let accounts = [Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr)]

        let (_, epoch) = await repo.checkpointIdentity()
        BalanceCheckpointStore.save(
            BalanceCheckpoint(storeUUID: UUID(), epoch: epoch, accountBalances: [:]), fileURL: checkpointURL
        )

        let result = await checkpointedTotal(service, accounts: accounts, repo: repo)
        XCTAssertFalse(result.restoreDetected)
    }

    // MARK: - stealth session does not poison a checkpoint read/write (SH-031)

    func testStealthSessionThenCheckpointReadDoesNotPoisonTheFigure() async throws {
        let (repo, accountStore) = try makeStore()
        let service = BalanceService()
        try await accountStore.insert(Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr))
        let accounts = [Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr)]
        try await repo.insert(tx(acctId, 375_000, .credit, date: base))
        try await repo.insert(tx(acctId, 50_000, .debit, date: base.addingTimeInterval(3_600)))

        // Turn stealth ON (isolated suite — never touches `.standard`).
        let suite = "balance-checkpoint-stealth-\(UUID().uuidString)"
        let stealthDefaults = UserDefaults(suiteName: suite)!
        defer { stealthDefaults.removePersistentDomain(forName: suite) }
        stealthDefaults.set(true, forKey: StealthGate.stealthDefaultsKey)
        XCTAssertTrue(StealthGate.isHidden(defaults: stealthDefaults), "stealth is active for this session")

        // Compute (and self-heal-write) the checkpoint WHILE stealth is on. The checkpoint path never
        // reads the stealth preference at all — it must return/persist the REAL figure, not a masked one.
        let firstRead = await checkpointedTotal(service, accounts: accounts, repo: repo)
        let firstTotal = service.balance(for: .combinedAll, accounts: accounts, accountBalances: firstRead.accountBalances)
        XCTAssertEqual(firstTotal.amount(in: .omr).amountMinor, 325_000, "the write-path figure is the real amount, unmasked")

        // Read the persisted checkpoint FILE directly — it must hold the real amount too, never zero.
        let onDisk = BalanceCheckpointStore.load(fileURL: checkpointURL)
        XCTAssertEqual(onDisk?.accountBalances[acctId]?.amountMinor, 325_000,
                       "SH-031: the checkpoint file itself must never be poisoned with a zeroed/redacted amount")

        // And the (now fast-path) read after stealth is still on agrees too.
        let secondRead = await checkpointedTotal(service, accounts: accounts, repo: repo)
        let secondTotal = service.balance(for: .combinedAll, accounts: accounts, accountBalances: secondRead.accountBalances)
        XCTAssertEqual(secondTotal.amount(in: .omr).amountMinor, 325_000)
    }

    // MARK: - Non-conforming repository (e.g. the in-memory decoy) always falls back — no change needed

    func testNonConformingRepositoryAlwaysFullRecomputes() async {
        // DecoyTransactionRepository never conforms to `BalanceCheckpointIdentitySource`, so this exercises
        // the SAME guard `checkpointedAccountBalances` uses for any non-conforming repository.
        let decoy = DecoyTransactionRepository()
        let account = Account(id: acctId, name: "Wallet", bankName: nil, type: .cash, currency: .omr)
        let service = BalanceService()
        let result = await service.checkpointedAccountBalances(accounts: [account], repository: decoy)
        XCTAssertFalse(result.restoreDetected)
        // No checkpoint file should ever be written for a repository that can't prove its identity.
        XCTAssertNil(BalanceCheckpointStore.load(fileURL: checkpointURL))
    }

    // MARK: - deleteAll mints a fresh storeUUID (prevents an epoch-coincidence false-positive after a wipe)

    func testDeleteAllMintsAFreshStoreUUID() async throws {
        let (repo, accountStore) = try makeStore()
        try await accountStore.insert(Account(id: acctId, name: "Current", bankName: "Bank", type: .debit, currency: .omr))
        try await repo.insert(tx(acctId, 10_000, .credit, date: base))
        let (before, _) = await repo.checkpointIdentity()

        try await repo.deleteAll()

        let (after, epochAfter) = await repo.checkpointIdentity()
        XCTAssertNotEqual(before, after, "a full erasure starts a new store lifetime")
        XCTAssertEqual(epochAfter, 1, "epoch restarts alongside the fresh identity")
    }
}

// MARK: - P-3 (audit 2026-08-05): the checkpoint ships ON

/// PF-H was built, tested, and gated OFF — so the fast path reached nobody while every install paid the
/// full-scan cost. P-3 flipped it on. These pin the flip itself, because the obvious way to make it is
/// subtly a no-op: `@AppStorage`'s default literal only materializes when read through a live
/// `FeatureFlags` instance, and the accessor Home actually uses (`persistedBalanceCheckpointEnabled`,
/// read from a detached task) goes through `UserDefaults` directly, where an absent key reads `false`.
final class BalanceCheckpointDefaultOnTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "pfh-default-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    /// The actual regression guard: a fresh install (key never written) must get the fast path. If this
    /// fails, PF-H is dark again for everyone who never opened the toggle — i.e. everyone.
    func testAbsentKeyMeansEnabled() {
        XCTAssertNil(defaults.object(forKey: "ghawazi.balanceCheckpointEnabled"), "precondition: unset")
        XCTAssertTrue(FeatureFlags.persistedBalanceCheckpointEnabled(defaults: defaults),
                      "an install that never touched the toggle must get the checkpoint fast path")
    }

    /// The flag is retained as a kill switch, so an explicit `false` must still win over the new default.
    /// An absent key and an explicit `false` are different states and must not collapse into one.
    func testExplicitFalseStillDisablesIt() {
        defaults.set(false, forKey: "ghawazi.balanceCheckpointEnabled")
        XCTAssertFalse(FeatureFlags.persistedBalanceCheckpointEnabled(defaults: defaults),
                       "the kill switch must still work — that is the whole point of keeping the flag")
    }

    func testExplicitTrueIsEnabled() {
        defaults.set(true, forKey: "ghawazi.balanceCheckpointEnabled")
        XCTAssertTrue(FeatureFlags.persistedBalanceCheckpointEnabled(defaults: defaults))
    }
}
