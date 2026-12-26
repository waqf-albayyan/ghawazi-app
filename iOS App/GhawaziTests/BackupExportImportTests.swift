// Verifies v0.8.5 portable file export/import: an exported file re-imports cleanly into a fresh
// install, and the bundle uses the cross-platform wire shape that the server's `backup-export` emits.
import XCTest
import SwiftData
@testable import Ghawazi

@MainActor
final class BackupExportImportTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    private func service(_ tx: TransactionStore, _ acc: AccountStore) -> BackupService {
        // Export/import don't use the iCloud destination; a throwaway temp destination satisfies init.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("unused-\(UUID().uuidString).json")
        let defaults = UserDefaults(suiteName: "backup-export.\(UUID().uuidString)")!
        let registry = try! DurabilityDomainRegistry(
            transactions: tx,
            accounts: acc,
            islamicFinance: IslamicFinanceStore(defaults: defaults),
            nisabSettings: NisabSettingsStore(defaults: defaults),
            goals: GoalStore(defaults: defaults),
            recurringItems: RecurringStore(defaults: defaults),
            liabilities: LiabilityStore(defaults: defaults),
            sharing: SharingStore(defaults: defaults),
            recurringEnvelopes: RecurringEnvelopeStore(defaults: defaults),
            manualAssets: ManualAssetStore(defaults: defaults),
            budgets: BudgetStore(defaults: defaults),
            salary: SalaryStore(defaults: defaults)
        )
        return BackupService(
            transactions: tx,
            accounts: acc,
            destination: FileBackupDestination(url: url),
            durabilityRegistry: registry
        )
    }

    private func sampleAccounts() -> [Account] {
        [
            Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr),
            Account(name: "Visa", bankName: "Bank Nizwa", type: .credit, currency: .omr),
            Account(name: "Old", bankName: "Dhofar", type: .savings, currency: .omr, isArchived: true),
        ]
    }

    private func sampleTransactions(accountId: UUID) -> [Transaction] {
        [
            Transaction(
                accountId: accountId, amount: Money(amountMinor: 1_250, currency: .omr), direction: .debit,
                date: Date(timeIntervalSinceReferenceDate: 1_000), merchantName: "Carrefour",
                confidence: Confidence(level: .high, score: 0.95),
                rawMessage: "Bank Muscat: debited OMR 1.250", createdAt: Date(timeIntervalSinceReferenceDate: 10)
            ),
            Transaction(
                accountId: accountId, amount: Money(amountMinor: 42_000, currency: .omr), direction: .credit,
                date: Date(timeIntervalSinceReferenceDate: 2_000), merchantName: "شركة الوفاء",
                confidence: Confidence(level: .low, score: 0.4), createdAt: Date(timeIntervalSinceReferenceDate: 20)
            ),
        ]
    }

    private func seed(_ tx: TransactionStore, _ acc: AccountStore) async throws -> ([Account], [Transaction]) {
        let accounts = sampleAccounts()
        for account in accounts { try await acc.insert(account) }
        let transactions = sampleTransactions(accountId: accounts[0].id)
        for transaction in transactions { try await tx.insert(transaction) }
        return (accounts, transactions)
    }

    // MARK: - Done-when: an export file re-imports cleanly into a fresh install

    func testExportFileReimportsIntoFreshInstall() async throws {
        let (tx1, acc1) = try makeStores()
        _ = try await seed(tx1, acc1)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghawazi-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("ghawazi-export.json")

        try await service(tx1, acc1).export(to: fileURL)

        // Fresh install: new empty stores.
        let (tx2, acc2) = try makeStores()
        let acc2Empty = try await acc2.fetchAll(includeArchived: true)
        XCTAssertTrue(acc2Empty.isEmpty)
        try await service(tx2, acc2).importFile(at: fileURL)

        let acc2All = try await acc2.fetchAll(includeArchived: true)
        let acc1All = try await acc1.fetchAll(includeArchived: true)
        XCTAssertEqual(
            Set(acc2All),
            Set(acc1All)
        )
        // Transactions match on synced fields (raw message is never exported — compare without it).
        let expected = try await tx1.fetchAll().map { stripRaw($0) }
        let restored = try await tx2.fetchAll()
        XCTAssertEqual(Set(restored), Set(expected))
    }

    func testExportDataRoundTripsThroughImportData() async throws {
        let (tx1, acc1) = try makeStores()
        let (accounts, transactions) = try await seed(tx1, acc1)

        let data = try await service(tx1, acc1).exportData()
        let archive = try DurabilityArchiveCoder.decode(data)
        XCTAssertEqual(archive.formatVersion, 2)
        XCTAssertEqual(archive.purpose, .completePortableArchive)
        XCTAssertEqual(archive.sections.map(\.id), DurabilityDomainID.allCases)

        let (tx2, acc2) = try makeStores()
        let bundle = try await service(tx2, acc2).importData(data)

        XCTAssertEqual(bundle.accounts.count, accounts.count)
        let acc2All = try await acc2.fetchAll(includeArchived: true)
        XCTAssertEqual(acc2All.count, accounts.count)
        let restored = try await tx2.fetch(id: transactions[0].id)
        XCTAssertEqual(restored?.amount.amountMinor, 1_250)
        // The OMR 3-decimal scale survives the wire round-trip.
        XCTAssertEqual(restored?.amount.currency.minorUnitScale, 3)
    }

    // MARK: - Raw message is never exported

    func testExportOmitsRawMessage() async throws {
        let (tx1, acc1) = try makeStores()
        _ = try await seed(tx1, acc1)

        let data = try await service(tx1, acc1).exportData()
        let archive = try DurabilityArchiveCoder.decode(data)
        let transactionSection = try XCTUnwrap(archive.sections.first { $0.id == .transactions })
        let exportedTransactions = try DurabilityPayloadCoder.decode(
            [Transaction].self,
            from: transactionSection.payload
        ).value
        XCTAssertTrue(
            exportedTransactions.allSatisfy { $0.rawMessage == nil },
            "portable export must not carry raw source text"
        )

        let (tx2, acc2) = try makeStores()
        try await service(tx2, acc2).importData(data)
        let imported = try await tx2.fetchAll()
        XCTAssertTrue(imported.allSatisfy { $0.rawMessage == nil })
    }

    // MARK: - Cross-platform shape (what the server's backup-export emits)

    func testImportsLegacyV1ServerShapedBundleThroughCompatibilityPath() async throws {
        let accountId = UUID()
        let transactionId = UUID()
        let serverJSON = """
        {
          "formatVersion": 1,
          "exportedAt": "2026-06-19T00:00:00Z",
          "accounts": [
            {"id":"\(accountId.uuidString)","name":"Main","bankName":null,"type":"debit",
             "currencyCode":"OMR","currencyScale":3,"isArchived":false}
          ],
          "transactions": [
            {"id":"\(transactionId.uuidString)","accountId":"\(accountId.uuidString)","amountMinor":1250,
             "currencyCode":"OMR","direction":"debit","occurredAt":"2026-01-01T00:00:00Z",
             "merchantName":"Lulu","categoryId":null,"confidenceLevel":"high","confidenceScore":0.9,
             "note":null,"createdAt":"2026-01-02T00:00:00Z"}
          ]
        }
        """
        let (tx, acc) = try makeStores()
        try await service(tx, acc).importData(Data(serverJSON.utf8))

        let account = try await acc.fetch(id: accountId)
        XCTAssertEqual(account?.name, "Main")
        XCTAssertEqual(account?.currency.minorUnitScale, 3)
        let transaction = try await tx.fetch(id: transactionId)
        XCTAssertEqual(transaction?.amount.amountMinor, 1_250)
        XCTAssertEqual(transaction?.merchantName, "Lulu")
    }

    func testExportBundleUsesCrossPlatformKeys() throws {
        let bundle = ExportBundle(
            accounts: [AccountWire(sampleAccounts()[0])],
            transactions: [TransactionWire(sampleTransactions(accountId: UUID())[0])],
            exportedAt: "2026-06-19T00:00:00Z"
        )
        let data = try ExportCoder.encode(bundle)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["formatVersion"] as? Int, 1)
        XCTAssertEqual(object["exportedAt"] as? String, "2026-06-19T00:00:00Z")
        XCTAssertNotNil(object["accounts"])
        XCTAssertNotNil(object["transactions"])
        // Round-trips through the coder.
        XCTAssertEqual(try ExportCoder.decode(data), bundle)
    }

    // MARK: - Coder guards

    func testDecodeRejectsNewerFormatVersion() throws {
        let future = ExportBundle.currentFormatVersion + 1
        let data = try ExportCoder.encode(ExportBundle(accounts: [], transactions: [], exportedAt: "now", formatVersion: future))
        XCTAssertThrowsError(try ExportCoder.decode(data)) { error in
            XCTAssertEqual(error as? BackupError, .unsupportedFormatVersion(future))
        }
    }

    func testDecodeGarbageThrowsDecodeFailed() {
        XCTAssertThrowsError(try ExportCoder.decode(Data("not a bundle".utf8))) { error in
            XCTAssertEqual(error as? BackupError, .decodeFailed)
        }
    }

    func testImportMissingFileThrows() async throws {
        let (tx, acc) = try makeStores()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString).json")
        do {
            _ = try await service(tx, acc).importFile(at: missing)
            XCTFail("Expected BackupError.noBackupFound")
        } catch BackupError.noBackupFound {
            // expected
        }
    }

    // MARK: - Helpers

    private func stripRaw(_ t: Transaction) -> Transaction {
        var copy = t
        copy.rawMessage = nil
        return copy
    }
}

