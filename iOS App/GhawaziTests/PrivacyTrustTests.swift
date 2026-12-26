// Tasks 102/104/106/107/101 + 105 — pure on-device privacy/trust logic. Each store uses an isolated
// UserDefaults suite so tests don't touch the standard domain or each other.
import XCTest
@testable import Ghawazi

final class PrivacyTrustTests: XCTestCase {

    private func suite(_ name: String = #function) -> UserDefaults {
        let d = UserDefaults(suiteName: "test.\(name)")!
        d.removePersistentDomain(forName: "test.\(name)")
        return d
    }

    private func tx(
        account: UUID = UUID(),
        category: UUID? = nil,
        minor: Int64 = 10_000,
        direction: TransactionDirection = .debit,
        excluded: Bool = false
    ) -> Transaction {
        Transaction(
            accountId: account,
            amount: Money(amountMinor: minor, currency: .omr),
            direction: direction,
            date: Date(),
            categoryId: category,
            excludedFromReports: excluded
        )
    }

    // MARK: - 102 exclude-from-reports filter

    func testReportablePrivacyFilterDropsExcluded() {
        let kept = tx(minor: 5_000)
        let dropped = tx(minor: 9_000, excluded: true)
        let result = ReportingPrivacyFilter.reportable([kept, dropped])
        XCTAssertEqual(result.map(\.id), [kept.id])
    }

    func testReportablePrivacyFilterCanIncludeExcluded() {
        let a = tx(excluded: true)
        let b = tx()
        let result = ReportingPrivacyFilter.reportable([a, b], includeExcluded: true)
        XCTAssertEqual(Set(result.map(\.id)), Set([a.id, b.id]))
    }

    // MARK: - 104 hidden accounts filter

    func testReportablePrivacyFilterDropsHiddenAccounts() {
        let secret = UUID()
        let onHidden = tx(account: secret)
        let onVisible = tx()
        let result = ReportingPrivacyFilter.reportable([onHidden, onVisible], hiddenAccountIds: [secret])
        XCTAssertEqual(result.map(\.id), [onVisible.id])
    }

    func testHiddenAccountStorePersistsAndFiltersAccounts() {
        let d = suite()
        let store = HiddenAccountStore(defaults: d)
        let a = Account(name: "Salary", type: .debit, currency: .omr)
        let b = Account(name: "Secret", type: .savings, currency: .omr)
        store.setHidden(true, accountId: b.id)
        XCTAssertTrue(store.isHidden(b.id))
        XCTAssertFalse(store.isHidden(a.id))
        XCTAssertEqual(store.visibleAccounts([a, b]).map(\.id), [a.id])
        // Persisted across instances.
        XCTAssertEqual(HiddenAccountStore.persistedHiddenIds(defaults: d), [b.id])
        store.toggle(b.id)
        XCTAssertFalse(store.isHidden(b.id))
    }

    // MARK: - 106 per-category privacy lock

    func testCategoryLockStorePersistsMembership() {
        let d = suite()
        let store = CategoryPrivacyLockStore(defaults: d)
        let health = UUID()
        XCTAssertFalse(store.hasAnyLock)
        store.setLocked(true, categoryId: health)
        XCTAssertTrue(store.isLocked(health))
        XCTAssertTrue(store.hasAnyLock)
        XCTAssertTrue(store.isLocked(transactionCategoryId: health))
        XCTAssertFalse(store.isLocked(transactionCategoryId: nil))   // uncategorized never locked
        XCTAssertEqual(CategoryPrivacyLockStore.persistedLockedIds(defaults: d), [health])
    }

    // MARK: - 101 report-a-wrong-parse

    func testReportWrongParseIsIdempotentAndRecordsOneCorrection() {
        let d = suite()
        let telemetry = Telemetry(defaults: d)
        telemetry.setEnabled(true)
        let feedback = ParseFeedbackService(telemetry: telemetry, defaults: d)
        let t = tx(minor: 3_000)

        XCTAssertFalse(feedback.isReported(t.id))
        XCTAssertTrue(feedback.report(t))     // first report counts
        XCTAssertTrue(feedback.isReported(t.id))
        XCTAssertFalse(feedback.report(t))    // second is a no-op (idempotent)

        // Exactly one correction recorded, bucketed by the parse's confidence (default .high).
        XCTAssertEqual(telemetry.snapshot().correctedHigh, 1)
    }

