// Verifies v0.8.3 iCloud backup/restore: a backup then a restore on a clean install reproduces the
// data set. iCloud itself is abstracted behind `BackupDestination`, so these tests use an in-memory
// destination and a real temp file — no iCloud account or entitlement needed.
import XCTest
import SwiftData
@testable import Ghawazi

@MainActor
final class BackupServiceTests: XCTestCase {

    // MARK: - Fixtures

    /// A fresh in-memory store pair sharing one container — the realistic "one device" shape.
    private func makeStores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    private func makeService(
        transactions: TransactionStore,
        accounts: AccountStore,
        destination: any BackupDestination,
        isEncryptionEnabled: Bool = true,
        keyProvider: (any BackupKeyProviding)? = nil
    ) -> BackupService {
        let defaults = UserDefaults(suiteName: "backup-service.\(UUID().uuidString)")!
        let registry = try! DurabilityDomainRegistry(
            transactions: transactions,
            accounts: accounts,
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
            transactions: transactions,
            accounts: accounts,
            destination: destination,
            isEncryptionEnabled: isEncryptionEnabled,
            keyProvider: keyProvider,
            durabilityRegistry: registry
        )
    }

    private func sampleAccounts() -> [Account] {
        [
            Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr),
            Account(name: "Visa", bankName: "Bank Nizwa", type: .credit, currency: .omr),
            Account(name: "Old Savings", bankName: "Dhofar", type: .savings, currency: .omr, isArchived: true),
        ]
    }

    private func sampleTransactions(accountId: UUID) -> [Transaction] {
        [
            Transaction(
                accountId: accountId,
                amount: Money(amountMinor: 1_250, currency: .omr),   // OMR 1.250 — 3-decimal scale
                direction: .debit,
                date: Date(timeIntervalSinceReferenceDate: 1_000_000),
                merchantName: "Carrefour",
                confidence: Confidence(level: .high, score: 0.95),
                rawMessage: "Bank Muscat: debited OMR 1.250 at LULU",
                createdAt: Date(timeIntervalSinceReferenceDate: 10)
            ),
            Transaction(
                accountId: accountId,
                amount: Money(amountMinor: 42_000, currency: .omr),
                direction: .credit,
                date: Date(timeIntervalSinceReferenceDate: 2_000_000),
                merchantName: "شركة الوفاء",
                confidence: Confidence(level: .low, score: 0.4),
                createdAt: Date(timeIntervalSinceReferenceDate: 20)
            ),
        ]
    }

    // MARK: - Done-when: backup then restore on a clean install reproduces the data set

    func testBackupThenRestoreOnCleanInstallReproducesDataSet() async throws {
        // Device 1: seed and back up.
        let (tx1, acc1) = try makeStores()
        let accounts = sampleAccounts()
        for account in accounts { try await acc1.insert(account) }
        let transactions = sampleTransactions(accountId: accounts[0].id)
        for transaction in transactions { try await tx1.insert(transaction) }

        let destination = InMemoryBackupDestination()   // stands in for the iCloud file
        try await makeService(
            transactions: tx1, accounts: acc1, destination: destination, isEncryptionEnabled: false
        ).backUp()

        // Device 2 (clean install): fresh empty stores, same backup destination.
        let (tx2, acc2) = try makeStores()
        let initialAccounts = try await acc2.fetchAll(includeArchived: true)
        XCTAssertTrue(initialAccounts.isEmpty)
        let initialTransactions = try await tx2.fetchAll()
        XCTAssertTrue(initialTransactions.isEmpty)

        try await makeService(transactions: tx2, accounts: acc2, destination: destination).restore()

        // The restored store reproduces device 1's data set exactly (compare post-DTO on both sides).
        let expectedAccounts = try await acc1.fetchAll(includeArchived: true)
        let expectedTransactions = try await tx1.fetchAll()
        let restoredAccounts = try await acc2.fetchAll(includeArchived: true)
        let restoredTransactions = try await tx2.fetchAll()

        XCTAssertEqual(Set(restoredAccounts), Set(expectedAccounts))
        XCTAssertEqual(Set(restoredTransactions), Set(expectedTransactions))
    }

    func testRestorePreservesOMRScaleAndRawMessage() async throws {
        let (tx1, acc1) = try makeStores()
        let account = sampleAccounts()[0]
        try await acc1.insert(account)
        let tx = sampleTransactions(accountId: account.id)[0]
        try await tx1.insert(tx)

        let destination = InMemoryBackupDestination()
        try await makeService(
            transactions: tx1, accounts: acc1, destination: destination, isEncryptionEnabled: false
        ).backUp()

        let (tx2, acc2) = try makeStores()
        try await makeService(transactions: tx2, accounts: acc2, destination: destination).restore()

        let restored = try await tx2.fetch(id: tx.id)
        XCTAssertEqual(restored?.amount.amountMinor, 1_250)
        XCTAssertEqual(restored?.amount.currency.minorUnitScale, 3)
        XCTAssertEqual(restored?.amount.decimalString, "1.250")
        XCTAssertEqual(restored?.rawMessage, "Bank Muscat: debited OMR 1.250 at LULU")
    }

    // MARK: - Restore safety and explicit v1 compatibility

    func testRestoreIsIdempotent() async throws {
        let (tx1, acc1) = try makeStores()
        let accounts = sampleAccounts()
        for account in accounts { try await acc1.insert(account) }
        let transactions = sampleTransactions(accountId: accounts[0].id)
        for transaction in transactions { try await tx1.insert(transaction) }

        let destination = InMemoryBackupDestination()
        try await makeService(
            transactions: tx1, accounts: acc1, destination: destination, isEncryptionEnabled: false
        ).backUp()

        let (tx2, acc2) = try makeStores()
        let service = makeService(transactions: tx2, accounts: acc2, destination: destination)
        try await service.restore()
        try await service.restore()   // running it twice must not duplicate rows

        let restoredAccounts = try await acc2.fetchAll(includeArchived: true)
        let restoredTransactions = try await tx2.fetchAll()
        XCTAssertEqual(restoredAccounts.count, accounts.count)
        XCTAssertEqual(restoredTransactions.count, transactions.count)
    }

    func testFormatV2RestoreReplacesRowsAbsentFromBackup() async throws {
        // A complete format-v2 recovery archive is an exact snapshot, not the historical v1 upsert.
        let (tx1, acc1) = try makeStores()
        let destination = InMemoryBackupDestination()
        try await makeService(
            transactions: tx1, accounts: acc1, destination: destination, isEncryptionEnabled: false
        ).backUp()

        let (tx2, acc2) = try makeStores()
        let account = sampleAccounts()[0]
        try await acc2.insert(account)
        let local = sampleTransactions(accountId: account.id)[0]
        try await tx2.insert(local)

        try await makeService(transactions: tx2, accounts: acc2, destination: destination).restore()

        let missingLocal = try await tx2.fetch(id: local.id)
        let remainingAccounts = try await acc2.fetchAll(includeArchived: true)
        XCTAssertNil(missingLocal)
        XCTAssertTrue(remainingAccounts.isEmpty)
    }

    func testLegacyV1BackupRemainsReadableOnlyThroughCoreUpsertCompatibilityPath() async throws {
        let destination = InMemoryBackupDestination()
        let incomingAccount = sampleAccounts()[0]
        let incomingTransaction = sampleTransactions(accountId: incomingAccount.id)[0]
        let legacyV1 = BackupSnapshot(
            accounts: [incomingAccount],
            transactions: [incomingTransaction],
            createdAt: Date(timeIntervalSinceReferenceDate: 42)
        )
        try await destination.write(BackupCoder.encode(legacyV1))

        let (transactions, accounts) = try makeStores()
        let retainedAccount = sampleAccounts()[1]
        try await accounts.insert(retainedAccount)

        let restored = try await makeService(
            transactions: transactions,
            accounts: accounts,
            destination: destination
        ).restore()

        XCTAssertEqual(restored, legacyV1)
        let importedAccount = try await accounts.fetch(id: incomingAccount.id)
        let preservedAccount = try await accounts.fetch(id: retainedAccount.id)
        let importedTransaction = try await transactions.fetch(id: incomingTransaction.id)
        XCTAssertNotNil(importedAccount)
        XCTAssertNotNil(preservedAccount, "v1 keeps its historical upsert semantics")
        XCTAssertNotNil(importedTransaction)
    }

    func testBackupWritesFormatV2RecoveryArchiveWithEveryManifestDomain() async throws {
        let (transactions, accounts) = try makeStores()
        let destination = InMemoryBackupDestination()
        try await makeService(
            transactions: transactions,
            accounts: accounts,
            destination: destination,
            isEncryptionEnabled: false
        ).backUp(now: Date(timeIntervalSinceReferenceDate: 99))

        let storedBytes = try await destination.read()
        let bytes = try XCTUnwrap(storedBytes)
        let archive = try DurabilityArchiveCoder.decode(bytes)
        XCTAssertEqual(archive.formatVersion, 2)
        XCTAssertEqual(archive.purpose, .recoverySnapshot)
        XCTAssertEqual(archive.sections.map(\.id), DurabilityDomainID.allCases)
    }

    func testRestoreWithNoBackupThrows() async throws {
        let (tx, acc) = try makeStores()
        let service = makeService(
            transactions: tx,
            accounts: acc,
            destination: InMemoryBackupDestination()
        )
        do {
            _ = try await service.restore()
            XCTFail("Expected BackupError.noBackupFound")
        } catch BackupError.noBackupFound {
            // expected
        }
    }

    // MARK: - Snapshot building

    func testSnapshotIncludesArchivedAccounts() async throws {
        let (tx, acc) = try makeStores()
        let accounts = sampleAccounts()   // one is archived
        for account in accounts { try await acc.insert(account) }

        let snapshot = try await makeService(
            transactions: tx,
            accounts: acc,
            destination: InMemoryBackupDestination()
        )
            .makeSnapshot()

        XCTAssertEqual(snapshot.accounts.count, accounts.count)
        XCTAssertTrue(snapshot.accounts.contains { $0.isArchived })
    }

    // MARK: - Coder

    func testCoderRoundTrips() throws {
        let accounts = sampleAccounts()
        let snapshot = BackupSnapshot(
            accounts: accounts,
            transactions: sampleTransactions(accountId: accounts[0].id),
            createdAt: Date(timeIntervalSinceReferenceDate: 12_345)
        )
        let data = try BackupCoder.encode(snapshot)
        XCTAssertEqual(try BackupCoder.decode(data), snapshot)
    }

    func testCoderIsDeterministic() throws {
        let snapshot = BackupSnapshot(accounts: sampleAccounts(), transactions: [])
        XCTAssertEqual(try BackupCoder.encode(snapshot), try BackupCoder.encode(snapshot))
    }

    func testDecodeRejectsNewerFormatVersion() throws {
        let future = BackupSnapshot.currentFormatVersion + 1
        let data = try BackupCoder.encode(
            BackupSnapshot(accounts: [], transactions: [], formatVersion: future)
        )
        XCTAssertThrowsError(try BackupCoder.decode(data)) { error in
            XCTAssertEqual(error as? BackupError, .unsupportedFormatVersion(future))
        }
    }

    func testDecodeGarbageThrowsDecodeFailed() {
        XCTAssertThrowsError(try BackupCoder.decode(Data("not a backup".utf8))) { error in
            XCTAssertEqual(error as? BackupError, .decodeFailed)
        }
    }

    // MARK: - File destination (the path iCloud/local both use)

    func testFileDestinationRoundTripsBytes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghawazi-backup-test-\(UUID().uuidString)", isDirectory: true)
        let destination = FileBackupDestination(url: dir.appendingPathComponent("backup.json"))
        defer { try? FileManager.default.removeItem(at: dir) }

        let beforeWrite = try await destination.read()
        XCTAssertNil(beforeWrite, "no file yet")

        let payload = Data(#"{"hello":"world"}"#.utf8)
        try await destination.write(payload)
        let readBack = try await destination.read()
        XCTAssertEqual(readBack, payload)
    }

    func testEndToEndBackupRestoreThroughAFile() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghawazi-backup-e2e-\(UUID().uuidString)", isDirectory: true)
        let destination = FileBackupDestination(url: dir.appendingPathComponent("backup.json"))
        defer { try? FileManager.default.removeItem(at: dir) }

        let (tx1, acc1) = try makeStores()
        let accounts = sampleAccounts()
        for account in accounts { try await acc1.insert(account) }
        for transaction in sampleTransactions(accountId: accounts[0].id) { try await tx1.insert(transaction) }
        try await makeService(
            transactions: tx1, accounts: acc1, destination: destination, isEncryptionEnabled: false
        ).backUp()

        let (tx2, acc2) = try makeStores()
        try await makeService(transactions: tx2, accounts: acc2, destination: destination).restore()

        let restoredAccounts = try await acc2.fetchAll(includeArchived: true)
        let expectedAccounts = try await acc1.fetchAll(includeArchived: true)
        XCTAssertEqual(
            Set(restoredAccounts),
            Set(expectedAccounts)
        )
        let restoredTransactions = try await tx2.fetchAll()
        let expectedTransactions = try await tx1.fetchAll()
        XCTAssertEqual(Set(restoredTransactions), Set(expectedTransactions))
    }
}

