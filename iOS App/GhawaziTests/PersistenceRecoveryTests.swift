// D-05 / E-09 / E-12 — persistence-recovery flag/detection unit tests.
//
// `PersistenceController.recover(...)` itself operates on the real on-disk default store location and
// isn't easily driven end-to-end in a unit test without touching that shared file, so these tests target
// the two independently-testable pieces this audit wave added:
//   1. `isProtectedDataUnavailable(_:)` — the locked-vs-corrupted classification (pure function of an
//      `Error`, modulo the live `UIApplication.isProtectedDataAvailable` read, which is `true` in the
//      test-runner process — so these tests exercise the error-code path specifically).
//   2. The `launchBlocked` / `protectedDataUnavailableAtLaunch` UserDefaults-backed flags (E-12 / D-05),
//      using an isolated UserDefaults suite so tests never touch `.standard`.
import XCTest
import SwiftData
@testable import Ghawazi

final class PersistenceRecoveryTests: XCTestCase {

    // MARK: - Isolated defaults

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "persistence-recovery-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - D-05 / E-09: protected-data-unavailable classification

    func testFileReadNoPermissionErrorIsClassifiedAsProtectedDataUnavailable() {
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        XCTAssertTrue(PersistenceController.isProtectedDataUnavailable(error),
                      "a wrapped Cocoa file-protection error must be treated as locked, not corrupted")
    }

