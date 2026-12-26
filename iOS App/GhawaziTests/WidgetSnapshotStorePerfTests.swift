// PE-085 — the widget snapshot store must hoist its JSON coders + resolved App-Group container URL to
// process-stable `static`s instead of re-allocating them on every read/write (the widget extension's
// timeline provider reads this on every refresh). These tests pin that the cached URL is stable and that
// the store still round-trips after the hoist (behavior-preserving optimization).
import XCTest
@testable import Ghawazi

final class WidgetSnapshotStorePerfTests: XCTestCase {

    /// PE-085: `fileURL` is now a process-stable `static let` (resolved once), so repeated reads return the
    /// identical URL rather than re-resolving the App-Group / Application-Support container each access.
    func testFileURLIsStableAcrossAccesses() {
        let first = WidgetSnapshotStore.fileURL
        let second = WidgetSnapshotStore.fileURL
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.lastPathComponent, "widget-snapshot.json")
    }

    /// PE-085: hoisting the shared `JSONEncoder`/`JSONDecoder` must not change encode/decode behavior —
    /// a write followed by a read still yields the same snapshot.
    func testRoundTripWithHoistedCoders() {
        let snap = WidgetSnapshot(
            balance: [WidgetMoney(amountMinor: 123_450, currencyCode: "OMR", scale: 3)],
            todaySpend: [WidgetMoney(amountMinor: 2_000, currencyCode: "OMR", scale: 3)],
            todayCount: 3, scopeLabel: "PE-085",
            isBalanceHidden: true, tierRaw: "premium",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))

        WidgetSnapshotStore.write(snap)
        let read = WidgetSnapshotStore.read()

        XCTAssertEqual(read?.balance, snap.balance)
        XCTAssertEqual(read?.todaySpend, snap.todaySpend)
        XCTAssertEqual(read?.todayCount, 3)
        XCTAssertEqual(read?.scopeLabel, "PE-085")
        XCTAssertEqual(read?.isBalanceHidden, true)
        XCTAssertEqual(read?.tierRaw, "premium")
    }

    /// PE-085: repeated writes/reads (the hot path the extension hits) stay consistent with the shared
    /// coders — the last write wins and decodes cleanly every time.
    func testRepeatedWritesStayConsistent() {
        for i in 0..<5 {
            let snap = WidgetSnapshot(
                balance: [WidgetMoney(amountMinor: Int64(i) * 1_000, currencyCode: "OMR", scale: 3)],
                todaySpend: [], todayCount: i, scopeLabel: "iter-\(i)",
                isBalanceHidden: false, tierRaw: "free", updatedAt: Date())
            WidgetSnapshotStore.write(snap)
            let read = WidgetSnapshotStore.read()
            XCTAssertEqual(read?.todayCount, i)
            XCTAssertEqual(read?.scopeLabel, "iter-\(i)")
        }
    }
}