extension BackupExportImportTests {
    func testScopedShareOmitsCanariesAndPreservesBothMoneyValues() async throws {
        let account = Account(name: "CANARY", type: .debit, currency: .omr, maskedReference: "CANARY")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let original = Money(amountMinor: 810, currency: Currency(code: "USD"))
        let purchase = Transaction(accountId: account.id, amount: Money(amountMinor: 3125, currency: .omr),
                                   originalAmount: original, direction: .debit, date: date,
                                   merchantName: "CANARY", note: "CANARY", rawMessage: "CANARY", tags: ["CANARY"])
        let credit = Transaction(accountId: account.id, amount: purchase.amount, direction: .credit, date: date)
        let later = Transaction(accountId: account.id, amount: purchase.amount, direction: .debit,
                                date: date.addingTimeInterval(86_400))
        let other = Account(name: "CANARY-other", type: .debit, currency: .omr)
        let unrelated = Transaction(accountId: other.id, amount: purchase.amount, direction: .debit, date: date)
        let exporter = LocalDataExportService(accounts: { [account, other] }, transactions: { [purchase, credit, later, unrelated] })
        let bytes = try await exporter.scopedShare(start: date, end: date, expenses: true, incomes: false, accountID: account.id)
        let archive = try DurabilityArchiveCoder.decode(bytes)
        XCTAssertEqual(archive.purpose, .scopedTransactionExport)
        XCTAssertEqual(archive.sections.map(\.id), [.accounts, .transactions])
        for section in archive.sections {
            XCTAssertFalse(String(decoding: section.payload, as: UTF8.self).contains("CANARY"))
        }
        let rows = try DurabilityPayloadCoder.decode([Transaction].self, from: archive.sections[1].payload).value
        XCTAssertEqual(rows.map(\.id), [purchase.id])
        XCTAssertEqual(rows.first?.originalAmount, original)
        XCTAssertEqual(rows.first?.amount.amountMinor, 3125)
        let csv = CSVBackupBundle.encode(BackupSnapshot(accounts: [account], transactions: [purchase]))
        XCTAssertEqual(try CSVBackupBundle.decode(csv).transactions.first?.originalAmount, original)
        do {
            _ = try await exporter.scopedShare(start: later.date, end: later.date, expenses: false, incomes: true)
            XCTFail("Empty range was offered")
        } catch BackupError.noBackupFound {}
    }

