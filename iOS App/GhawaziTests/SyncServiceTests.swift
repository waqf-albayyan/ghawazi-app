// Verifies v0.8.4 premium sync: a change on one device reaches another, and offline edits reconcile
// on reconnect. The backend is replaced by an in-process `FakeSyncServer` (an actor implementing
// `SyncClient`) so the multi-device behavior is exercised without a real Supabase — no network here.
import XCTest
import SwiftData
@testable import Ghawazi

final class SyncServiceTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self, SyncDeletionIntent.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    private func makeDevice(
        _ id: String,
        server: any SyncClient,
        recoverable: (any RecoverableDeletionStore)? = nil
    ) throws -> (SyncService, TransactionStore, AccountStore) {
        let (tx, acc) = try makeStores()
        let service = SyncService(
            transactions: tx, accounts: acc, client: server,
            store: InMemorySyncStateStore(), deviceId: id,
            egressLedger: nil,   // egress recording is asserted in the AppEnvironment wiring, not here
            isCloudSyncEntitled: { true },   // SEC-103: exercise the engine without provisioning a premium entitlement
            recoverableDeletions: recoverable
        )
        return (service, tx, acc)
    }

    private func sampleAccount() -> Account {
        Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr)
    }

    private func sampleTransaction(accountId: UUID, amountMinor: Int64 = 1_250, merchant: String = "Carrefour") -> Transaction {
        Transaction(
            accountId: accountId,
            amount: Money(amountMinor: amountMinor, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 1_000),
            merchantName: merchant,
            confidence: .high,
            createdAt: Date(timeIntervalSinceReferenceDate: 10)
        )
    }

    func testLocalClearDoesNotDeleteRemoteHistoryAcrossTwoRounds() async throws {
        let server = FakeSyncServer()
        let (a, tx, accounts) = try makeDevice("A", server: server)
        let (b, peer, _) = try makeDevice("B", server: server)
        let account = sampleAccount()
        let row = sampleTransaction(accountId: account.id)
        try await accounts.insert(account)
        try await tx.insert(row)
        try await a.sync()
        try await b.sync()
        try await tx.deleteAll()
        for _ in 0..<2 {
            try await a.sync()
            let wires = await server.lastPushedTransactionWires
            XCTAssertTrue(wires.allSatisfy { $0.deletedAt == nil })
            try await b.sync()
            let received = try await peer.fetch(id: row.id)
            XCTAssertEqual(received?.amount, row.amount)
        }
    }

    func testBudgetWithholdsPushUntilPageTwentyOne() async throws {
        let server = FakeSyncServer()
        let (device, tx, accounts) = try makeDevice("budget", server: server)
        let account = sampleAccount()
        var conflict = sampleTransaction(accountId: account.id)
        await server.seed(accounts: [AccountWire(account)], transactions: [TransactionWire(conflict)])
        try await device.sync()
        let initial = await server.pushCalls.count
        var local = conflict
        local.note = "pending"
        try await tx.update(local)
        conflict.note = "newer remote"
        let rows = (1...10_000).map { sampleTransaction(accountId: account.id, amountMinor: Int64($0)) } + [conflict]
        await server.seed(transactions: rows.map { TransactionWire($0) })
        await server.setPageSize(500)
        try await accounts.insert(sampleAccount())
        let first = try await device.sync()
        XCTAssertEqual(first.pull.pages, 20)
        XCTAssertTrue(first.pull.moreWork)
        XCTAssertEqual(first.pull.rowsReadPerPage.count, 20)
        XCTAssertEqual(first.pull.baselineRowsPerPage.last, 10_002)
        XCTAssertFalse(first.isComplete)
        let calls = await server.pushCalls
        XCTAssertEqual(calls.count, initial)
        let pending = try await tx.fetch(id: conflict.id)
        XCTAssertEqual(pending?.note, "pending")
        await server.beforeNextResponse { throw URLError(.notConnectedToInternet) }
        do {
            try await device.sync()
            XCTFail("Offline continuation cannot succeed")
        } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        let second = try await device.sync()
        XCTAssertTrue(second.isComplete)
        XCTAssertEqual(second.pull.pages, 1)
        XCTAssertEqual(second.push.transactionsPushed, 0)
        let result = try await tx.fetchAll()
        XCTAssertEqual(Set(result.map(\.id)), Set(rows.map(\.id)))
        XCTAssertEqual(result.first { $0.id == conflict.id }?.note, "newer remote")
    }

    func testRecoverySurvivesRelaunchAndRequiresExplicitResume() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = SyncRecovery(url: url)
        let old = try first.generation()
        try await first.withReset {}
        let second = SyncRecovery(url: url)
        XCTAssertTrue(second.isSuspended)
        XCTAssertNotEqual(try second.generation(), old)
        try second.resume()
        XCTAssertFalse(SyncRecovery(url: url).isSuspended)
    }

    func testDownloadOnlyCannotPushOrRebindToAnotherIdentity() async throws {
        let server = FakeSyncServer()
        let (tx, accounts) = try makeStores()
        let device = SyncService(transactions: tx, accounts: accounts, client: server, store: InMemorySyncStateStore(),
                                 deviceId: "download", egressLedger: nil, recoverableDeletions: nil)
        func rights(_ id: UUID) -> LegacyServiceRights {
            LegacyServiceRights(userId: id, lifetime: true, premiumExpiresAt: nil, cloudAI: true,
                                remoteDownload: true, remoteWrite: false)
        }
        let account = sampleAccount()
        await server.seed(accounts: [AccountWire(account)])
        try await accounts.insert(sampleAccount())
        let outcome = try await device.sync(rights: rights(UUID()), isCurrent: { true })
        XCTAssertTrue(outcome.downloadOnly)
        XCTAssertTrue(outcome.isComplete)
        let downloaded = try await accounts.fetch(id: account.id)
        XCTAssertEqual(downloaded, account)
        do {
            _ = try await device.sync(rights: rights(UUID()), isCurrent: { true })
            XCTFail("Another login may not adopt this ledger")
        } catch SyncError.identityChanged {}
        do {
            _ = try await device.push()
            XCTFail("No direct upload bypass")
        } catch SyncError.notEntitled {}
        let calls = await server.pushCalls
        XCTAssertTrue(calls.isEmpty)
    }

    func testMirrorLossReplaysFromBeginningWithoutRevivingTombstone() async throws {
        let server = FakeSyncServer()
        let account = sampleAccount()
        let kept = sampleTransaction(accountId: account.id)
        let removed = sampleTransaction(accountId: account.id)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recovery = SyncRecovery(url: directory.appendingPathComponent(SyncFileLocations.recoveryFileName))
        let mirror = FileSyncStateStore(url: directory.appendingPathComponent(SyncFileLocations.syncStateFileName))
        let (tx, accounts) = try makeStores()
        let rights = LegacyServiceRights(userId: UUID(), lifetime: false, premiumExpiresAt: nil,
                                         cloudAI: false, remoteDownload: true, remoteWrite: false)
        let device = SyncService(transactions: tx, accounts: accounts, client: server, store: mirror,
                                 deviceId: "stable", egressLedger: nil, recovery: recovery, recoverableDeletions: nil)
        await server.seed(accounts: [AccountWire(account)], transactions: [TransactionWire(kept), TransactionWire(removed)])
        let initial = try await device.sync(rights: rights, isCurrent: { true })
        XCTAssertGreaterThan(initial.pull.baselineBytesPerPage.first ?? 0, 0)
        try FileManager.default.removeItem(at: mirror.url)
        await server.seed(transactions: [TransactionWire(removed, deletedAt: SyncDate.string(Date()))])
        let replay = try await device.sync(rights: rights, isCurrent: { true })
        XCTAssertTrue(replay.isComplete)
        let baseline = try await mirror.load()
        XCTAssertEqual(baseline.transactions.map(\.id), [kept.id])
        let actual = try await tx.fetchAll()
        XCTAssertEqual(actual.map(\.id), [kept.id])
        try await recovery.withReset {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirror.url.path))
        do {
            _ = try await device.sync(rights: rights, isCurrent: { true })
            XCTFail("No automatic reconnect")
        } catch SyncError.recoverySuspended {}
    }

    func testDelayedResponseCannotCommitAfterResetAndResume() async throws {
        let recovery = SyncRecovery(url: nil)
        let server = FakeSyncServer()
        let (tx, accounts) = try makeStores()
        let store = InMemorySyncStateStore()
        let device = SyncService(transactions: tx, accounts: accounts, client: server, store: store,
                                 deviceId: "delayed", egressLedger: nil, isCloudSyncEntitled: { true },
                                 recovery: recovery, recoverableDeletions: nil)
        await server.seed(accounts: [AccountWire(sampleAccount())])
        await server.beforeNextResponse {
            try await recovery.withReset {}
            try recovery.resume()
        }
        do {
            try await device.sync()
            XCTFail("Stale page applied")
        } catch SyncError.recoverySuspended {}
        let rows = try await accounts.fetchAll()
        let mirror = await store.load()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertNil(mirror.cursor)
        let retry = try await device.sync()
        XCTAssertTrue(retry.isComplete)
        let restored = try await accounts.fetchAll()
        XCTAssertEqual(restored.count, 1)
    }

    func testNonAdvancingPageHoldsAndNeverPushes() async throws {
        let server = FakeSyncServer()
        let (device, _, _) = try makeDevice("stuck", server: server)
        await server.repeatCursor()
        let result = try await device.sync()
        XCTAssertTrue(result.pull.cursorHeld)
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.push.chunks, 0)
    }

    func testMoveFailureWithholdsParentRemovalAndRetryConverges() async throws {
        let server = FakeSyncServer()
        let (device, tx, accounts) = try makeDevice("move", server: server)
        let (peer, peerRows, peerAccounts) = try makeDevice("peer", server: server)
        var source = sampleAccount()
        source.isArchived = true
        let destination = sampleAccount()
        let row = sampleTransaction(accountId: source.id)
        try await accounts.insert(source)
        try await accounts.insert(destination)
        try await tx.insert(row)
        try await device.sync()
        try await peer.sync()
        try await accounts.removeAccount(source, destination: .account(destination), expectedRows: [row])
        await server.setFailTransactionWritesOnce()
        let failed = try await device.sync()
        XCTAssertFalse(failed.isComplete)
        let sent = await server.lastPushedAccountWires
        XCTAssertFalse(sent.contains { $0.deletedAt != nil })
        let retry = try await device.sync()
        XCTAssertTrue(retry.isComplete)
        let removed = await server.lastPushedAccountWires
        XCTAssertNotNil(removed.first?.deletedAt)
        try await peer.sync()
        let parent = try await peerAccounts.fetch(id: source.id)
        let moved = try await peerRows.fetch(id: row.id)
        XCTAssertNil(parent)
        XCTAssertEqual(moved?.accountId, destination.id)
    }

    func testFirstPullExplicitlyRequestsEpoch() throws {
        let body = HTTPSyncClient.PullRequestBody(deviceId: "phone", since: nil)
        let data = try JSONEncoder().encode(body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["since"] as? String, "1970-01-01T00:00:00Z")
    }

    func testOriginalAmountRoundTripAndInvalidTriple() throws {
        let tx = Transaction(accountId: UUID(), amount: Money(amountMinor: 3125, currency: .omr),
                             originalAmount: Money(amountMinor: 810, currency: Currency(code: "USD")),
                             direction: .debit, date: Date())
        let wire = TransactionWire(tx)
        XCTAssertEqual(wire.toTransaction()?.amount, tx.amount)
        XCTAssertEqual(wire.toTransaction()?.originalAmount, tx.originalAmount)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        json.removeValue(forKey: "originalCurrencyScale")
        let partial = try JSONDecoder().decode(TransactionWire.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(partial.toTransaction())
    }

    // MARK: - Done-when: a change on device A appears on device B

    func testChangeOnOneDeviceAppearsOnAnother() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)
        let (deviceB, txB, accB) = try makeDevice("B", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        let tx = sampleTransaction(accountId: account.id)
        try await txA.insert(tx)

        try await deviceA.sync() // pushes A's data to the server
        try await deviceB.sync() // pulls it down to B

        let bAccounts = try await accB.fetchAll(includeArchived: true)
        let bTransactions = try await txB.fetchAll()
        XCTAssertEqual(bAccounts.map(\.id), [account.id])
        XCTAssertEqual(bTransactions.map(\.id), [tx.id])
        XCTAssertEqual(bTransactions.first?.amount.amountMinor, 1_250)
        XCTAssertEqual(bTransactions.first?.amount.currency.minorUnitScale, 3) // OMR survived
    }

    // MARK: - Done-when: offline edits reconcile on reconnect

    func testOfflineEditReconcilesOnReconnect() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)
        let (deviceB, txB, _) = try makeDevice("B", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        let tx = sampleTransaction(accountId: account.id)
        try await txA.insert(tx)
        try await deviceA.sync()
        try await deviceB.sync() // both devices now share the transaction

        // A edits the transaction while "offline", then reconnects and syncs.
        let edited = Transaction(
            id: tx.id, accountId: tx.accountId,
            amount: Money(amountMinor: 9_999, currency: .omr),
            direction: tx.direction, date: tx.date,
            merchantName: "Lulu", confidence: tx.confidence, createdAt: tx.createdAt
        )
        try await txA.update(edited)
        try await deviceA.sync() // pushes the edit
        try await deviceB.sync() // pulls the edit

        let bTx = try await txB.fetch(id: tx.id)
        XCTAssertEqual(bTx?.amount.amountMinor, 9_999)
        XCTAssertEqual(bTx?.merchantName, "Lulu")
    }

    // MARK: - B3 conflict: version-compare resolves to the first edit that reached the server

    /// With server-assigned version tokens (B3), a concurrent-edit conflict is resolved deterministically:
    /// the first edit to reach the server wins, and a device that later pulls sees the server is strictly
    /// newer than its recorded baseline version and ADOPTS it (dropping its own unpushed concurrent edit),
    /// instead of the old "last device to sync overwrites the server" behavior. This converges (no flip-flop).
    func testConcurrentEditsResolveByServerVersion() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)
        let (deviceB, txB, _) = try makeDevice("B", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        let tx = sampleTransaction(accountId: account.id)
        try await txA.insert(tx)
        try await deviceA.sync()
        try await deviceB.sync() // both devices record the tx's initial server version in their baseline

        // Both edit the same transaction offline, differently.
        func edit(_ amount: Int64, _ merchant: String) -> Transaction {
            Transaction(id: tx.id, accountId: tx.accountId,
                        amount: Money(amountMinor: amount, currency: .omr),
                        direction: tx.direction, date: tx.date,
                        merchantName: merchant, confidence: tx.confidence, createdAt: tx.createdAt)
        }
        try await txA.update(edit(1_111, "A-merchant"))
        try await txB.update(edit(2_222, "B-merchant"))

        try await deviceA.sync()           // A pushes its edit FIRST → server version advances to A's edit
        var aTx = try await txA.fetch(id: tx.id)
        XCTAssertEqual(aTx?.amount.amountMinor, 1_111, "A keeps its own edit through its pull (server not newer)")

        try await deviceB.sync()           // B pulls: server is strictly newer than B's baseline → B adopts A
        let bTx = try await txB.fetch(id: tx.id)
        XCTAssertEqual(bTx?.amount.amountMinor, 1_111, "B drops its concurrent edit and adopts the server-newer value")

        try await deviceA.sync()           // A stays on its (winning) value; nothing flips back
        aTx = try await txA.fetch(id: tx.id)
        XCTAssertEqual(aTx?.amount.amountMinor, 1_111, "first edit to reach the server wins; converges")
    }

    // MARK: - Delta push: an unchanged second sync sends nothing (no server thrash / ping-pong)

    func testSecondSyncPushesNoUnchangedRows() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        try await txA.insert(sampleTransaction(accountId: account.id))

        try await deviceA.sync()
        let firstPush = await server.lastPushCounts()
        XCTAssertEqual(firstPush.accounts, 1)
        XCTAssertEqual(firstPush.transactions, 1)

        try await deviceA.sync() // nothing changed locally
        let secondPush = await server.lastPushCounts()
        XCTAssertEqual(secondPush.accounts, 0)
        XCTAssertEqual(secondPush.transactions, 0)
    }

    // MARK: - SEC-24: originate deletes on push (tombstone emission)

    /// A row deleted locally on device A propagates to device B as a delete, and A does not re-push the
    /// tombstone forever once the push is agreed into the baseline.
    func testLocalDeleteOriginatesTombstoneAndPropagates() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)
        let (deviceB, txB, accB) = try makeDevice("B", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        let tx = sampleTransaction(accountId: account.id)
        try await txA.insert(tx)
        try await deviceA.sync() // A pushes account + transaction
        try await deviceB.sync() // B pulls both
        let bBefore = try await txB.fetchAll().map(\.id)
        XCTAssertEqual(bBefore, [tx.id])

        // Delete the transaction locally on A, then sync: A must ORIGINATE a tombstone (SEC-24).
        try await txA.delete(id: tx.id)
        try await deviceA.sync()
        let deletePush = await server.lastPushCounts()
        XCTAssertEqual(deletePush.transactions, 1, "the local delete should be pushed as a tombstone")
        XCTAssertEqual(deletePush.accounts, 0, "the untouched account should not be re-pushed")

        // B pulls the tombstone → the transaction is removed on B, the account stays.
        try await deviceB.sync()
        let bTx = try await txB.fetchAll().map(\.id)
        let bAcc = try await accB.fetchAll(includeArchived: true).map(\.id)
        XCTAssertEqual(bTx, [])
        XCTAssertEqual(bAcc, [account.id])

        // A must not re-push the tombstone on the next sync (it left the baseline once agreed).
        try await deviceA.sync()
        let idlePush = await server.lastPushCounts()
        XCTAssertEqual(idlePush.transactions, 0)
        XCTAssertEqual(idlePush.accounts, 0)
    }

    // MARK: - S-03: chunked push (≤500 rows per kind per request, one idempotency key per chunk)

    func testInvalidOversizedPullDoesNotStartAnUpload() async throws {
        let server = FakeSyncServer()
        let (device, _, accounts) = try makeDevice("oversized", server: server)
        let account = sampleAccount()
        try await accounts.insert(account)
        let rows = (1...501).map { sampleTransaction(accountId: account.id, amountMinor: Int64($0)) }
        await server.seed(transactions: rows.map { TransactionWire($0) })
        do {
            _ = try await device.sync()
            XCTFail("The production API never returns more than 500 rows per table")
        } catch SyncError.malformedResponse {}
        let attempts = await server.pushCalls
        XCTAssertTrue(attempts.isEmpty)
    }

    func testLargePushIsChunkedWithDistinctIdempotencyKeys() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        for i in 0..<(SyncService.maxRowsPerPushChunk + 50) {
            try await txA.insert(sampleTransaction(accountId: account.id, amountMinor: Int64(i + 1)))
        }

        // The production pull API caps a page at 500 rows per kind. A compliant
        // server echoes this 550-row push over multiple pages on the next pass.
        await server.setPageSize(500)
        let outcome = try await deviceA.sync()
        XCTAssertEqual(outcome.push.chunks, 2, "550 transactions must split into two ≤500-row chunks")
        let calls = await server.pushCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertLessThanOrEqual(calls[0].transactions, SyncService.maxRowsPerPushChunk)
        XCTAssertLessThanOrEqual(calls[1].transactions, SyncService.maxRowsPerPushChunk)
        XCTAssertEqual(calls[0].transactions + calls[1].transactions, SyncService.maxRowsPerPushChunk + 50)
        XCTAssertNotEqual(calls[0].idempotencyKey, calls[1].idempotencyKey,
                          "each chunk is its own batch under its own S-16 idempotency key")
        XCTAssertFalse(calls[0].idempotencyKey.isEmpty)

        // Everything was acknowledged → folded into the baseline → nothing re-pushed.
        let replay = try await deviceA.sync()
        XCTAssertEqual(replay.pull.pages, 2)
        XCTAssertTrue(replay.isComplete)
        let idle = await server.lastPushCounts()
        XCTAssertEqual(idle.transactions, 0)
        XCTAssertEqual(idle.accounts, 0)
    }

    // MARK: - S-05: server-rejected / failed rows stay dirty and are re-pushed

    func testRejectedRowStaysDirtyAndIsRetried() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        let good = sampleTransaction(accountId: account.id, amountMinor: 100, merchant: "Good")
        let bad = sampleTransaction(accountId: account.id, amountMinor: 200, merchant: "Bad")
        try await txA.insert(good)
        try await txA.insert(bad)

        await server.setRejectedTransactionIds([bad.id.uuidString])
        let first = try await deviceA.sync()
        XCTAssertEqual(first.push.rejectedRows, 1, "the reject must be surfaced on the outcome")

        // The server stops rejecting (e.g. transient validation state); the row must still be dirty.
        await server.setRejectedTransactionIds([])
        try await deviceA.sync()
        let retried = await server.lastPushedTransactionWires
        XCTAssertEqual(retried.map(\.id), [bad.id.uuidString],
                       "ONLY the rejected row is re-pushed; the acknowledged row was folded")

        try await deviceA.sync()
        let idle = await server.lastPushCounts()
        XCTAssertEqual(idle.transactions, 0, "once acknowledged, the row leaves the dirty set")
    }

    func testUnidentifiedRejectionKeepsWholeKindDirty() async throws {
        let server = FakeSyncServer()
        let (device, transactions, accounts) = try makeDevice("A", server: server)
        let account = sampleAccount()
        try await accounts.insert(account)
        let good = sampleTransaction(accountId: account.id, amountMinor: 100, merchant: "Good")
        let bad = sampleTransaction(accountId: account.id, amountMinor: 200, merchant: "Bad")
        try await transactions.insert(good)
        try await transactions.insert(bad)
        await server.setRejectedTransactionIds([bad.id.uuidString])
        await server.setUnidentifiedRejections(true)
        let first = try await device.push()
        XCTAssertEqual(first.rejectedRows, 1)
        await server.setRejectedTransactionIds([])
        try await device.push()
        let retried = await server.lastPushedTransactionWires
        XCTAssertEqual(Set(retried.map(\.id)), [good.id.uuidString, bad.id.uuidString],
                       "An unidentified rejection must not acknowledge the refused row or guess its ID")
        try await device.push()
        let idle = await server.lastPushCounts()
        XCTAssertEqual(idle.transactions, 0)
    }

    func testFailedRowsAreRePushedNextSync() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        let tx = sampleTransaction(accountId: account.id)
        try await txA.insert(tx)

        await server.setFailTransactionWritesOnce()
        let first = try await deviceA.sync()
        XCTAssertEqual(first.push.failedRows, 1, "the write failure must be surfaced on the outcome")

        // Second sync: the failed row was NOT folded into the baseline, so it is pushed again.
        try await deviceA.sync()
        let retried = await server.lastPushedTransactionWires
        XCTAssertEqual(retried.map(\.id), [tx.id.uuidString], "a server-failed row must be re-pushed")

        try await deviceA.sync()
        let idle = await server.lastPushCounts()
        XCTAssertEqual(idle.transactions, 0)
    }

    // MARK: - S-06: hasMore pagination is drained in one sync cycle

    func testEmptyReplayAcknowledgementKeepsAccountAndUnpaidTransactionDirty() async throws {
        LostSyncReplayURLProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LostSyncReplayURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = HTTPSyncClient(
            config: SupabaseConfig(url: URL(string: "https://sync-replay.invalid")!, anonKey: "synthetic-key"),
            accessToken: { "synthetic-token" }, session: session, maxAttempts: 2)
        let (device, transactions, accounts) = try makeDevice("lost-replay", server: client)
        let account = sampleAccount()
        try await accounts.insert(account)
        var transaction = sampleTransaction(accountId: account.id)
        transaction.status = .unpaid
        try await transactions.insert(transaction)
        let first = try await device.push()
        XCTAssertEqual(first.failedRows, 2, "Empty replay cannot prove either kind landed")
        XCTAssertFalse(SyncNowResult.succeeded(SyncOutcome(push: first)).isFullyInSync)
        let firstBodies = LostSyncReplayURLProtocol.bodies()
        XCTAssertEqual(firstBodies.count, 2, "Real HTTP client must retry the lost response")
        XCTAssertEqual(firstBodies[0], firstBodies[1], "Retry preserves the exact body and idempotency key")
        let second = try await device.push()
        XCTAssertEqual(second.rejectedRows, 1, "Old server still rejects unpaid; no server upgrade assumed")
        XCTAssertFalse(SyncNowResult.succeeded(SyncOutcome(push: second)).isFullyInSync)
        let bodies = LostSyncReplayURLProtocol.bodies()
        let retry = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[2]) as? [String: Any])
        XCTAssertEqual((retry["accounts"] as? [[String: Any]])?.first?["id"] as? String, account.id.uuidString)
        XCTAssertEqual((retry["transactions"] as? [[String: Any]])?.first?["id"] as? String, transaction.id.uuidString)
        XCTAssertEqual((retry["transactions"] as? [[String: Any]])?.first?["status"] as? String, "unpaid")
        let initial = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        XCTAssertNotEqual(initial["idempotencyKey"] as? String, retry["idempotencyKey"] as? String)
        _ = try await device.push()
        let stillRejected = try XCTUnwrap(JSONSerialization.jsonObject(with: LostSyncReplayURLProtocol.bodies()[3]) as? [String: Any])
        XCTAssertEqual((stillRejected["accounts"] as? [[String: Any]])?.count, 0, "Acknowledged account folds independently")
        XCTAssertEqual((stillRejected["transactions"] as? [[String: Any]])?.first?["id"] as? String, transaction.id.uuidString)
        // Only a supported local correction followed by a complete ACK can stop this row retrying.
        transaction.status = .posted
        try await transactions.update(transaction)
        let corrected = try await device.push()
        XCTAssertTrue(SyncNowResult.succeeded(SyncOutcome(push: corrected)).isFullyInSync)
        _ = try await device.push()
        let idle = try XCTUnwrap(JSONSerialization.jsonObject(with: LostSyncReplayURLProtocol.bodies()[5]) as? [String: Any])
        XCTAssertEqual((idle["accounts"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((idle["transactions"] as? [[String: Any]])?.count, 0)
    }

    func testEmptyAcknowledgementKeepsOriginatedAccountAndTransactionDeletesDirty() async throws {
        let server = FakeSyncServer()
        let (device, transactions, accounts) = try makeDevice("deletes", server: server)
        var account = sampleAccount()
        account.isArchived = true
        let transaction = sampleTransaction(accountId: account.id)
        try await accounts.insert(account)
        try await transactions.insert(transaction)
        _ = try await device.push()
        try await transactions.delete(id: transaction.id)
        try await accounts.removeAccount(account, destination: .unassigned, expectedRows: [])
        await server.overrideNextAcknowledgement(accounts: .init(upserted: 0), transactions: .init(upserted: 0))
        let first = try await device.push()
        XCTAssertEqual(first.failedRows, 1)
        XCTAssertEqual(first.accountsPushed, 0, "Account deletion must wait for the child ACK")
        let firstWires = await server.lastPushedTransactionWires
        XCTAssertEqual(firstWires.map(\.id), [transaction.id.uuidString])
        XCTAssertNotNil(firstWires.first?.deletedAt)
        let retry = try await device.push()
        XCTAssertEqual(retry.chunks, 2)
        let calls = await server.pushCalls
        XCTAssertEqual(calls.suffix(2).map { $0.transactions }, [1, 0])
        XCTAssertEqual(calls.suffix(2).map { $0.accounts }, [0, 1])
        let accountWires = await server.lastPushedAccountWires
        XCTAssertEqual(accountWires.map(\.id), [account.id.uuidString])
        XCTAssertNotNil(accountWires.first?.deletedAt)
        _ = try await device.push()
        let idle = await server.lastPushCounts()
        XCTAssertEqual(idle.accounts, 0)
        XCTAssertEqual(idle.transactions, 0)
    }

    func testInvalidAcknowledgementsPreserveBothKindsAndBoundFailureCounts() async throws {
        for invalid in [SyncPushResponse.Outcome(upserted: -1), .init(upserted: 2),
                        .init(upserted: 1, rejected: [UUID().uuidString]),
                        .init(upserted: 1, failed: -1), .init(upserted: 1, failed: Int.max)] {
            let server = FakeSyncServer()
            let (device, transactions, accounts) = try makeDevice("invalid", server: server)
            let account = sampleAccount()
            try await accounts.insert(account)
            let transaction = sampleTransaction(accountId: account.id)
            try await transactions.insert(transaction)
            await server.overrideNextAcknowledgement(accounts: invalid, transactions: invalid)
            let result = try await device.push()
            XCTAssertEqual(result.failedRows, 2)
            XCTAssertFalse(SyncNowResult.succeeded(SyncOutcome(push: result)).isFullyInSync)
            _ = try await device.push()
            let wires = await server.lastPushedTransactionWires
            let accountWires = await server.lastPushedAccountWires
            XCTAssertEqual(wires.map(\.id), [transaction.id.uuidString])
            XCTAssertEqual(accountWires.map(\.id), [account.id.uuidString])
        }
    }

    func testPullDrainsHasMorePagesInOneSync() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)
        let (deviceB, txB, accB) = try makeDevice("B", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        try await txA.insert(sampleTransaction(accountId: account.id, amountMinor: 1))
        try await txA.insert(sampleTransaction(accountId: account.id, amountMinor: 2))
        try await deviceA.sync()

        await server.setPageSize(1)   // 3 rows on the server → 3 pages
        let before = await server.pullCalls
        let outcome = try await deviceB.sync()
        let after = await server.pullCalls
        XCTAssertGreaterThanOrEqual(after - before, 3, "the client must loop hasMore pages, not stop at one")
        XCTAssertGreaterThanOrEqual(outcome.pull.pages, 3)

        let bAccounts = try await accB.fetchAll(includeArchived: true)
        let bTransactions = try await txB.fetchAll()
        XCTAssertEqual(bAccounts.count, 1)
        XCTAssertEqual(bTransactions.count, 2, "the whole backlog lands in ONE sync cycle")
    }

    // MARK: - S-07: a skipped (orphan) row holds the cursor and is applied next cycle, never lost

    func testOrphanTransactionHoldsCursorAndAppliesOnceAccountArrives() async throws {
        let server = FakeSyncServer()
        let (deviceB, txB, _) = try makeDevice("B", server: server)

        // The server serves a transaction whose account the device has never seen (row ordering /
        // separately-tombstoned account). It must be deferred, NOT skipped past.
        let account = sampleAccount()
        let orphanTx = sampleTransaction(accountId: account.id)
        await server.seed(transactions: [TransactionWire(orphanTx)])

        let first = try await deviceB.sync()
        XCTAssertEqual(first.pull.deferredRows, 1)
        XCTAssertFalse(first.isComplete)
        XCTAssertEqual(first.push.chunks, 0)
        XCTAssertTrue(first.pull.cursorHeld, "the cursor must not advance past the orphan")
        let bEmpty = try await txB.fetchAll()
        XCTAssertTrue(bEmpty.isEmpty, "no orphan row is inserted")

        // The account arrives on the server; the next cycle re-requests the held page and applies BOTH.
        await server.seed(accounts: [AccountWire(account)])
        let second = try await deviceB.sync()
        XCTAssertEqual(second.pull.deferredRows, 0)
        XCTAssertFalse(second.pull.cursorHeld)
        let bTx = try await txB.fetchAll()
        XCTAssertEqual(bTx.map(\.id), [orphanTx.id], "the deferred row is applied — never permanently lost")
    }

    // MARK: - S-08: tombstone-wins over a concurrent local edit (with the SEC-100 recovery net)

    func testTombstoneWinsOverPendingLocalEditAndIsRecoverable() async throws {
        let server = FakeSyncServer()
        let recoverable = InMemoryRecoverableDeletionStore()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)
        let (deviceB, txB, _) = try makeDevice("B", server: server, recoverable: recoverable)

        let account = sampleAccount()
        try await accA.insert(account)
        let tx = sampleTransaction(accountId: account.id)
        try await txA.insert(tx)
        try await deviceA.sync()
        try await deviceB.sync() // both devices share the row

        // B edits the row offline; A deletes it and syncs the tombstone first.
        let edited = Transaction(
            id: tx.id, accountId: tx.accountId,
            amount: Money(amountMinor: 7_777, currency: .omr),
            direction: tx.direction, date: tx.date,
            merchantName: "Edited-on-B", confidence: tx.confidence, createdAt: tx.createdAt
        )
        try await txB.update(edited)
        try await txA.delete(id: tx.id)
        try await deviceA.sync()   // tombstone reaches the server

        try await deviceB.sync()   // B pulls the tombstone: delete wins, deterministically
        let bTx = try await txB.fetchAll()
        XCTAssertTrue(bTx.isEmpty, "S-08: a pulled tombstone removes the row even with a pending local edit")

        // The destroyed (edited) row is staged in the SEC-100 recovery window — S-18: before the delete.
        let staged = await recoverable.recoverable(asOf: Date())
        XCTAssertEqual(staged.transactions.map(\.row.id), [tx.id])
        XCTAssertEqual(staged.transactions.first?.row.amount.amountMinor, 7_777,
                       "the recovery copy is the local (edited) row the tombstone destroyed")

        // And B must not resurrect the row on its next push (no re-originated wire).
        try await deviceB.sync()
        let idle = await server.lastPushCounts()
        XCTAssertEqual(idle.transactions, 0)
    }

    // MARK: - S-15: originated deletedAt is clamped by the last-known server time

    func testOriginatedTombstoneDeletedAtClampedToServerTime() async throws {
        let server = FakeSyncServer()
        let (deviceA, txA, accA) = try makeDevice("A", server: server)

        let account = sampleAccount()
        try await accA.insert(account)
        let tx = sampleTransaction(accountId: account.id)
        try await txA.insert(tx)
        try await deviceA.sync()   // records the fake server's (far-past) serverTime

        try await txA.delete(id: tx.id)
        try await deviceA.sync()
        let tombstones = await server.lastPushedTransactionWires
        let deletedAtString = try XCTUnwrap(tombstones.first?.deletedAt)
        let deletedAt = try XCTUnwrap(SyncDate.date(deletedAtString))
        // The fake server's clock lives at ~reference+1,000,000s (2001); the device clock is "now"
        // (far ahead). min(now, lastServerTime) must have chosen the server side.
        XCTAssertLessThan(deletedAt, Date(timeIntervalSinceReferenceDate: 2_000_000),
                          "deletedAt must be clamped to min(deviceNow, last server time)")
    }

    // MARK: - S-04: egress clamps (name / merchant) + clamped-tail edits still push

    func testAccountWireClampsNameAndBankNameOnEgress() {
        let longName = String(repeating: "ن", count: 300)
        let account = Account(name: longName, bankName: longName, type: .debit, currency: .omr)
        let wire = AccountWire(account)
        XCTAssertEqual(wire.name.count, AccountWire.maxNameLength)
        XCTAssertEqual(wire.bankName?.count, AccountWire.maxNameLength)
    }

    func testTransactionWireClampsMerchantOnEgress() {
        let tx = sampleTransaction(accountId: UUID(), merchant: String(repeating: "m", count: 300))
        XCTAssertEqual(TransactionWire(tx).merchantName?.count, TransactionWire.maxMerchantLength)
    }

    func testEditBeyondNameClampIsStillPushed() async throws {
        let server = FakeSyncServer()
        let (deviceA, _, accA) = try makeDevice("A", server: server)

        let stem = String(repeating: "a", count: AccountWire.maxNameLength)
        let account = Account(name: stem + "tail-one", bankName: nil, type: .debit, currency: .omr)
        try await accA.insert(account)
        try await deviceA.sync()

        // The edit lives entirely beyond the clamp: the WIRE is identical, the domain name is not.
        let edited = Account(
            id: account.id, name: stem + "tail-two", bankName: nil, type: account.type,
            currency: account.currency, isArchived: account.isArchived
        )
        try await accA.update(edited)
        try await deviceA.sync()
        let push = await server.lastPushCounts()
        XCTAssertEqual(push.accounts, 1, "an edit past the egress clamp must still be detected and pushed")
    }

    // MARK: - S-15: signer skew offset + Date-header parsing

    func testSignerOffsetShiftsTimestamp() {
        let pinned = Date(timeIntervalSince1970: 1_000_000)
        let signer = SyncRequestSigner(keyData: Data(repeating: 7, count: 32), now: { pinned })
        let base = signer.headers(method: "POST", path: "/functions/v1/sync-push", body: Data())
        let shifted = signer.offset(by: 420).headers(method: "POST", path: "/functions/v1/sync-push", body: Data())
        let baseTs = Int(base[SyncRequestSigner.timestampHeader] ?? "") ?? 0
        let shiftedTs = Int(shifted[SyncRequestSigner.timestampHeader] ?? "") ?? 0
        XCTAssertEqual(shiftedTs - baseTs, 420, "offset(by:) must shift the signed timestamp")
        XCTAssertNotEqual(base[SyncRequestSigner.signatureHeader], shifted[SyncRequestSigner.signatureHeader])
    }

    func testHTTPDateParsing() {
        XCTAssertNotNil(HTTPSyncClient.httpDate("Sun, 06 Nov 1994 08:49:37 GMT"))
        XCTAssertNil(HTTPSyncClient.httpDate(nil))
        XCTAssertNil(HTTPSyncClient.httpDate("not a date"))
    }

    // MARK: - Audit trail (v0.8.6)

    func testSyncRecordsAuditEvents() async throws {
        let server = FakeSyncServer()
        let (tx, acc) = try makeStores()
        let audit = InMemoryAuditLog()
        let device = SyncService(
            transactions: tx, accounts: acc, client: server,
            store: InMemorySyncStateStore(), deviceId: "A", auditLog: audit,
            egressLedger: nil,
            isCloudSyncEntitled: { true },   // SEC-103
            recoverableDeletions: nil
        )

        let account = sampleAccount()
        try await acc.insert(account)
        try await tx.insert(sampleTransaction(accountId: account.id))
        try await device.sync()

        let events = await audit.all()
        XCTAssertTrue(events.contains { $0.event == "sync.pull" })
        XCTAssertTrue(events.contains { $0.event == "sync.push" })
        let push = try XCTUnwrap(events.first { $0.event == "sync.push" })
        XCTAssertEqual(push.metadata["accounts"], 1)
        XCTAssertEqual(push.metadata["transactions"], 1)
    }

    // MARK: - SEC-103: entitlement gate

    func testSyncThrowsWhenNotEntitled() async throws {
        let server = FakeSyncServer()
        let (tx, acc) = try makeStores()
        let device = SyncService(
            transactions: tx, accounts: acc, client: server,
            store: InMemorySyncStateStore(), deviceId: "A",
            egressLedger: nil,
            isCloudSyncEntitled: { false },   // free/lapsed tier
            recoverableDeletions: nil
        )
        do {
            try await device.sync()
            XCTFail("Expected SyncError.notEntitled")
        } catch SyncError.notEntitled {
            // expected — a free/lapsed tier fails closed before any round-trip
        }
    }

    // MARK: - Wire mapping

    func testWireRoundTripsAccount() {
        let account = Account(name: "Visa", bankName: "Bank Nizwa", type: .credit, currency: .omr, isArchived: true)
        XCTAssertEqual(AccountWire(account).toAccount(), account)
    }

    func testWireRoundTripsTransactionButDropsRawMessage() {
        let tx = Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 1_250, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 12_345),
            merchantName: "X", categoryId: UUID(),
            confidence: Confidence(level: .medium, score: 0.6),
            note: "n", rawMessage: "secret source",
            createdAt: Date(timeIntervalSinceReferenceDate: 1)
        )
        let restored = TransactionWire(tx).toTransaction()
        XCTAssertNil(restored?.rawMessage, "raw source is never synced")
        var withoutRaw = tx
        withoutRaw.rawMessage = nil
        XCTAssertEqual(restored, withoutRaw)
    }

    func testWireRoundTripsLocationExcludedAndBusinessFlags() {
        // These user-editable fields must survive the wire so a flag-only edit reaches the other device.
        let tx = Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 1_250, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 12_345),
            location: "Ruwi branch",
            excludedFromReports: true,
            isBusiness: true,
            createdAt: Date(timeIntervalSinceReferenceDate: 1)
        )
        let restored = TransactionWire(tx).toTransaction()
        XCTAssertEqual(restored?.location, "Ruwi branch")
        XCTAssertEqual(restored?.excludedFromReports, true)
        XCTAssertEqual(restored?.isBusiness, true)
    }

    func testWireChangeDetectionSensitiveToFlagOnlyEdit() {
        // A pure flag-only edit must produce a DIFFERENT wire, so push()'s wire-diff detects it.
        let base = Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 1_250, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 12_345),
            createdAt: Date(timeIntervalSinceReferenceDate: 1)
        )
        var edited = base
        edited.excludedFromReports = true
        XCTAssertNotEqual(TransactionWire(base), TransactionWire(edited),
                          "Toggling excludedFromReports must change the wire so the edit is pushed.")
        var businessEdit = base
        businessEdit.isBusiness = true
        XCTAssertNotEqual(TransactionWire(base), TransactionWire(businessEdit))
        var locationEdit = base
        locationEdit.location = "Seeb"
        XCTAssertNotEqual(TransactionWire(base), TransactionWire(locationEdit))
    }

    func testTransactionWireBackwardCompatibleWhenNewFieldsAbsent() throws {
        // An older payload missing the new keys must still decode (flags default false, location nil).
        let json = """
        {"id":"\(UUID().uuidString)","accountId":"\(UUID().uuidString)","amountMinor":1000,
         "currencyCode":"OMR","direction":"debit","occurredAt":"2026-06-01T00:00:00.000Z",
         "confidenceLevel":"high","confidenceScore":1.0,"createdAt":"2026-06-01T00:00:00.000Z"}
        """.data(using: .utf8)!
        let wire = try JSONDecoder().decode(TransactionWire.self, from: json)
        let tx = try XCTUnwrap(wire.toTransaction())
        XCTAssertNil(tx.location)
        XCTAssertFalse(tx.excludedFromReports)
        XCTAssertFalse(tx.isBusiness)
    }

    func testTransactionWireUsesServerJSONKeys() throws {
        let tx = sampleTransaction(accountId: UUID())
        let data = try JSONEncoder().encode(TransactionWire(tx))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object["amountMinor"])
        XCTAssertNotNil(object["occurredAt"])
        XCTAssertNotNil(object["confidenceLevel"])
        XCTAssertNil(object["rawMessage"], "wire never carries raw source")
    }

    // MARK: - HTTP client

    func testHTTPClientRequiresAuth() async {
        let config = SupabaseConfig(url: URL(string: "https://example.supabase.example.invalid")!, anonKey: "anon")
        let client = HTTPSyncClient(config: config, accessToken: { nil })
        do {
            _ = try await client.pull(deviceId: "A", since: nil)
            XCTFail("Expected SyncError.notAuthenticated")
        } catch SyncError.notAuthenticated {
            // expected — no network call is made without a token
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testEndpointBuildsFunctionURL() {
        let config = SupabaseConfig(url: URL(string: "https://x.supabase.example.invalid/")!, anonKey: "anon")
        XCTAssertEqual(
            HTTPSyncClient.endpoint(config, "sync-pull").absoluteString,
            "https://x.supabase.example.invalid/functions/v1/sync-pull"
        )
    }
}

/// Reproduces the old server's lost verdict: its first delivery stores the dedup key, rejects an
/// unsupported unpaid row, then loses the response. Replaying the SAME request returns an empty
/// acknowledgement. New batches still reject unpaid rows and acknowledge supported rows, proving
/// that the account folds independently and the transaction stays dirty. No request reaches a network.
private final class LostSyncReplayURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var capturedBodies: [Data] = []

    static func reset() { lock.lock(); defer { lock.unlock() }; capturedBodies = [] }
    static func bodies() -> [Data] { lock.lock(); defer { lock.unlock() }; return capturedBodies }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.drain) ?? Data()
        Self.lock.lock()
        let index = Self.capturedBodies.count
        Self.capturedBodies.append(body)
        Self.lock.unlock()
        if index == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let accounts = (payload["accounts"] as? [[String: Any]])?.count ?? 0
        let transactions = payload["transactions"] as? [[String: Any]] ?? []
        let rejected = transactions.filter { $0["status"] as? String == "unpaid" }.compactMap { $0["id"] as? String }
        let responseBody: [String: Any] = [
            "accounts": ["upserted": index == 1 ? 0 : accounts, "rejected": [], "failed": 0],
            "transactions": ["upserted": index == 1 ? 0 : transactions.count - rejected.count,
                             "rejected": index == 1 ? [] : rejected, "failed": 0],
            "serverTime": "2026-10-10T12:00:00.000Z"
        ]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: responseBody))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    private static func drain(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - In-process fake backend

/// Minimal stand-in for the `sync-pull` / `sync-push` edge functions. Stores the latest wire per id
/// with a strictly increasing stamp, so `pull(since:)` returns rows changed after a cursor. Last push
/// wins (overwrites the stored wire), matching the server's last-write-wins policy. Supports the S-05
/// per-row verdicts (rejected ids / failed counts), S-06 pagination, and records push calls with their
/// S-16 idempotency keys.
private actor FakeSyncServer: SyncClient {
    private var accounts: [String: (wire: AccountWire, stamp: Date)] = [:]
    private var transactions: [String: (wire: TransactionWire, stamp: Date)] = [:]
    private var beforeResponse: (@Sendable () async throws -> Void)?
    private var stuck = false
    func beforeNextResponse(_ hook: @escaping @Sendable () async throws -> Void) { beforeResponse = hook }
    func repeatCursor() { stuck = true }
    private var tick = 0
    private let base = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private(set) var lastPush: (accounts: Int, transactions: Int) = (0, 0)
    /// S-03/S-16: every push call, in order (row counts per kind + the batch idempotency key).
    private(set) var pushCalls: [(accounts: Int, transactions: Int, idempotencyKey: String)] = []
    private(set) var pullCalls = 0
    /// S-15: the raw wires of the most recent push, for tombstone/clamp inspection.
    private(set) var lastPushedAccountWires: [AccountWire] = []
    private(set) var lastPushedTransactionWires: [TransactionWire] = []
    /// S-06: when set, pull() pages — at most this many rows (across both kinds, stamp order) per call.
    private var pageSize: Int?
    /// S-05: transaction ids to REJECT (ownership-style: not stored, id echoed in `rejected`).
    private var rejectedTransactionIds: Set<String> = []
    private var unidentifiedRejections = false
    /// S-05: when true, the next push's transactions all FAIL (not stored, count in `failed`), once.
    private var failTransactionWritesOnce = false
    private var nextAcknowledgement: (SyncPushResponse.Outcome, SyncPushResponse.Outcome)?

    func overrideNextAcknowledgement(accounts: SyncPushResponse.Outcome, transactions: SyncPushResponse.Outcome) {
        nextAcknowledgement = (accounts, transactions)
    }

    func lastPushCounts() -> (accounts: Int, transactions: Int) { lastPush }
    func setPageSize(_ n: Int?) { pageSize = n }
    func setRejectedTransactionIds(_ ids: Set<String>) { rejectedTransactionIds = ids }
    func setUnidentifiedRejections(_ enabled: Bool) { unidentifiedRejections = enabled }
    func setFailTransactionWritesOnce() { failTransactionWritesOnce = true }
    func removeAccount(id: String) { accounts.removeValue(forKey: id) }

    /// Seed server-side rows directly (bypassing a push), e.g. an orphan transaction for S-07.
    func seed(accounts seededAccounts: [AccountWire] = [], transactions seededTransactions: [TransactionWire] = []) {
        for wire in seededAccounts { accounts[wire.id] = (wire, nextStamp()) }
        for wire in seededTransactions { transactions[wire.id] = (wire, nextStamp()) }
    }

    private func nextStamp() -> Date {
        tick += 1
        return base.addingTimeInterval(Double(tick))
    }

    func push(deviceId: String, accounts incoming: [AccountWire], transactions incomingTx: [TransactionWire], idempotencyKey: String) async throws -> SyncPushResponse {
        lastPushedAccountWires = incoming
        lastPushedTransactionWires = incomingTx
        pushCalls.append((incoming.count, incomingTx.count, idempotencyKey))
        for wire in incoming { accounts[wire.id] = (wire, nextStamp()) }

        var txUpserted = 0
        var txRejected: [String] = []
        var txFailed = 0
        if failTransactionWritesOnce {
            failTransactionWritesOnce = false
            txFailed = incomingTx.count   // none stored — a write error hit the whole sub-batch
        } else {
            for wire in incomingTx {
                if rejectedTransactionIds.contains(wire.id) {
                    txRejected.append(unidentifiedRejections ? "" : wire.id)   // reject — not stored
                } else {
                    transactions[wire.id] = (wire, nextStamp())
                    txUpserted += 1
                }
            }
        }
        lastPush = (incoming.count, incomingTx.count)
        if let override = nextAcknowledgement {
            nextAcknowledgement = nil
            return SyncPushResponse(accounts: override.0, transactions: override.1,
                                    serverTime: SyncDate.string(nextStamp()))
        }
        return SyncPushResponse(
            accounts: SyncPushResponse.Outcome(upserted: incoming.count),
            transactions: SyncPushResponse.Outcome(upserted: txUpserted, rejected: txRejected, failed: txFailed),
            serverTime: SyncDate.string(nextStamp()),
            partial: txFailed > 0
        )
    }

    func pull(deviceId: String, since: String?) async throws -> SyncPullResponse {
        pullCalls += 1
        if stuck { return SyncPullResponse(accounts: [], transactions: [], cursor: "same", hasMore: true) }
        let hook = beforeResponse
        beforeResponse = nil
        try await hook?()
        let epoch = Date(timeIntervalSinceReferenceDate: 0)
        let sinceDate = since.flatMap(SyncDate.date) ?? epoch
        // Keyset-order all changed rows (both kinds) by stamp, then page (S-06) when pageSize is set.
        enum Row { case account(AccountWire, Date); case transaction(TransactionWire, Date) }
        var rows: [Row] = accounts.values.filter { $0.stamp > sinceDate }.map { .account($0.wire, $0.stamp) }
        rows += transactions.values.filter { $0.stamp > sinceDate }.map { .transaction($0.wire, $0.stamp) }
        rows.sort { a, b in
            let sa: Date, sb: Date
            switch a { case .account(_, let s), .transaction(_, let s): sa = s }
            switch b { case .account(_, let s), .transaction(_, let s): sb = s }
            return sa < sb
        }
        let hasMore: Bool
        if let pageSize, rows.count > pageSize {
            rows = Array(rows.prefix(pageSize))
            hasMore = true
        } else {
            hasMore = false
        }
        var accountHits: [(wire: AccountWire, stamp: Date)] = []
        var transactionHits: [(wire: TransactionWire, stamp: Date)] = []
        for row in rows {
            switch row {
            case .account(let w, let s): accountHits.append((w, s))
            case .transaction(let w, let s): transactionHits.append((w, s))
            }
        }
        let maxStamp = (accountHits.map(\.stamp) + transactionHits.map(\.stamp)).max()
        let cursor = maxStamp.map(SyncDate.string) ?? (since ?? SyncDate.string(epoch))
        // Mirror the server's BEFORE-UPDATE trigger: every returned row carries a server-assigned
        // `updatedAt` = the stamp when this device's push stored it, so the client's B3 version-compare
        // has a monotonic version token to resolve conflicts against (never the device clock).
        return SyncPullResponse(
            accounts: accountHits.map { Self.stamped($0.wire, SyncDate.string($0.stamp)) },
            transactions: transactionHits.map { Self.stamped($0.wire, SyncDate.string($0.stamp)) },
            cursor: cursor,
            hasMore: hasMore
        )
    }

    /// Return a copy of `wire` with its `updatedAt` set (the wire's fields are `let`, so round-trip
    /// through JSON to inject the server-assigned version — exactly what a real pull response carries).
    private static func stamped<T: Codable>(_ wire: T, _ updatedAt: String) -> T {
        guard var dict = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(wire))) as? [String: Any]
        else { return wire }
        dict["updatedAt"] = updatedAt
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let decoded = try? JSONDecoder().decode(T.self, from: data) else { return wire }
        return decoded
    }
}