// MARK: - D-12 / D-03 / D-14 / E-16 (durability audit)

extension BackupServiceTests {

    // MARK: D-12 — backUp() throws when encryption is on but no key provider is wired

    func testBackUpThrowsEncryptionNotConfiguredWithNoKeyProvider() async throws {
        let (tx, acc) = try makeStores()
        let service = makeService(
            transactions: tx, accounts: acc, destination: InMemoryBackupDestination(),
            isEncryptionEnabled: true, keyProvider: nil
        )
        do {
            _ = try await service.backUp()
            XCTFail("Expected BackupError.encryptionNotConfigured")
        } catch BackupError.encryptionNotConfigured {
            // expected
        }
    }

    func testBackUpWritesPlaintextWhenEncryptionExplicitlyDisabled() async throws {
        // Sanity: disabling encryption explicitly must NOT throw (distinct from the missing-provider case).
        let (tx, acc) = try makeStores()
        let service = makeService(
            transactions: tx, accounts: acc, destination: InMemoryBackupDestination(),
            isEncryptionEnabled: false, keyProvider: nil
        )
        _ = try await service.backUp()
    }

    // MARK: E-16 — BackupError is LocalizedError with real, non-empty, bilingual-ready copy

    func testBackupErrorsHaveLocalizedDescriptions() {
        let errors: [BackupError] = [
            .iCloudUnavailable, .unsupportedFormatVersion(2), .noBackupFound, .decodeFailed,
            .emptyPassword, .weakPassword, .wrongPassword, .encryptionFailed, .keychainUnavailable,
            .referentialIntegrity, .importTooLarge, .encryptionNotConfigured
        ]
        for error in errors {
            let description = error.errorDescription
            XCTAssertNotNil(description, "\(error) should have a localized description")
            XCTAssertFalse(description?.isEmpty ?? true)
            // Guard against the pre-E-16 regression: `error.localizedDescription` rendering the raw
            // "The operation couldn't be completed. (Ghawazi.BackupError error N.)" NSError fallback.
            XCTAssertFalse((error as NSError).localizedDescription.contains("BackupError error"))
        }
    }

