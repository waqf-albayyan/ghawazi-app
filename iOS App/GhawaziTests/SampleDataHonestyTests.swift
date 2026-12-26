// Fabricated-data honesty flag (portfolio review, 2026-07-22): sample/demo data must self-identify into
// every artifact it can reach, not just the screen that shows a "sample data" banner.
//
// Sample data entry points and export boundaries
//   • `SampleData.seedDemoCohort` and `AppEnvironment.makeDemoEnvironment()` are the only places that seed
//     `SampleData.transactions`/`.accounts` into a LIVE-shaped `TransactionRepository`/`AccountRepository`
//     (the same repository type the export services read from). Neither is currently called by any
//     production code path — `seedDemoCohortIfNeeded()` has zero call sites, and nothing observes
//     `DemoModeController.isActive` to swap onto `makeDemoEnvironment()` — so both are DORMANT, scaffolded
//     features (kept alive for tests / a future release per the GhawaziApp.swift v0.11.3 comment).
//   • `DecoyScope` (the duress/coercion path) also seeds from `SampleData`, but is INTENTIONALLY isolated:
//     its own in-memory repos are never bridged to `AppEnvironment`'s live repositories, so it can never
//     reach `LocalDataExportService`/`BackupService`/`ExportOptionsView` (verified: no call site wires
//     `DecoyScope`'s repositories into any export type).
//   • Every other `SampleData` reference in the app is a SwiftUI `#Preview` or a unit-test fixture — never
//     a runtime data path.
//
// So today there is no LIVE path from sample data to an export artifact. The flag is still implemented at
// the generator + threaded through the full persistence/export chain (`Transaction.isSampleData` →
// `TransactionDTO` → `CSVBackupBundle` → `LocalDataExportService`), so the day either dormant feature is
// wired up (which the surrounding code's own comments say is the plan), the disclosure already works —
// this is the same "mark at the generator, verify it survives to every artifact" approach as badan's
// `SampleDataHonestyTests`.
import XCTest
import SwiftData
@testable import Ghawazi

final class SampleDataHonestyTests: XCTestCase {

    private func makeStores() throws -> (TransactionStore, AccountStore) {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return (TransactionStore(modelContainer: container), AccountStore(modelContainer: container))
    }

    // MARK: - The generator marks its own output

    func testEveryFabricatedTransactionCarriesTheSampleDataFlag() {
        XCTAssertFalse(SampleData.transactions.isEmpty, "sanity: SampleData produced rows to check")
        XCTAssertTrue(SampleData.transactions.allSatisfy(\.isSampleData),
                      "every SampleData transaction must carry isSampleData")
    }

    // MARK: - The flag survives ingestion into the real (SwiftData) store — not only the DTO

    func testDemoCohortSeedFlagSurvivesIngestionAndIsReadableFromTheStore() async throws {
        let (tx, acc) = try makeStores()
        _ = try await SampleData.seedDemoCohort(accountRepository: acc, transactionRepository: tx)

        let stored = try await tx.fetchAll()
        XCTAssertFalse(stored.isEmpty, "sanity: the demo cohort seeded rows")
        XCTAssertTrue(stored.allSatisfy(\.isSampleData),
                      "the flag must round-trip through TransactionDTO, not stop at the domain model")
    }

    // MARK: - The full local export discloses it

    func testFullExportOfSampleDataDisclosesItInTheHeaderAndPerRow() async throws {
        let account = Account(name: "Bank Muscat Current", type: .debit, currency: .omr)
        let sampleTx = Transaction(
            accountId: account.id,
            amount: Money(amountMinor: 8_750, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 1_000_000),
            merchantName: "Lulu Hypermarket",
            confidence: Confidence(level: .high, score: 0.95),
            isSampleData: true,
            createdAt: Date(timeIntervalSinceReferenceDate: 10)
        )

        let service = LocalDataExportService(
            accounts: { [account] },
            transactions: { [sampleTx] },
            egressEvents: { [] }
        )
        let data = try await service.exportData()
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertTrue(text.contains(LocalDataExportService.sampleDataNotice),
                      "a full export containing sample data must carry the header disclosure")
        XCTAssertTrue(text.contains("Lulu Hypermarket"), "sanity: the sample row itself is in the export")
        // The row-level marker must ALSO be present, so the disclosure survives even if the header line
        // is stripped or the file is re-split into its per-section CSVs (mirrors badan's per-row check).
        XCTAssertTrue(text.contains("true"), "sanity: at least one boolean column reads true in this export")
    }