    func testReviewedProtectedAndPlaintextPlansRejectStaleRevision() async throws {
        let (source, accounts) = try makeStores()
        _ = try await seed(source, accounts)
        let bytes = try await service(source, accounts).exportData()
        let (tx, acc) = try makeStores()
        let receiver = service(tx, acc)
        let plain = try await receiver.reviewRestore(bytes)
        let password = "Synthetic test 124!"
        let protected = try EncryptedExportCoder.encrypt(bytes, password: password)
        let plan = try await receiver.reviewRestore(protected, password: password)
        XCTAssertEqual(plain.domains, plan.domains)
        XCTAssertEqual(plan.domains.count, DurabilityDomainID.allCases.count)
        let local = sampleAccounts()[0]
        try await acc.insert(local)
        do {
            try await receiver.applyReviewed(plan)
            XCTFail("Stale revision was accepted")
        } catch DurabilityArchiveError.restoreVerificationFailed {}
        let remaining = try await acc.fetchAll(includeArchived: true)
        XCTAssertEqual(remaining, [local])
    }

    func testBoundedReaderChecksActualLengthAndFinalEnvelope() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = Data(repeating: 65, count: 65_537)
        try bytes.write(to: url)
        XCTAssertEqual(try ImportSizeGuard.readBackup(url, limit: bytes.count), bytes)
        XCTAssertThrowsError(try ImportSizeGuard.readBackup(url, limit: bytes.count - 1))
        let (tx, accounts) = try makeStores()
        _ = try await seed(tx, accounts)
        let receiver = service(tx, accounts)
        var large = try await receiver.exportData()
        large.append(Data(repeating: 32, count: 20 * 1024 * 1024 - large.count))
        let password = "Synthetic test 124!"
        let protected = try EncryptedExportCoder.verifiedExport(large, password: password)
        XCTAssertGreaterThan(protected.count, ImportSizeGuard.maxFileBytes)
        XCTAssertEqual(try EncryptedExportCoder.decrypt(protected, password: password), large)
        let plan = try await receiver.reviewRestore(protected, password: password)
        XCTAssertEqual(plan.domains.count, 12)
    }
}

extension BackupExportImportTests {
    func testReviewedRowsKeepDifferentChoicesInOneDomain() async throws {
        let (source, accounts) = try makeStores()
        let (originalAccounts, original) = try await seed(source, accounts)
        let archive = try await service(source, accounts).exportData()
        let (tx, acc) = try makeStores()
        for account in originalAccounts { try await acc.insert(account) }
        var edited = original
        edited[0].note = "Local change to undo"
        edited[1].note = "Local change to preserve"
        try await tx.insert(edited)
        let receiver = service(tx, acc)
        let plan = try await receiver.reviewRestore(archive)
        XCTAssertEqual(Set(plan.rowConflicts.map(\.id)), Set(original.map(\.id)))
        try await receiver.applyReviewed(plan, selectedRows: [.transactions: [original[0].id]])
        let first = try await tx.fetch(id: original[0].id)
        let second = try await tx.fetch(id: original[1].id)
        XCTAssertEqual(first?.note, original[0].note)
        XCTAssertEqual(second?.note, edited[1].note)
    }
}
