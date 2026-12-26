// On-device persistence for goals (mirrors CustomTemplateStore): round-trip, entries, auto-fund, reload.
import XCTest
@testable import Ghawazi

@MainActor
final class GoalStoreTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let suite = "test.goals.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    func testUpsertAndReloadPersists() {
        let defaults = makeDefaults()
        let store = GoalStore(defaults: defaults)
        let goal = Goal(name: "Trip", targetMinor: 100_000)
        store.upsert(goal)
        XCTAssertEqual(store.goals.count, 1)

        // A fresh store over the same defaults sees the persisted goal.
        let reloaded = GoalStore(defaults: defaults)
        XCTAssertEqual(reloaded.goals.first?.name, "Trip")
        XCTAssertEqual(GoalStore.load(defaults: defaults).first?.targetMinor, 100_000)
    }

    func testUpsertReplacesSameId() {
        let store = GoalStore(defaults: makeDefaults())
        var goal = Goal(name: "Old", targetMinor: 10_000)
        store.upsert(goal)
        goal.name = "New"
        store.upsert(goal)
        XCTAssertEqual(store.goals.count, 1)
        XCTAssertEqual(store.goals.first?.name, "New")
    }

    func testAddEntryUpdatesProgress() {
        let store = GoalStore(defaults: makeDefaults())
        let goal = Goal(name: "Save", targetMinor: 100_000)
        store.upsert(goal)
        let updated = store.addEntry(GoalEntry(amountMinor: 40_000), to: goal.id)
        XCTAssertEqual(updated?.savedMinor, 40_000)
        XCTAssertEqual(store.goals.first?.savedMinor, 40_000)
    }

    func testConfirmAutoFundRecordsEntryAndStampsLastFunded() {
        let store = GoalStore(defaults: makeDefaults())
        var goal = Goal(name: "AF", targetMinor: 100_000)
        goal.autoFund = GoalAutoFundRule(amountMinor: 10_000, cadence: .monthly)
        store.upsert(goal)

        let now = Date()
        store.confirmAutoFund(goalId: goal.id, now: now)
        let after = store.goals.first!
        XCTAssertEqual(after.savedMinor, 10_000)
        XCTAssertTrue(after.entries.first?.isAutoFund ?? false)
        XCTAssertEqual(after.autoFund?.lastFundedAt, now)

        // Now not due in the same month.
        XCTAssertFalse(GoalEngine().isAutoFundDue(for: after.autoFund!, now: now))
    }

    func testMarkMilestoneCelebratedMonotonic() {
        let store = GoalStore(defaults: makeDefaults())
        let goal = Goal(name: "M", targetMinor: 100_000)
        store.upsert(goal)
        store.markMilestoneCelebrated(goalId: goal.id, milestone: 50)
        XCTAssertEqual(store.goals.first?.lastCelebratedMilestone, 50)
        // A lower milestone never lowers it.
        store.markMilestoneCelebrated(goalId: goal.id, milestone: 25)
        XCTAssertEqual(store.goals.first?.lastCelebratedMilestone, 50)
    }

    func testRemoveAndArchive() {
        let store = GoalStore(defaults: makeDefaults())
        let goal = Goal(name: "X", targetMinor: 1_000)
        store.upsert(goal)
        store.setArchived(goal, archived: true)
        XCTAssertTrue(store.goals.first?.isArchived ?? false)
        store.remove(goal)
        XCTAssertTrue(store.goals.isEmpty)
    }

    func testCorruptDataLoadsEmpty() {
        let defaults = makeDefaults()
        defaults.set(Data("not json".utf8), forKey: GoalStore.storageKey)
        XCTAssertTrue(GoalStore.load(defaults: defaults).isEmpty)
    }
}
