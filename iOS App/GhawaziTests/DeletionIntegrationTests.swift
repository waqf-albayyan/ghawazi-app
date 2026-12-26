import Foundation
import SwiftData
import XCTest

@testable import Ghawazi

@MainActor
final class DeletionIntegrationTests: XCTestCase {
    func testDELETE_ServerCancellationAndFailurePreserveDataUntilRetryAcrossReopen() async throws {
        let disk = try install()
        let app = try Device(disk)
        disk.server.response = .cancel
        do {
            try await app.delete()
            XCTFail("Transport cancellation must stop erasure")
        } catch is CancellationError {}
        XCTAssertEqual(disk.server.calls, ["cancelSync", "server"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.recovery.path))
        try app.checkIntact()

        disk.server.response = .unavailable
        do {
            try await app.delete()
            XCTFail("The server has not confirmed deletion")
        } catch AccountDeletionError.server(status: 503) {}
        XCTAssertEqual(disk.server.calls, ["cancelSync", "server", "cancelSync", "server"])
        let retry = try Device(disk)
        try retry.checkIntact()

        disk.server.response = .success
        disk.server.calls.removeAll()
        try await retry.delete()
        XCTAssertEqual(disk.server.calls, ["cancelSync", "server"] + localSteps)
        try retry.checkErased()
        try Device(disk).checkErased()
    }

    func testDELETE_MissingClientRefusesSignedInWipe() async throws {
        let disk = try install()
        do {
            try await Device(disk).delete(configured: false)
            XCTFail("A signed-in account requires a deletion client")
        } catch AccountDeletionError.serverUnavailable {}
        XCTAssertEqual(disk.server.calls, ["cancelSync"])
        try Device(disk).checkIntact()
    }

    func testDELETE_PartialWipeSignsOutAndRetriesLocallyAfterReopen() async throws {
        for failure in [Failure.transactions, .accounts] {
            let disk = try install()
            let app = try Device(disk)
            do {
                try await app.delete(failing: failure)
                XCTFail("A failed repository must surface partialLocalWipe")
            } catch AccountDeletionError.partialLocalWipe {}
            XCTAssertEqual(disk.server.calls, ["cancelSync", "server"] + localSteps)
            XCTAssertTrue(FileManager.default.fileExists(atPath: disk.recovery.path))
            try app.checkErased(except: failure)
            let retry = try Device(disk)
            try retry.checkErased(except: failure)
            disk.server.calls.removeAll()
            try await retry.delete()
            XCTAssertEqual(disk.server.calls, ["cancelSync"] + localSteps)
            XCTAssertFalse(FileManager.default.fileExists(atPath: disk.recovery.path))
            try Device(disk).checkErased()
        }
    }

    private let localSteps = ["transactions", "accounts", "ingestion", "receipts", "device", "ai", "notifications", "reset"]

    private func install() throws -> Disk {
        let suite = "DeletionIntegration." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock {
            for name in [suite, suite + ".privacy"] {
                UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            }
            try FileManager.default.removeItem(at: root)
        }
        let disk = Disk(suite: suite, root: root)
        disk.tokens.save(
            AuthSession(
                userId: disk.user.uuidString, accessToken: UUID().uuidString, refreshToken: UUID().uuidString,
                expiresAt: Date().addingTimeInterval(3600)))
        let device = try Device(disk)
        try device.seed()
        try device.checkIntact()
        return disk
    }

    private enum Failure: Error { case transactions, accounts }

    @MainActor
    private final class Server: AccountDeletionClient {
        enum Response { case cancel, unavailable, success }
        var response = Response.success
        var calls: [String] = []

        func deleteAccount() async throws {
            calls.append("server")
            switch response {
            case .cancel: throw CancellationError()
            case .unavailable: throw AccountDeletionError.server(status: 503)
            case .success: return
            }
        }
    }

    // Only backing stores and the scripted endpoint survive a simulated relaunch.
    @MainActor
    private struct Disk {
        let suite: String
        let root: URL
        let server = Server()
        var recovery: URL { root.appendingPathComponent("erase.pending") }
        let tokens = InMemoryTokenStore()
        let cache = InMemoryEntitlementCacheStore(tier: .premium)
        let pins = InMemoryPINStore(DuressPINRecord(realSalt: Data([1]), realHash: Data([2])))
        let user = UUID()
        let account = Account(name: "Fixture", type: .debit, currency: .omr)
        let category = UUID()
        let rowID = UUID()
        var syncFiles: [URL] { SyncFileLocations.allFileNames.map { root.appendingPathComponent($0) } }
        var aiFile: URL { root.appendingPathComponent("ai.json") }
        var receipt: URL { root.appendingPathComponent("receipt") }
    }

    @MainActor
    private struct Device {
        let disk: Disk
        let container: ModelContainer
        let defaults: UserDefaults
        let auth: AuthService
        let consent: ConsentLedger
        let egress: DataEgressLedger
        let hidden: HiddenAccountStore
        let locks: CategoryPrivacyLockStore
        let feedback: ParseFeedbackService
        let pin: DuressPINService

