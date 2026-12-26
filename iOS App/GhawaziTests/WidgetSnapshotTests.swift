// FB1-60 — the offline widget snapshot DTO + store (the data the widget renders from).
import XCTest
@testable import Ghawazi

final class WidgetSnapshotTests: XCTestCase {

    func testWidgetMoneyFormatsByScale() {
        XCTAssertEqual(WidgetMoney(amountMinor: 12_500, currencyCode: "OMR", scale: 3).display(), "OMR 12.500")
        XCTAssertEqual(WidgetMoney(amountMinor: 420, currencyCode: "USD", scale: 2).display(), "USD 4.20")
        XCTAssertEqual(WidgetMoney(amountMinor: 1000, currencyCode: "JPY", scale: 0).display(), "JPY 1000")
        XCTAssertEqual(WidgetMoney(amountMinor: -3_750, currencyCode: "OMR", scale: 3).display(), "OMR -3.750")
        XCTAssertEqual(WidgetMoney(amountMinor: 12_500, currencyCode: "OMR", scale: 3).display(showCode: false), "12.500")
    }

    func testIsPremiumGating() {
        func snap(_ tier: String) -> WidgetSnapshot {
            WidgetSnapshot(balance: [], todaySpend: [], todayCount: 0, scopeLabel: "",
                           isBalanceHidden: false, tierRaw: tier, updatedAt: Date())
        }
        XCTAssertFalse(snap("free").isPremium)
        XCTAssertTrue(snap("premium").isPremium)
        XCTAssertFalse(snap("lifetime").isPremium)
    }