    // MARK: D-14 — CSV decode reports dropped-row counts

    func testCSVDecodeReportingCountsUnparsableRows() throws {
        let account = sampleAccounts()[0]
        let goodTx = sampleTransactions(accountId: account.id)[0]
        let snapshot = BackupSnapshot(accounts: [account], transactions: [goodTx])
        // Build via the real v2 encoder (correct CSV framing), then strip the manifest and re-mark as the
        // legacy v1 form. A hand-appended corrupt row would otherwise fail the UNRELATED SEC-089 manifest
        // integrity check (this test is specifically about the best-effort per-row `compactMap` drop).
        let v2Text = String(decoding: CSVBackupBundle.encode(snapshot), as: UTF8.self)
        guard let manifestRange = v2Text.range(of: "### manifest.csv\n") else {
            return XCTFail("fixture missing manifest section")
        }
        var text = String(v2Text[..<manifestRange.lowerBound])
            .replacingOccurrences(of: CSVBackupBundle.marker, with: CSVBackupBundle.legacyMarkerV1)
        // Append one UNPARSABLE transaction row (garbage id) right after the transactions header line —
        // `decode` must drop only that row, not fail the whole restore.
        let sectionMarker = "### transactions.csv\n"
        guard let range = text.range(of: sectionMarker) else { return XCTFail("fixture missing transactions section") }
        let headerEnd = text.index(after: text[range.upperBound...].firstIndex(of: "\n") ?? range.upperBound)
        text.insert(contentsOf: "not-a-uuid,garbage,row\n", at: headerEnd)
        let corrupted = Data(text.utf8)

        let (snapshot2, _, transactionsTotal) = try CSVBackupBundle.decodeReporting(corrupted)
        XCTAssertEqual(transactionsTotal, 2, "one good + one unparsable row present in the file")
        XCTAssertEqual(snapshot2.transactions.count, 1, "only the good row parses")
        // `decode` (unchanged) still returns just the snapshot with the row silently dropped.
        XCTAssertEqual(try CSVBackupBundle.decode(corrupted).transactions.count, 1)
    }