    func testUnreportClearsMarker() {
        let d = suite()
        let feedback = ParseFeedbackService(telemetry: Telemetry(defaults: d), defaults: d)
        let t = tx()
        feedback.report(t)
        feedback.unreport(t.id)
        XCTAssertFalse(feedback.isReported(t.id))
    }

    // MARK: - 107 what-leaves-my-phone ledger

    func testEgressLedgerRecordsNewestFirstAndIsBounded() {
        let d = suite()
        let ledger = DataEgressLedger(defaults: d)
        XCTAssertTrue(ledger.isEmpty)
        let old = Date(timeIntervalSince1970: 1_000)
        let recent = Date(timeIntervalSince1970: 2_000)
        ledger.record(.mapsLookup, detail: "merchant", date: old)
        ledger.record(.cloudAIMessage, detail: "1 message", date: recent)

        let events = ledger.events()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?.kind, .cloudAIMessage)   // newest first
        XCTAssertEqual(ledger.recordedKinds(), [.mapsLookup, .cloudAIMessage])
        XCTAssertEqual(DataEgressLedger.persistedEvents(defaults: d).first?.kind, .cloudAIMessage)
    }

    func testEgressLedgerClear() {
        let d = suite()
        let ledger = DataEgressLedger(defaults: d)
        ledger.record(.trainingShare)
        ledger.clear()
        XCTAssertTrue(ledger.isEmpty)
    }

    // MARK: - 105 full local export

    func testFullExportContainsAccountsTransactionsAndLedger() async throws {
        let account = Account(name: "Main", bankName: "Bank Muscat", type: .debit, currency: .omr)
        let t = Transaction(accountId: account.id,
                            amount: Money(amountMinor: 12_345, currency: .omr),
                            direction: .debit, date: Date(),
                            merchantName: "Lulu", rawMessage: "purchase OMR 12.345 at Lulu")
        let ledger = DataEgressLedger(defaults: suite())
        ledger.record(.cloudAIMessage, detail: "1 message", destination: "Ghawazi AI server")

        let service = LocalDataExportService(
            accounts: { [account] },
            transactions: { [t] },
            egressEvents: { ledger.events() }
        )
        let data = try await service.exportData()
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertTrue(text.hasPrefix(LocalDataExportService.marker))
        XCTAssertTrue(text.contains("### accounts.csv"))
        XCTAssertTrue(text.contains("### transactions.csv"))
        XCTAssertTrue(text.contains("### privacy-ledger.csv"))
        XCTAssertTrue(text.contains("Lulu"))
        XCTAssertTrue(text.contains("12345"))                // amount in minor units
        XCTAssertTrue(text.contains("cloudAIMessage"))       // ledger row
        // The full export is the device-local artifact, so it DOES carry raw message text.
        XCTAssertTrue(text.contains("purchase OMR 12.345 at Lulu"))
    }

    func testFullExportEncryptsRoundTrips() async throws {
        let account = Account(name: "Main", type: .debit, currency: .omr)
        let service = LocalDataExportService(
            accounts: { [account] },
            transactions: { [] },
            egressEvents: { [] }
        )
        let encrypted = try await service.exportEncryptedData(password: "correct horse")
        // Encrypted bytes are an envelope, not readable plaintext.
        let asText = String(decoding: encrypted, as: UTF8.self)
        XCTAssertFalse(asText.hasPrefix(LocalDataExportService.marker))
        // Decryptable with the same password back to the marker'd plaintext.
        let plaintext = try EncryptedExportCoder.decrypt(encrypted, password: "correct horse")
        XCTAssertTrue(String(decoding: plaintext, as: UTF8.self).hasPrefix(LocalDataExportService.marker))
        // Wrong password fails.
        XCTAssertThrowsError(try EncryptedExportCoder.decrypt(encrypted, password: "wrong pass"))
    }
}