    func testCodableRoundTrip() throws {
        let snap = WidgetSnapshot(
            balance: [WidgetMoney(amountMinor: 100_000, currencyCode: "OMR", scale: 3)],
            todaySpend: [WidgetMoney(amountMinor: 5_000, currencyCode: "OMR", scale: 3)],
            todayCount: 2, scopeLabel: "All accounts", isBalanceHidden: true,
            tierRaw: "premium", updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let data = try JSONEncoder().encode(snap)
        let decoded = try JSONDecoder().decode(WidgetSnapshot.self, from: data)
        XCTAssertEqual(decoded.balance, snap.balance)
        XCTAssertEqual(decoded.todaySpend, snap.todaySpend)
        XCTAssertEqual(decoded.todayCount, 2)
        XCTAssertEqual(decoded.scopeLabel, "All accounts")
        XCTAssertTrue(decoded.isBalanceHidden)
        XCTAssertTrue(decoded.isPremium)
    }

    func testStoreRoundTrip() {
        let snap = WidgetSnapshot(
            balance: [WidgetMoney(amountMinor: 42, currencyCode: "OMR", scale: 3)],
            todaySpend: [], todayCount: 0, scopeLabel: "X",
            isBalanceHidden: false, tierRaw: "free", updatedAt: Date())
        WidgetSnapshotStore.write(snap)
        let read = WidgetSnapshotStore.read()
        XCTAssertEqual(read?.balance, snap.balance)
        XCTAssertEqual(read?.scopeLabel, "X")
    }

    func testPlaceholderIsSafe() {
        XCTAssertTrue(WidgetSnapshot.placeholder.balance.isEmpty)
        XCTAssertFalse(WidgetSnapshot.placeholder.isPremium)
        XCTAssertNil(WidgetSnapshot.placeholder.reportTimeZoneIdentifier)
    }

    // MARK: - J5-11: WidgetMoney.divisor(for:) clamps a corrupt/out-of-range scale

    func testWidgetMoneyClampsOversizedScaleInsteadOfTrapping() {
        // A tampered/corrupt snapshot could carry a scale far outside the pow10 table (0...4). Before
        // J5-11 this drove an unbounded UInt64 multiply that could trap; it must now clamp to the top of
        // the table (4) and format without crashing.
        let huge = WidgetMoney(amountMinor: 12_500, currencyCode: "OMR", scale: 99)
        XCTAssertEqual(huge.scale, 4)
        XCTAssertEqual(huge.display(), "OMR 1.2500")

        let overflowish = WidgetMoney(amountMinor: 1, currencyCode: "OMR", scale: Int.max)
        XCTAssertEqual(overflowish.scale, 4)
        XCTAssertNoThrow(overflowish.display())
    }

    func testWidgetMoneyDecodeClampsOversizedScale() throws {
        let json = """
        {"amountMinor": 12500, "currencyCode": "OMR", "scale": 250}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(WidgetMoney.self, from: json)
        XCTAssertEqual(decoded.scale, 4)
        XCTAssertEqual(decoded.display(), "OMR 1.2500")
    }

    // MARK: - J5-09: reportTimeZoneIdentifier decode-default + tz-pinned day rollover

    func testReportTimeZoneIdentifierDecodesAsNilWhenAbsent() throws {
        // Simulates a snapshot written by a build before this field existed — the key is simply absent.
        let json = """
        {"balance": [], "todaySpend": [], "todayCount": 0, "scopeLabel": "", \
        "isBalanceHidden": false, "tierRaw": "free", "updatedAt": 0}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(WidgetSnapshot.self, from: json)
        XCTAssertNil(decoded.reportTimeZoneIdentifier)
        // And the fallback calendar is Calendar.current's identifier.
        XCTAssertEqual(decoded.reportCalendar.timeZone.identifier, Calendar.current.timeZone.identifier)
    }

    func testReportCalendarPinsToSnapshotZoneWhenPresent() {
        let snap = WidgetSnapshot(
            balance: [], todaySpend: [], todayCount: 0, scopeLabel: "",
            isBalanceHidden: false, tierRaw: "free", updatedAt: Date(),
            reportTimeZoneIdentifier: "Asia/Muscat")
        XCTAssertEqual(snap.reportCalendar.timeZone.identifier, "Asia/Muscat")
    }

    func testReportCalendarFallsBackOnUnrecognizedIdentifier() {
        let snap = WidgetSnapshot(
            balance: [], todaySpend: [], todayCount: 0, scopeLabel: "",
            isBalanceHidden: false, tierRaw: "free", updatedAt: Date(),
            reportTimeZoneIdentifier: "Not/AZone")
        XCTAssertEqual(snap.reportCalendar.timeZone.identifier, Calendar.current.timeZone.identifier)
    }

    /// The core J5-09 regression: a moment that is a NEW calendar day in the device's local zone but
    /// still the SAME calendar day in Asia/Muscat (UTC+4) must NOT be zeroed — the app computed
    /// `todaySpend` against Muscat's day boundary, so the widget must honor that boundary too.
    func testDayAdjustedUsesReportTimeZoneNotDeviceZone() {
        // 2026-01-01 23:30 UTC == 2026-01-02 03:30 Asia/Muscat (UTC+4) — still "today" in Muscat.
        let updatedAt = ISO8601DateFormatter().date(from: "2026-01-01T23:30:00Z")!
        let asOf = ISO8601DateFormatter().date(from: "2026-01-01T23:45:00Z")!
        let snap = WidgetSnapshot(
            balance: [], todaySpend: [WidgetMoney(amountMinor: 5_000, currencyCode: "OMR", scale: 3)],
            todayCount: 2, scopeLabel: "Muscat", isBalanceHidden: false, tierRaw: "free",
            updatedAt: updatedAt, reportTimeZoneIdentifier: "Asia/Muscat")

        let adjusted = snap.dayAdjusted(asOf: asOf)
        XCTAssertEqual(adjusted.todayCount, 2, "same Muscat day — todaySpend must be preserved")
        XCTAssertFalse(adjusted.todaySpend.isEmpty)

        // Once we cross into the NEXT Muscat day, it must zero out.
        let nextMuscatDay = ISO8601DateFormatter().date(from: "2026-01-02T20:00:00Z")! // 2026-01-03 00:00 Muscat
        let rolledOver = snap.dayAdjusted(asOf: nextMuscatDay)
        XCTAssertEqual(rolledOver.todayCount, 0)
        XCTAssertTrue(rolledOver.todaySpend.isEmpty)
        XCTAssertEqual(rolledOver.reportTimeZoneIdentifier, "Asia/Muscat",
                       "the tz identifier itself must survive the zero-out copy")
    }

    func testDayAdjustedFallsBackToCurrentCalendarWhenTimeZoneAbsent() {
        let snap = WidgetSnapshot(
            balance: [], todaySpend: [WidgetMoney(amountMinor: 1_000, currencyCode: "OMR", scale: 3)],
            todayCount: 1, scopeLabel: "", isBalanceHidden: false, tierRaw: "free",
            updatedAt: Date())
        // asOf "now" is the same moment, so regardless of zone this must not roll over.
        let adjusted = snap.dayAdjusted(asOf: snap.updatedAt)
        XCTAssertEqual(adjusted.todayCount, 1)
    }

    // SH-004 / SH-009 / SH-010 — the snapshot is persisted to a file (not an unprotected, backup-captured
    // plist) and that file is excluded from device/iCloud backup so cleartext balances don't ride into a
    // backup. (File-protection class enforcement is device-only and not asserted under the simulator;
    // backup exclusion is honored everywhere.)
    func testSnapshotFileIsExcludedFromBackup() throws {
        let snap = WidgetSnapshot(
            balance: [WidgetMoney(amountMinor: 999_000, currencyCode: "OMR", scale: 3)],
            todaySpend: [], todayCount: 0, scopeLabel: "Backup",
            isBalanceHidden: false, tierRaw: "free", updatedAt: Date())
        WidgetSnapshotStore.write(snap)

        let url = WidgetSnapshotStore.fileURL
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "snapshot must be written as a real file, not a UserDefaults plist")
        let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true,
                       "SH-009: the widget snapshot file must be excluded from backup")
    }
}