    // MARK: D-03 — the full local export marker decodes like any other CSV bundle

    func testFullExportMarkerDecodesAsCSVBundle() throws {
        let account = sampleAccounts()[0]
        let tx = sampleTransactions(accountId: account.id)[0]
        let snapshot = BackupSnapshot(accounts: [account], transactions: [tx])
        var text = String(decoding: CSVBackupBundle.encode(snapshot), as: UTF8.self)
        // Mirror `LocalDataExportService.exportData`: swap ONLY the leading marker line.
        let v2Prefix = CSVBackupBundle.marker + "\n"
        XCTAssertTrue(text.hasPrefix(v2Prefix))
        text = LocalDataExportService.marker + "\n" + String(text.dropFirst(v2Prefix.count))
        // Append an extra, unrelated section (mirrors the privacy-ledger.csv the real export appends) to
        // confirm it's ignored rather than breaking the decode.
        text += "### privacy-ledger.csv\n" + "date,kind,detail,destination\n"
        let fullExportBytes = Data(text.utf8)

        XCTAssertTrue(CSVBackupBundle.isCSVBundle(fullExportBytes))
        let decoded = try CSVBackupBundle.decode(fullExportBytes)
        XCTAssertEqual(decoded.accounts.count, 1)
        XCTAssertEqual(decoded.transactions.count, 1)
    }

