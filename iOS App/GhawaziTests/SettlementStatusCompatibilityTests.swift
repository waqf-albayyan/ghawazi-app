// Synthetic compatibility guards: unsupported settlement states must never become posted money.
import XCTest
import SwiftData
@testable import Ghawazi

final class SettlementStatusCompatibilityTests: XCTestCase {
    private let accountID = UUID(uuidString: "10000000-0000-0000-0000-000000000010")!
    private let transactionID = UUID(uuidString: "20000000-0000-0000-0000-000000000010")!
    private let timestamp = "2026-06-01T00:00:00.000Z"

    func testWirePreservesKnownStatusesAndLegacyDefaultsButRejectsExplicitUnknown() throws {
        XCTAssertEqual(try wire(status: nil).toTransaction()?.status, .posted)
        XCTAssertEqual(try wire(status: "").toTransaction()?.status, .posted)
        for status in TransactionStatus.allCases {
            XCTAssertEqual(try wire(status: status.rawValue).toTransaction()?.status, status)
        }
        for unsupported in ["future-status", "pending", " "] {
            XCTAssertNil(try wire(status: unsupported).toTransaction())
        }
    }

    func testUnknownPullStatusHoldsCursorAndRetriesAfterCompatibleRowArrives() async throws {
        let (transactions, accounts) = try stores()
        let client = CompatibilitySyncClient(account: AccountWire(account()), transaction: try wire(status: "future-status"))
        let state = InMemorySyncStateStore()
        let service = SyncService(
            transactions: transactions, accounts: accounts, client: client, store: state,
            deviceId: "synthetic-status-client", egressLedger: nil,
            isCloudSyncEntitled: { true }, recoverableDeletions: nil
        )
        let deferred = try await service.pull()
        XCTAssertEqual(deferred.deferredRows, 1)
        XCTAssertTrue(deferred.cursorHeld)
        let firstState = await state.load()
        XCTAssertNil(firstState.cursor)
        let firstRows = try await transactions.fetchAll()
        XCTAssertTrue(firstRows.isEmpty)

        await client.replaceTransaction(try wire(status: "posted"))
        let retried = try await service.pull()
        XCTAssertEqual(retried.deferredRows, 0)
        XCTAssertFalse(retried.cursorHeld)
        let secondState = await state.load()
        XCTAssertEqual(secondState.cursor, "synthetic-next-cursor")
        let secondRows = try await transactions.fetchAll()
        XCTAssertEqual(secondRows.map(\.id), [transactionID])
        let requestedCursors = await client.requestedCursors()
        XCTAssertEqual(requestedCursors.count, 2)
        XCTAssertNil(requestedCursors[0])
        XCTAssertNil(requestedCursors[1], "The deferred page must be requested again from the old cursor")
    }

    func testFullCSVRejectsWholeBundleWhenAnyExplicitStatusIsUnknown() throws {
        // A known first row must not be returned as a misleading partial successful restore.
        XCTAssertThrowsError(try CSVBackupBundle.decode(legacyCSV(statuses: ["posted", "future-status"]))) {
            XCTAssertEqual($0 as? BackupError, .unsupportedTransactionStatus)
        }
    }

    func testFullCSVPreservesKnownStatusesAndMissingOrEmptyLegacyDefaults() throws {
        let known = try CSVBackupBundle.decode(legacyCSV(statuses: TransactionStatus.allCases.map(\.rawValue)))
        XCTAssertEqual(known.transactions.map(\.status), TransactionStatus.allCases)
        let empty = try CSVBackupBundle.decode(legacyCSV(statuses: [""]))
        XCTAssertEqual(empty.transactions.first?.status, .posted)
        let missing = try CSVBackupBundle.decode(legacyCSV(statuses: ["ignored"], includeStatusColumn: false))
        XCTAssertEqual(missing.transactions.first?.status, .posted)
    }

