// S16-New — dashboard layout model + store reconciliation/invariants.
import XCTest
@testable import Ghawazi

final class DashboardLayoutTests: XCTestCase {

    func testDefaultContainsEveryCaseOnce() {
        let layout = DashboardLayout.default
        XCTAssertEqual(Set(layout.tileOrder), Set(HomeTile.allCases))
        XCTAssertEqual(layout.tileOrder.count, HomeTile.allCases.count)
        XCTAssertEqual(Set(layout.tabOrder), Set(NavDestination.allCases))
        XCTAssertEqual(layout.tabOrder.count, NavDestination.allCases.count)
        XCTAssertTrue(layout.disabledTiles.isEmpty)
        XCTAssertTrue(layout.disabledTabs.isEmpty)
    }

    func testNormalizeReappendsMissingAndDropsDuplicates() {
        // A partial/legacy order missing `.insights` and with a duplicate `.balance`.
        var layout = DashboardLayout(tileOrder: [.balance, .balance, .today], disabledTiles: [])
        layout = layout.normalized()
        // dedup, then re-append missing in declaration order (UI-O: whatsLeft/owed/upcoming appended).
        XCTAssertEqual(layout.tileOrder, [.balance, .today, .whatsLeft, .owed, .upcoming, .safeToSpend, .keyMetrics, .insights, .reviewQueue])
    }

    func testSettingsTabCanNeverBeDisabled() {
        let layout = DashboardLayout.default.settingTab(.settings, enabled: false)
        XCTAssertFalse(layout.disabledTabs.contains(.settings))
        XCTAssertTrue(layout.enabledTabs.contains(.settings))
    }

    func testHomeTabStaysAvailable() {
        let layout = DashboardLayout.default.settingTab(.home, enabled: false)
        XCTAssertTrue(layout.enabledTabs.contains(.home))
    }

    func testDisablingAnOptionalTabHidesItButKeepsAtLeastMandatory() {
        let layout = DashboardLayout.default
            .settingTab(.reports, enabled: false)
            .settingTab(.accounts, enabled: false)
            .settingTab(.transactions, enabled: false)
        XCTAssertEqual(layout.enabledTabs, [.home, .settings])
    }

    func testEnabledTilesRespectsOrderMinusDisabled() {
        let layout = DashboardLayout.default.settingTile(.today, enabled: false)
        XCTAssertEqual(layout.enabledTiles, [.whatsLeft, .balance, .owed, .upcoming, .safeToSpend, .keyMetrics, .insights, .reviewQueue])
    }

    func testCodableRoundTrip() throws {
        let layout = DashboardLayout.default
            .settingTile(.insights, enabled: false)
        var moved = layout
        moved.tabOrder = [.settings, .home, .reports, .accounts, .transactions]
        let data = try JSONEncoder().encode(moved.normalized())
        let decoded = try JSONDecoder().decode(DashboardLayout.self, from: data).normalized()
        XCTAssertEqual(decoded, moved.normalized())
    }

    func testStoreLoadFallsBackToDefaultOnCorruptData() {
        let defaults = UserDefaults(suiteName: "test.dash.\(UUID().uuidString)")!
        defaults.set(Data("not json".utf8), forKey: DashboardLayoutStore.storageKey)
        XCTAssertEqual(DashboardLayoutStore.load(defaults: defaults), .default)
    }

    @MainActor
    func testStoreMutatorsPersistAndReload() {
        let defaults = UserDefaults(suiteName: "test.dash.\(UUID().uuidString)")!
        let store = DashboardLayoutStore(defaults: defaults)
        store.setTile(.today, enabled: false)
        XCTAssertTrue(store.layout.disabledTiles.contains(.today))
        // A fresh store reads back the same persisted layout.
        let reloaded = DashboardLayoutStore(defaults: defaults)
        XCTAssertTrue(reloaded.layout.disabledTiles.contains(.today))
        store.reset()
        XCTAssertEqual(store.layout, .default)
    }
}

extension DashboardLayoutTests {
    func testTemporaryDeepLinkLeavesHiddenTabsUnchanged() {
        let layout = DashboardLayout.default.settingTab(.transactions, enabled: false)
            .settingTab(.accounts, enabled: false)
        XCTAssertTrue(layout.tabsForSelection(.transactions).contains(.transactions))
        XCTAssertFalse(layout.tabsForSelection(.transactions).contains(.accounts))
        XCTAssertEqual(layout.tabsForSelection(.home), layout.enabledTabs)
        XCTAssertEqual(layout.tabsForSelection(.accounts).filter { $0 == .accounts }.count, 1)
        XCTAssertEqual(layout.disabledTabs, [.accounts, .transactions])
    }
}