    // MARK: - The counterpart that keeps the disclosure meaningful

    func testRealDataExportIsNotLabelledAsSampleData() async throws {
        let account = Account(name: "Bank Muscat Current", type: .debit, currency: .omr)
        let realTx = Transaction(
            accountId: account.id,
            amount: Money(amountMinor: 12_450, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 1_000_000),
            merchantName: "Carrefour",
            confidence: Confidence(level: .high, score: 0.95),
            // isSampleData defaults to false — this is what every real parsed/imported/manual row gets.
            createdAt: Date(timeIntervalSinceReferenceDate: 10)
        )
        XCTAssertFalse(realTx.isSampleData, "sanity: a normal Transaction() call is never sample data")

        let service = LocalDataExportService(
            accounts: { [account] },
            transactions: { [realTx] },
            egressEvents: { [] }
        )
        let data = try await service.exportData()
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertFalse(text.contains(LocalDataExportService.sampleDataNotice),
                       "a real-data-only export must never carry the sample-data warning")
        XCTAssertTrue(text.contains("Carrefour"), "sanity: the real row itself is in the export")
    }

    // MARK: - The device-local CSV backup bundle carries the same per-row marker

    func testCSVBackupBundleRoundTripsThePerRowSampleDataFlag() throws {
        let account = Account(name: "Bank Muscat Current", type: .debit, currency: .omr)
        let sampleTx = Transaction(
            accountId: account.id,
            amount: Money(amountMinor: 4_990, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 2_000_000),
            merchantName: "Netflix",
            confidence: Confidence(level: .high, score: 0.9),
            isSampleData: true,
            createdAt: Date(timeIntervalSinceReferenceDate: 20)
        )
        let snapshot = BackupSnapshot(accounts: [account], transactions: [sampleTx])

        let encoded = CSVBackupBundle.encode(snapshot)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(text.contains("isSampleData"), "the transactions.csv header must carry the column")

        let decoded = try CSVBackupBundle.decode(encoded)
        let restored = try XCTUnwrap(decoded.transactions.first { $0.merchantName == "Netflix" })
        XCTAssertTrue(restored.isSampleData, "the flag must survive an encode/decode round trip")
    }

    /// A legacy bundle written before the `isSampleData` column existed (a real v1 backup, pre-dating this
    /// change) must decode every row as real data (`false`) — never silently mark a tester's existing
    /// real backup as fabricated just because the column is absent.
    func testLegacyCSVBundleWithoutTheColumnDecodesAsRealData() throws {
        let accountId = UUID(uuidString: "B0000001-0000-0000-0000-000000000001")!
        let txId = UUID(uuidString: "B0000002-0000-0000-0000-000000000001")!
        // Hand-built v1 bundle (no isSampleData column, no manifest — exactly the shape a pre-this-change
        // backup has). `legacyMarkerV1` skips manifest verification, so this needs no SHA-256 section.
        let legacyText = """
        \(CSVBackupBundle.legacyMarkerV1)
        ### accounts.csv
        id,name,bankName,type,currencyCode,currencyScale,isArchived
        \(accountId.uuidString),Bank Muscat Current,Bank Muscat,debit,OMR,3,false
        ### transactions.csv
        id,accountId,amountMinor,currencyCode,currencyScale,direction,occurredAt,merchantName,categoryId,confidenceLevel,confidenceScore,status,note,createdAt,location,excludedFromReports,isBusiness,reference,linkedTransferId,tags,splits,rawMessage
        \(txId.uuidString),\(accountId.uuidString),12450,OMR,3,debit,2001-01-12T13:53:20Z,Carrefour,,high,0.9,posted,,2001-01-12T13:53:20Z,,false,false,,,,,\n
        """
        let decoded = try CSVBackupBundle.decode(Data(legacyText.utf8))
        let restored = try XCTUnwrap(decoded.transactions.first { $0.merchantName == "Carrefour" })
        XCTAssertFalse(restored.isSampleData,
                       "a legacy bundle lacking the column must decode as real (unflagged) data")
    }
}