    func testLegacyJSONExportRejectsUnknownStatusRatherThanDroppingRow() throws {
        let bundle = ExportBundle(
            accounts: [AccountWire(account())],
            transactions: [try wire(status: "posted"), try wire(status: "future-status")],
            exportedAt: timestamp
        )
        let data = try ExportCoder.encode(bundle)
        XCTAssertThrowsError(try ExportCoder.decode(data)) {
            XCTAssertEqual($0 as? BackupError, .unsupportedTransactionStatus)
        }
    }

    func testDirectBundleApplyRejectsUnknownStatusBeforeAnyStoreWrite() async throws {
        let (transactions, accounts) = try stores()
        let service = BackupService(
            transactions: transactions, accounts: accounts,
            destination: FileBackupDestination(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        )
        let bundle = ExportBundle(
            accounts: [AccountWire(account())], transactions: [try wire(status: "future-status")], exportedAt: timestamp
        )
        do {
            try await service.apply(bundle)
            XCTFail("Direct application must reject an unsupported explicit status")
        } catch { XCTAssertEqual(error as? BackupError, .unsupportedTransactionStatus) }
        let savedAccounts = try await accounts.fetchAll(includeArchived: true)
        let savedTransactions = try await transactions.fetchAll()
        XCTAssertTrue(savedAccounts.isEmpty)
        XCTAssertTrue(savedTransactions.isEmpty)
    }

    private func account() -> Account {
        Account(id: accountID, name: "Synthetic status account", type: .cash, currency: .omr)
    }

    private func wire(status: String?) throws -> TransactionWire {
        let transaction = Transaction(
            id: transactionID, accountId: accountID, amount: Money(amountMinor: 1250, currency: .omr),
            direction: .debit, date: Date(timeIntervalSinceReferenceDate: 1000),
            merchantName: "Synthetic merchant", createdAt: Date(timeIntervalSinceReferenceDate: 1000)
        )
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(TransactionWire(transaction))) as? [String: Any])
        if let status { object["status"] = status } else { object.removeValue(forKey: "status") }
        return try JSONDecoder().decode(TransactionWire.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func stores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    private func legacyCSV(statuses: [String], includeStatusColumn: Bool = true) -> Data {
        var header = ["id", "accountId", "amountMinor", "currencyCode", "currencyScale", "direction", "occurredAt",
                      "merchantName", "categoryId", "confidenceLevel", "confidenceScore", "status", "note", "createdAt", "rawMessage"]
        if !includeStatusColumn { header.remove(at: 11) }
        let rows = statuses.map { status -> String in
            var fields = [UUID().uuidString, accountID.uuidString, "1250", "OMR", "3", "debit", timestamp,
                          "Synthetic merchant", "", "high", "1", status, "", timestamp, ""]
            if !includeStatusColumn { fields.remove(at: 11) }
            return fields.joined(separator: ",")
        }
        let text = CSVBackupBundle.legacyMarkerV1 + "\n### transactions.csv\n" + header.joined(separator: ",")
            + "\n" + rows.joined(separator: "\n") + "\n"
        return Data(text.utf8)
    }
}

private actor CompatibilitySyncClient: SyncClient {
    private let account: AccountWire
    private var transaction: TransactionWire
    private var cursors: [String?] = []

    init(account: AccountWire, transaction: TransactionWire) {
        self.account = account
        self.transaction = transaction
    }
    func replaceTransaction(_ wire: TransactionWire) { transaction = wire }
    func requestedCursors() -> [String?] { cursors }
    func pull(deviceId: String, since: String?) async throws -> SyncPullResponse {
        cursors.append(since)
        return SyncPullResponse(accounts: [account], transactions: [transaction], cursor: "synthetic-next-cursor", hasMore: false)
    }
    func push(deviceId: String, accounts: [AccountWire], transactions: [TransactionWire], idempotencyKey: String) async throws -> SyncPushResponse {
        throw CompatibilityClientError.unexpectedPush
    }
}

private enum CompatibilityClientError: Error { case unexpectedPush }
