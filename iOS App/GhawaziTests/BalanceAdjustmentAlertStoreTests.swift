// Bank-balance-supersedes-ledger (2026-07-31): persistence for the dismissible untracked-transaction
// warning ring. File-based, mirroring `BalanceHistoryStore`'s own test posture (temp file per test).
import XCTest
@testable import Ghawazi

final class BalanceAdjustmentAlertStoreTests: XCTestCase {

    private func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("balance-adjustment-alerts-\(UUID().uuidString).json")
    }

    private func alert(accountId: UUID = UUID(), deltaMinor: Int64 = -5_000, detectedAt: Date = Date()) -> BalanceAdjustmentAlert {
        BalanceAdjustmentAlert(
            accountId: accountId, deltaMinor: deltaMinor, currencyCode: "OMR",
            newBalanceMinor: 80_000, messageDate: Date(timeIntervalSince1970: 1000), detectedAt: detectedAt
        )
    }

    func testEmptyStoreLoadsEmpty() {
        XCTAssertTrue(BalanceAdjustmentAlertStore.load(fileURL: tempFileURL()).isEmpty)
    }

    func testAppendPersistsAndRoundTrips() {
        let url = tempFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let a = alert()
        BalanceAdjustmentAlertStore.append(a, fileURL: url)
        let loaded = BalanceAdjustmentAlertStore.load(fileURL: url)
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.id, a.id)
        XCTAssertEqual(loaded.first?.deltaMinor, -5_000)
    }

    func testActiveExcludesDismissedAndSortsNewestFirst() {
        let url = tempFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let older = alert(detectedAt: Date(timeIntervalSince1970: 1000))
        let newer = alert(detectedAt: Date(timeIntervalSince1970: 2000))
        BalanceAdjustmentAlertStore.append(older, fileURL: url)
        BalanceAdjustmentAlertStore.append(newer, fileURL: url)
        let active = BalanceAdjustmentAlertStore.active(fileURL: url)
        XCTAssertEqual(active.map(\.id), [newer.id, older.id])

        BalanceAdjustmentAlertStore.dismiss(newer.id, fileURL: url)
        let afterDismiss = BalanceAdjustmentAlertStore.active(fileURL: url)
        XCTAssertEqual(afterDismiss.map(\.id), [older.id])
    }

    func testDismissIsPersistentAcrossReload() {
        let url = tempFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let a = alert()
        BalanceAdjustmentAlertStore.append(a, fileURL: url)
        BalanceAdjustmentAlertStore.dismiss(a.id, fileURL: url)
        // Reload from disk (a fresh "relaunch") — the dismissal must stick, not just live in memory.
        let reloaded = BalanceAdjustmentAlertStore.load(fileURL: url)
        XCTAssertEqual(reloaded.first?.isDismissed, true)
        XCTAssertTrue(BalanceAdjustmentAlertStore.active(fileURL: url).isEmpty)
    }

    func testRingIsBounded() {
        let url = tempFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        for i in 0..<(BalanceAdjustmentAlertStore.maxEntries + 10) {
            BalanceAdjustmentAlertStore.append(alert(detectedAt: Date(timeIntervalSince1970: Double(i))), fileURL: url)
        }
        XCTAssertEqual(BalanceAdjustmentAlertStore.load(fileURL: url).count, BalanceAdjustmentAlertStore.maxEntries)
    }
}