        init(_ disk: Disk) throws {
            self.disk = disk
            let schema = Schema([TransactionDTO.self, AccountDTO.self])
            let config = ModelConfiguration(url: disk.root.appendingPathComponent("ledger.store"), cloudKitDatabase: .none)
            container = try ModelContainer(for: schema, configurations: config)
            defaults = try XCTUnwrap(UserDefaults(suiteName: disk.suite))
            auth = AuthService(tokenStore: disk.tokens)
            consent = ConsentLedger(defaults: defaults)
            // A separate suite ensures wiping the main domain cannot mask a missed privacy clear.
            let privacy = try XCTUnwrap(UserDefaults(suiteName: disk.suite + ".privacy"))
            egress = DataEgressLedger(defaults: privacy)
            hidden = HiddenAccountStore(defaults: privacy)
            locks = CategoryPrivacyLockStore(defaults: privacy)
            feedback = ParseFeedbackService(telemetry: Telemetry(defaults: privacy), defaults: privacy)
            pin = DuressPINService(store: disk.pins, attempts: InMemoryPINAttemptStore())
        }

        func seed() throws {
            let row = Transaction(
                id: disk.rowID, accountId: disk.account.id, amount: Money(amountMinor: 3125, currency: .omr), direction: .debit,
                date: Date())
            let context = ModelContext(container)
            context.insert(AccountDTO(account: disk.account))
            context.insert(TransactionDTO(transaction: row))
            try context.save()
            consent.grant(.ai)
            consent.grant(.cloudSync)
            egress.record(.cloudSync)
            hidden.setHidden(true, accountId: disk.account.id)
            locks.setLocked(true, categoryId: disk.category)
            feedback.report(row)
            for url in disk.syncFiles + [disk.aiFile, disk.receipt] {
                try Data("fixture".utf8).write(to: url)
            }
        }

        func delete(configured: Bool = true, failing: Failure? = nil) async throws {
            let server = disk.server
            let identity = auth.currentUserId
            try await AccountDeletionService(
                authService: auth, deletionClient: configured ? server : nil,
                cancelSync: { server.calls.append("cancelSync") },
                deleteTransactions: {
                    server.calls.append("transactions")
                    if failing == .transactions { throw Failure.transactions }
                    // TransactionStore.deleteAll also writes the process-wide mutation sidecar.
                    let context = ModelContext(container)
                    try context.delete(model: TransactionDTO.self)
                    try context.save()
                },
                deleteAccounts: {
                    server.calls.append("accounts")
                    if failing == .accounts { throw Failure.accounts }
                    try await AccountStore(modelContainer: container).deleteAll()
                },
                clearIngestion: { server.calls.append("ingestion") },
                clearReceipts: {
                    server.calls.append("receipts")
                    if FileManager.default.fileExists(atPath: disk.receipt.path) {
                        do { try FileManager.default.removeItem(at: disk.receipt) } catch { XCTFail("Receipt wipe failed") }
                    }
                },
                wipeDevice: {
                    server.calls.append("device")
                    defaults.removePersistentDomain(forName: disk.suite)
                    LocalDataWiper.purgeSyncFiles(in: disk.root)
                },
                egressLedger: egress,
                purgeAI: {
                    server.calls.append("ai")
                    AIResultCache.purgeAll(fileURL: disk.aiFile)
                },
                hiddenAccounts: hidden, categoryLocks: locks, parseFeedback: feedback, duressPIN: pin,
                clearNotifications: { server.calls.append("notifications") },
                resetEntitlement: {
                    server.calls.append("reset")
                    XCTAssertEqual(auth.currentUserId, identity, "Sign out last")
                    disk.cache.clear()
                },
                recoveryURL: disk.recovery
            ).deleteAccount()
        }

        func checkIntact() throws {
            XCTAssertEqual(auth.currentUserId, disk.user.uuidString)
            XCTAssertEqual(disk.cache.loadTier(), .premium)
            try checkStores(rows: [disk.rowID], accounts: [disk.account.id], hasPrivateData: true)
        }

        func checkErased(except failure: Failure? = nil) throws {
            XCTAssertTrue(auth.isLocalOnly)
            XCTAssertNil(disk.tokens.load())
            XCTAssertNil(disk.cache.load())
            try checkStores(
                rows: failure == .transactions ? [disk.rowID] : [], accounts: failure == .accounts ? [disk.account.id] : [],
                hasPrivateData: false)
        }

        func checkStores(rows: [UUID], accounts: [UUID], hasPrivateData: Bool) throws {
            let context = ModelContext(container)
            XCTAssertEqual(try context.fetch(FetchDescriptor<TransactionDTO>()).map(\.id), rows)
            XCTAssertEqual(try context.fetch(FetchDescriptor<AccountDTO>()).map(\.id), accounts)
            let fresh = EntitlementCoordinator(cache: disk.cache, storeKitEntitlements: { [] }, clock: nil)
            XCTAssertEqual(fresh.tier, hasPrivateData ? .premium : .free)
            XCTAssertEqual(consent.isGranted(.ai), hasPrivateData)
            XCTAssertEqual(consent.isGranted(.cloudSync), hasPrivateData)
            XCTAssertEqual(!egress.isEmpty, hasPrivateData)
            XCTAssertEqual(hidden.isHidden(disk.account.id), hasPrivateData)
            XCTAssertEqual(locks.isLocked(disk.category), hasPrivateData)
            XCTAssertEqual(!feedback.reportedIds().isEmpty, hasPrivateData)
            XCTAssertEqual(pin.isPINSet, hasPrivateData)
            for url in disk.syncFiles + [disk.aiFile, disk.receipt] {
                XCTAssertEqual(FileManager.default.fileExists(atPath: url.path), hasPrivateData, url.lastPathComponent)
            }
        }
    }
}