    func testImportAnyFileRoundTripsAnEncryptedFullExport() async throws {
        let account = sampleAccounts()[0]
        let tx = sampleTransactions(accountId: account.id)[0]
        let snapshot = BackupSnapshot(accounts: [account], transactions: [tx])
        var text = String(decoding: CSVBackupBundle.encode(snapshot), as: UTF8.self)
        let v2Prefix = CSVBackupBundle.marker + "\n"
        text = LocalDataExportService.marker + "\n" + String(text.dropFirst(v2Prefix.count))
        let plaintext = Data(text.utf8)
        let passphrase = "correct horse battery staple"
        let encrypted = try EncryptedExportCoder.encrypt(plaintext, password: passphrase)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghawazi-fullexport-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("export.ghwx")
        try encrypted.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: dir) }

        let (tx2, acc2) = try makeStores()
        let service = makeService(
            transactions: tx2,
            accounts: acc2,
            destination: InMemoryBackupDestination()
        )
        let result = try await service.importAnyFile(at: fileURL, passphrase: passphrase)
        XCTAssertEqual(result.restoredTransactions, 1)
        XCTAssertEqual(result.totalTransactions, 1)
        let restored = try await tx2.fetch(id: tx.id)
        XCTAssertNotNil(restored)
    }
}

// MARK: - Test double

/// In-memory `BackupDestination` standing in for the iCloud file across "devices" in a test.
private actor InMemoryBackupDestination: BackupDestination {
    private var stored: Data?
    func write(_ data: Data) async throws { stored = data }
    func read() async throws -> Data? { stored }
}