    func testUnrelatedErrorIsNotClassifiedAsProtectedDataUnavailable() {
        // NOTE: `UIApplication.shared.isProtectedDataAvailable` is `true` in the XCTest host process, so
        // this only reaches (and exercises) the secondary error-code check.
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError)
        XCTAssertFalse(PersistenceController.isProtectedDataUnavailable(error),
                       "an unrelated decode/corruption error must not be misclassified as a locked device")
    }

    // MARK: - E-12: launchBlocked flag

    func testLaunchBlockedFlagRoundTrips() {
        XCTAssertFalse(PersistenceController.isLaunchBlocked(defaults: defaults))
        PersistenceController.markLaunchBlocked(defaults: defaults)
        XCTAssertTrue(PersistenceController.isLaunchBlocked(defaults: defaults))
        PersistenceController.clearLaunchBlocked(defaults: defaults)
        XCTAssertFalse(PersistenceController.isLaunchBlocked(defaults: defaults))
    }

    // MARK: - D-05 / E-09: protectedDataUnavailableAtLaunch flag

    func testProtectedDataUnavailableAtLaunchFlagRoundTrips() {
        XCTAssertFalse(PersistenceController.isProtectedDataUnavailableAtLaunch(defaults: defaults))
        PersistenceController.markProtectedDataUnavailableAtLaunch(defaults: defaults)
        XCTAssertTrue(PersistenceController.isProtectedDataUnavailableAtLaunch(defaults: defaults))
        PersistenceController.clearProtectedDataUnavailableAtLaunch(defaults: defaults)
        XCTAssertFalse(PersistenceController.isProtectedDataUnavailableAtLaunch(defaults: defaults))
    }

    // MARK: - defaultStoreURL

    func testDefaultStoreURLIsStable() {
        // Resolved twice must agree — `LocalDataWiper.purgeQuarantinedStoreCopies` (D-07) relies on this
        // being the SAME URL `PersistenceController.init` itself resolves.
        XCTAssertEqual(PersistenceController.defaultStoreURL, PersistenceController.defaultStoreURL)
    }

    // MARK: - GZ-DATA-LOSS: corruption classifier (the crux — decides wipe vs. preserve)

    /// SQLite corruption codes mean the bytes are dead → wiping is legitimate.
    func testSQLiteCorruptCodesAreClassifiedAsCorruption() {
        for code in [11 /* SQLITE_CORRUPT */, 26 /* SQLITE_NOTADB */] {
            let error = NSError(domain: "NSSQLiteErrorDomain", code: code)
            XCTAssertTrue(PersistenceController.isLikelyCorruption(error),
                          "SQLite code \(code) is genuine corruption")
        }
    }

    func testCorruptFileErrorIsClassifiedAsCorruption() {
        let error = NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError)
        XCTAssertTrue(PersistenceController.isLikelyCorruption(error))
    }

    /// THE fix. An incompatible version hash is "this binary can't open a perfectly good older store" —
    /// exactly the migration case that must PRESERVE data, never wipe it. If this ever flips to `true`,
    /// the "data reset after every update" bug is back.
    func testIncompatibleVersionHashIsNotCorruption() {
        // NSPersistentStoreIncompatibleVersionHashError == 134111 (Core Data).
        let error = NSError(domain: NSCocoaErrorDomain, code: 134111)
        XCTAssertFalse(PersistenceController.isLikelyCorruption(error),
                       "a schema/migration mismatch must NEVER be treated as corruption")
    }

    func testMigrationErrorFamilyIsNotCorruption() {
        // NSMigrationError 134100, MissingSourceModel 134130, MissingMappingModel 134140.
        for code in [134100, 134130, 134140] {
            let error = NSError(domain: NSCocoaErrorDomain, code: code)
            XCTAssertFalse(PersistenceController.isLikelyCorruption(error),
                           "migration error \(code) is not corruption — data is intact")
        }
    }

    func testUnknownErrorIsNotCorruption() {
        // The safe default: anything we can't positively identify as dead bytes is preserved, not wiped.
        let error = NSError(domain: "SomeSwiftDataDomain", code: 999)
        XCTAssertFalse(PersistenceController.isLikelyCorruption(error))
    }

    /// Corruption is often wrapped: SwiftData throws an outer error whose `NSUnderlyingError` is the real
    /// SQLite failure. The classifier must see through the chain, or it would mis-preserve a dead store.
    func testCorruptionIsDetectedThroughTheUnderlyingErrorChain() {
        let sqlite = NSError(domain: "NSSQLiteErrorDomain", code: 11)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 134060,
                              userInfo: [NSUnderlyingErrorKey: sqlite])
        XCTAssertTrue(PersistenceController.isLikelyCorruption(wrapped),
                      "wrapped SQLite corruption must still be recognised")
    }

    // MARK: - GZ-DATA-LOSS: preserved-store flag round-trip

    func testStoreUnopenablePreservedFlagRoundTrips() {
        XCTAssertFalse(PersistenceController.isStoreUnopenablePreserved(defaults: defaults))
        PersistenceController.markStoreUnopenablePreserved(defaults: defaults)
        XCTAssertTrue(PersistenceController.isStoreUnopenablePreserved(defaults: defaults))
        PersistenceController.clearStoreUnopenablePreserved(defaults: defaults)
        XCTAssertFalse(PersistenceController.isStoreUnopenablePreserved(defaults: defaults))
    }

    // MARK: - GZ-DATA-LOSS: normal reopen must never lose data

    /// The baseline the whole fix protects: an on-disk store, closed and reopened with the SAME schema
    /// (the normal path across an app update that didn't change the schema), keeps every row. If SwiftData
    /// ever regressed this, the recovery path would be papering over real loss.
    func testOnDiskStoreSurvivesCloseAndReopen() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gz-persist-\(UUID().uuidString).store")
        defer { for u in PersistenceController.storeFileURLs(for: url) { try? FileManager.default.removeItem(at: u) } }

        let schema = Schema(SchemaV3.models)
        let id = UUID()

        // Session 1: write a transaction, then drop the container.
        do {
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
            let ctx = ModelContext(container)
            ctx.insert(TransactionDTO(
                id: id, accountId: UUID(), amountMinor: 1_250, currencyCode: "OMR",
                directionRaw: "debit", date: Date(), merchantName: "Lulu", categoryId: nil,
                confidenceLevelRaw: "high", confidenceScore: 0.9, note: nil, rawMessage: nil,
                createdAt: Date()
            ))
            try ctx.save()
        }

        // Session 2: reopen at the same URL — the row must still be there.
        let reopened = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
        let ctx = ModelContext(reopened)
        let rows = try ctx.fetch(FetchDescriptor<TransactionDTO>())
        XCTAssertEqual(rows.count, 1, "a plain close/reopen must never drop data")
        XCTAssertEqual(rows.first?.id, id)
        XCTAssertEqual(rows.first?.amountMinor, 1_250)
    }
}

extension PersistenceRecoveryTests {
    func testFileBackedUpgradeAddsDeletionJournalWithoutLosingMovements() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let url = parent.appendingPathComponent("Synthetic.store")
        let account = Account(name: "Synthetic", type: .cash, currency: .omr)
        let row = Transaction(accountId: account.id, amount: Money(amountMinor: 3125, currency: .omr),
                              direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_000))
        try autoreleasepool {
            let container = try ModelContainer(for: Schema(SchemaV3.models), configurations: ModelConfiguration(url: url))
            let context = ModelContext(container)
            context.insert(AccountDTO(account: account))
            context.insert(TransactionDTO(transaction: row))
            try context.save()
        }
        let reopened = try ModelContainer(for: Schema(SchemaV4.models), configurations: ModelConfiguration(url: url))
        let context = ModelContext(reopened)
        XCTAssertEqual(try context.fetch(FetchDescriptor<AccountDTO>()).map(\.id), [account.id])
        XCTAssertEqual(try context.fetch(FetchDescriptor<TransactionDTO>()).map(\.domainModel), [row])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SyncDeletionIntent>()), 0)
    }
}
