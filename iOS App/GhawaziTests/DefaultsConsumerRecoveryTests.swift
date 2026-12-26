import XCTest
import Combine
@testable import Ghawazi

private final class RefusingDefaults: UserDefaults {
    var denied: Set<String> = []
    override func set(_ value: Any?, forKey key: String) {
        if !denied.contains(key) { super.set(value, forKey: key) }
    }
    override func removeObject(forKey key: String) {
        if !denied.contains(key) { super.removeObject(forKey: key) }
    }
}

@MainActor
final class DefaultsConsumerRecoveryTests: XCTestCase {
    private func fixture() -> RefusingDefaults {
        let suite = "test.defaults.recovery.\(UUID().uuidString)"
        let defaults = RefusingDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testBrokenLocalValuesBlockExportAndReplacement() throws {
        let d = fixture()
        let empty = fixture()
        let broken = Data("[".utf8)
        let keys = [BudgetStore.storageKey, GoalStore.storageKey, RecurringStore.storageKey,
                    SalaryStore.storageKey, IslamicFinanceStore.metalHoldingsKey,
                    IslamicFinanceStore.metalPricesKey, IslamicFinanceStore.sadaqahKey,
                    IslamicFinanceStore.envelopesKey, IslamicFinanceStore.goldGoalsKey]
        for key in keys { d.set(broken, forKey: key) }
        let budgets = BudgetStore(defaults: d)
        let goals = GoalStore(defaults: d)
        let bills = RecurringStore(defaults: d)
        let salary = SalaryStore(defaults: d)
        let islamic = IslamicFinanceStore(defaults: d)
        XCTAssertThrowsError(try budgets.exportPayload())
        XCTAssertThrowsError(try goals.exportPayload())
        XCTAssertThrowsError(try bills.exportPayload())
        XCTAssertThrowsError(try salary.exportPayload())
        XCTAssertThrowsError(try islamic.exportPayload())
        XCTAssertThrowsError(try budgets.replaceAll(with: BudgetStore(defaults: empty).exportPayload()))
        XCTAssertThrowsError(try goals.replaceAll(with: GoalStore(defaults: empty).exportPayload()))
        XCTAssertThrowsError(try bills.replaceAll(with: RecurringStore(defaults: empty).exportPayload()))
        XCTAssertThrowsError(try salary.replaceAll(with: SalaryStore(defaults: empty).exportPayload()))
        XCTAssertThrowsError(try islamic.replaceAll(with: IslamicFinanceStore(defaults: empty).exportPayload()))
        salary.clear()
        for key in keys { XCTAssertEqual(d.data(forKey: key), broken) }
    }

    func testDeniedGoalWriteNeverPublishesOrReturnsSuccess() throws {
        let d = fixture()
        let store = GoalStore(defaults: d)
        let goal = Goal(name: "Test", targetMinor: 100)
        store.upsert(goal)
        let before = d.data(forKey: GoalStore.storageKey)
        var updates = 0
        let token = store.$goals.dropFirst().sink { _ in updates += 1 }
        defer { token.cancel() }
        d.denied.insert(GoalStore.storageKey)
        XCTAssertNil(store.addEntry(GoalEntry(amountMinor: 1), to: goal.id))
        XCTAssertNil(store.releaseFunds(goalId: goal.id))
        XCTAssertEqual(store.goals, [goal])
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(d.data(forKey: GoalStore.storageKey), before)
        d.denied.removeAll()
        XCTAssertNotNil(store.addEntry(GoalEntry(amountMinor: 1), to: goal.id))
        XCTAssertEqual(GoalStore(defaults: d).goals, store.goals)
    }

    func testStaleBudgetCannotOverwriteNewerInstance() throws {
        let d = fixture()
        let first = BudgetStore(defaults: d)
        let second = BudgetStore(defaults: d)
        let budget = Budget(name: "Test", capMinor: 10)
        first.upsert(budget)
        second.removeAll()
        XCTAssertThrowsError(try second.exportPayload())
        XCTAssertEqual(BudgetStore(defaults: d).budgets, [budget])
        XCTAssertTrue(second.retryLoad())
        XCTAssertEqual(second.budgets, [budget])
    }

    func testLegacyGoalLoadsButUnknownFieldsAndDuplicateIDsBlockWrites() throws {
        let d = fixture()
        let goal = Goal(name: "Test", targetMinor: 10)
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(goal)) as? [String: Any])
        row.removeValue(forKey: "entries")
        d.set(try JSONSerialization.data(withJSONObject: [row]), forKey: GoalStore.storageKey)
        let store = GoalStore(defaults: d)
        XCTAssertEqual(store.goals.first?.id, goal.id)
        let duplicate = try DurabilityPayloadCoder.encode([goal, goal], recordCount: 2)
        XCTAssertThrowsError(try store.replaceAll(with: duplicate))
        row["future"] = true
        let future = try JSONSerialization.data(withJSONObject: [row])
        d.set(future, forKey: GoalStore.storageKey)
        let reopened = GoalStore(defaults: d)
        reopened.removeAll()
        XCTAssertEqual(d.data(forKey: GoalStore.storageKey), future)
        XCTAssertThrowsError(try reopened.exportPayload())
        let payload = try JSONSerialization.data(withJSONObject: ["value": [row], "recordCount": 1])
        XCTAssertThrowsError(try store.validateImport(payload))
    }

    func testDeniedSalaryRemovalAndLossyDecode() throws {
        let d = fixture()
        let salary = SalaryProfile(amountMinor: 50, payday: 1)
        let store = SalaryStore(defaults: d)
        store.save(salary)
        d.denied.insert(SalaryStore.storageKey)
        store.clear()
        XCTAssertEqual(store.profile, salary)
        XCTAssertEqual(SalaryStore(defaults: d).profile, salary)
        d.denied.removeAll()
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(salary)) as? [String: Any])
        row["payday"] = 99
        let corrupt = try JSONSerialization.data(withJSONObject: row)
        d.set(corrupt, forKey: SalaryStore.storageKey)
        let reopened = SalaryStore(defaults: d)
        reopened.clear()
        XCTAssertEqual(d.data(forKey: SalaryStore.storageKey), corrupt)
        XCTAssertThrowsError(try reopened.exportPayload())
    }

    func testDeniedRecurringAdvanceDoesNotTriggerPosting() {
        let d = fixture()
        let item = RecurringItem(name: "Test", amount: Money(amountMinor: 2, currency: .omr),
                                 frequency: .monthly, nextDueDate: Date())
        let store = RecurringStore(defaults: d)
        store.upsert(item)
        d.denied.insert(RecurringStore.storageKey)
        XCTAssertNil(store.markOccurrencePaid(id: item.id))
        XCTAssertTrue(store.rollForwardOverdue(now: item.nextDueDate).isEmpty)
        XCTAssertEqual(store.items, [item])
    }

    func testIslamicDeferredEditKeepsPriorRowsAndDeniedRestoreRollsBack() async throws {
        let d = fixture()
        let first = GoldGoal(name: "First", targetMilligrams: 10)
        let second = GoldGoal(name: "Second", targetMilligrams: 20)
        let source = IslamicFinanceStore(defaults: d)
        source.upsertGoldGoal(first)
        source.startHawl()
        let store = IslamicFinanceStore(defaults: d, deferHeavyLists: true, autoHydrate: false)
        store.upsertGoldGoal(second)
        await store.hydrate()
        XCTAssertEqual(store.goldGoals, [second, first])
        let before = d.data(forKey: IslamicFinanceStore.goldGoalsKey)
        d.denied.insert(IslamicFinanceStore.hawlStartKey)
        let empty = try IslamicFinanceStore(defaults: fixture()).exportPayload()
        XCTAssertThrowsError(try store.replaceAll(with: empty))
        XCTAssertEqual(d.data(forKey: IslamicFinanceStore.goldGoalsKey), before)
        XCTAssertEqual(store.goldGoals, [second, first])
        XCTAssertEqual(try IslamicFinanceStore(defaults: d).exportPayload(), try store.exportPayload())
    }

    func testSettingsDoNotPublishDeniedChanges() {
        let d = fixture()
        d.denied = [SmartFilterStore.storageKey, CategoryAppearanceStore.storageKey, CustomTemplateStore.storageKey,
                    MerchantDirectionOverrideStore.storageKey, FieldMappingPresetStore.storageKey, ConfidenceThresholdStore.storageKey]
        let filters = SmartFilterStore(defaults: d)
        let appearance = CategoryAppearanceStore(defaults: d)
        let templates = CustomTemplateStore(defaults: d)
        let directions = MerchantDirectionOverrideStore(defaults: d)
        let presets = FieldMappingPresetStore(defaults: d)
        let thresholds = ConfidenceThresholdStore(defaults: d)
        let id = UUID()
        filters.save(SmartFilter(name: "Test"))
        appearance.set(CategoryAppearance(colorHex: 1), for: id)
        templates.add(CustomTemplate(name: "Test", amountPattern: "([0-9]+)"))
        directions.set(merchant: "Test", direction: .debit)
        presets.add(FieldMappingPreset(name: "Test", amountPattern: "([0-9]+)"))
        thresholds.set(trustAbove: 0.9, reviewBelow: 0.2)
        XCTAssertTrue(filters.filters.isEmpty)
        XCTAssertNil(appearance.appearance(for: id))
        XCTAssertTrue(templates.templates.isEmpty)
        XCTAssertTrue(directions.overrides.isEmpty)
        XCTAssertTrue(presets.presets.isEmpty)
        XCTAssertEqual(thresholds.thresholds, .default)
        d.denied.removeAll()
        filters.save(SmartFilter(name: "Test"))
        XCTAssertEqual(SmartFilterStore(defaults: d).filters.count, 1)
    }

    func testLandedClearPreservesWrongTypeAndDeniedRemoval() {
        let d = fixture()
        let key = TransactionLandedEventStore.storageKey
        d.set("newer", forKey: key)
        TransactionLandedEventStore(defaults: d).clear()
        XCTAssertEqual(d.string(forKey: key), "newer")
        d.removeObject(forKey: key)
        d.set(true, forKey: TransactionLandedEventStore.enabledKey)
        let event = TransactionLandedEvent(transactionId: UUID(), amountMinor: 1, currencyCode: "OMR",
                                            currencyScale: 3, direction: .debit, confidenceLevel: .high)
        TransactionLandedEventStore.emit(event, defaults: d)
        let store = TransactionLandedEventStore(defaults: d)
        d.denied.insert(key)
        store.clear()
        XCTAssertEqual(store.latest, event)
        XCTAssertEqual(TransactionLandedEventStore.load(defaults: d), [event])
    }

    func testLearningFailureDoesNotClaimRuleOrSeed() {
        let d = fixture()
        let id = UUID()
        let store = LearnedRuleStore(defaults: d)
        store.recordCorrection(merchant: "Test", categoryId: id)
        d.denied.insert(LearnedRuleStore.storageKey)
        XCTAssertNil(store.recordCorrection(merchant: "Test", categoryId: id))
        LearnedRuleStore.seedIfNeeded(categories: SampleData.categories, defaults: d)
        XCTAssertFalse(d.bool(forKey: LearnedRuleStore.seededKey))
        d.denied.removeAll()
        XCTAssertNotNil(store.recordCorrection(merchant: "Test", categoryId: id))
        d.denied.insert(LearnedRuleStore.storageKey)
        store.clearAll()
        XCTAssertEqual(store.rules.count, 1)
    }

    func testProtectedMigrationPreservesSourceOnFailureAndRetriesDeniedCleanup() throws {
        let d = fixture()
        let key = LearnedRuleStore.storageKey
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("rules.json")
        let good = Data(#"{"rules":[],"tallies":[],"threshold":2}"#.utf8)
        let bad = Data("{".utf8)
        d.set(bad, forKey: key)
        XCTAssertThrowsError(try LearnedRuleStore.migrateLegacyIfNeeded(defaults: d, fileURL: url))
        XCTAssertEqual(d.data(forKey: key), bad)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        d.set(good, forKey: key)
        try bad.write(to: url)
        XCTAssertThrowsError(try LearnedRuleStore.migrateLegacyIfNeeded(defaults: d, fileURL: url))
        XCTAssertEqual(d.data(forKey: key), good)
        XCTAssertEqual(try Data(contentsOf: url), bad)
        try FileManager.default.removeItem(at: url)
        d.denied.insert(key)
        XCTAssertThrowsError(try LearnedRuleStore.migrateLegacyIfNeeded(defaults: d, fileURL: url))
        XCTAssertEqual(d.data(forKey: key), good)
        XCTAssertEqual(try Data(contentsOf: url), good)
        d.denied.removeAll()
        try LearnedRuleStore.migrateLegacyIfNeeded(defaults: d, fileURL: url)
        XCTAssertNil(d.object(forKey: key))
        XCTAssertEqual(try Data(contentsOf: url), good)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testLearnerWithMultipleTalliesRetainsCorrectionsButRejectsDuplicateRows() throws {
        let d = fixture()
        let id = UUID()
        let key = LearnedRuleStore.storageKey
        for merchant in ["Test One", "Test Two", "Test Three"] {
            LearnedRuleStore.record(merchant: merchant, categoryId: id, defaults: d)
        }
        let bytes = try XCTUnwrap(d.data(forKey: key))
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var rows = try XCTUnwrap(wire["tallies"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 3)
        rows.append(try XCTUnwrap(rows.first))
        wire["tallies"] = rows
        let duplicate = try JSONSerialization.data(withJSONObject: wire)
        d.set(duplicate, forKey: key)
        XCTAssertNil(LearnedRuleStore.record(merchant: "Test One", categoryId: id, defaults: d))
        XCTAssertEqual(d.data(forKey: key), duplicate)
        d.set(bytes, forKey: key)
        XCTAssertNotNil(LearnedRuleStore.record(merchant: "Test One", categoryId: id, defaults: d))
    }

    func testEncodingFailurePreservesSavedBytesAndReportsOnlyTypedIssue() async {
        let d = fixture()
        let store = GoalStore(defaults: d)
        let goal = Goal(name: "Test", targetMinor: 100)
        XCTAssertTrue(store.upsert(goal))
        let before = d.data(forKey: GoalStore.storageKey)
        let notice = expectation(description: "encoding failure")
        let observer = Foundation.NotificationCenter.default.addObserver(
            forName: .defaultsPersistenceFailed, object: nil, queue: nil
        ) { notification in
            guard let issue = notification.object as? DefaultsJSON.Issue,
                  issue.key == GoalStore.storageKey, issue.failure == .encoding else { return }
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNil(notification.userInfo)
            notice.fulfill()
        }
        defer { Foundation.NotificationCenter.default.removeObserver(observer) }
        let entry = GoalEntry(amountMinor: 5, date: Date(timeIntervalSinceReferenceDate: .infinity))
        XCTAssertNil(store.addEntry(entry, to: goal.id))
        XCTAssertEqual(store.goals, [goal])
        XCTAssertEqual(d.data(forKey: GoalStore.storageKey), before)
        await fulfillment(of: [notice], timeout: 2)
    }

    func testUnsafeGoalSumAndBudgetRelationshipBlockLocalWriteAndImport() throws {
        let d = fixture()
        let unsafe = Goal(name: "Test", targetMinor: 10,
                          entries: [GoalEntry(amountMinor: .max), GoalEntry(amountMinor: 1)])
        let goals = GoalStore(defaults: d)
        XCTAssertFalse(goals.upsert(unsafe))
        let payload = try DurabilityPayloadCoder.encode([unsafe], recordCount: 1)
        XCTAssertThrowsError(try goals.validateImport(payload))
        let bad = Budget(name: "Test", capMinor: 1,
                         rolloverEntries: [BudgetRolloverEntry(budgetID: UUID(), amountMinor: 3)])
        let budgets = BudgetStore(defaults: d)
        XCTAssertFalse(budgets.upsert(bad))
        XCTAssertThrowsError(try budgets.replaceAll(with: DurabilityPayloadCoder.encode([bad], recordCount: 1)))
        XCTAssertNil(d.object(forKey: BudgetStore.storageKey))
        XCTAssertNil(d.object(forKey: GoalStore.storageKey))
    }

    func testFailedReloadKeepsGoodSnapshotAndBlocksFutureWritesUntilRecovery() throws {
        let d = fixture()
        let store = SmartFilterStore(defaults: d)
        let filter = SmartFilter(name: "Test")
        XCTAssertTrue(store.save(filter))
        let before = try XCTUnwrap(d.data(forKey: SmartFilterStore.storageKey))
        d.set(Data("[".utf8), forKey: SmartFilterStore.storageKey)
        XCTAssertFalse(store.retryLoad())
        XCTAssertEqual(store.loadFailure, .damaged)
        XCTAssertEqual(store.filters, [filter])
        d.set(before, forKey: SmartFilterStore.storageKey)
        XCTAssertFalse(store.save(SmartFilter(name: "Another")))
        XCTAssertTrue(store.retryLoad())
        XCTAssertTrue(store.save(SmartFilter(name: "Another")))
        XCTAssertEqual(SmartFilterStore(defaults: d).filters.count, 2)
    }

    func testHawlRejectsBooleanAndDoesNotPublishDeniedStart() throws {
        let d = fixture()
        let key = IslamicFinanceStore.hawlStartKey
        d.set(true, forKey: key)
        let store = IslamicFinanceStore(defaults: d)
        XCTAssertFalse(store.resetHawl())
        XCTAssertThrowsError(try store.exportPayload())
        XCTAssertTrue(d.bool(forKey: key))
        d.removeObject(forKey: key)
        XCTAssertTrue(store.retryLoad())
        d.denied.insert(key)
        XCTAssertFalse(store.startHawl())
        XCTAssertNil(store.hawlStart)
    }

    func testSettingsRejectWrongTypesAndReopenVerifiedValues() {
        let d = fixture()
        let keys = [SmartFilterStore.storageKey, CategoryAppearanceStore.storageKey,
                    MerchantDirectionOverrideStore.storageKey, CustomTemplateStore.storageKey,
                    ConfidenceThresholdStore.storageKey, FieldMappingPresetStore.storageKey]
        for key in keys { d.set("future", forKey: key) }
        let category = UUID()
        let template = CustomTemplate(name: "Test", amountPattern: "([0-9]+)")
        let filter = SmartFilter(name: "Test")
        let preset = FieldMappingPreset(name: "Test", amountPattern: "([0-9]+)")
        let appearance = CategoryAppearance(colorHex: 1)
        func edit(_ expected: Bool) {
            XCTAssertEqual(SmartFilterStore(defaults: d).save(filter), expected)
            XCTAssertEqual(CategoryAppearanceStore(defaults: d).set(appearance, for: category), expected)
            XCTAssertEqual(MerchantDirectionOverrideStore(defaults: d).set(merchant: "Test", direction: .credit), expected)
            XCTAssertEqual(CustomTemplateStore(defaults: d).add(template), expected)
            XCTAssertEqual(ConfidenceThresholdStore(defaults: d).set(trustAbove: 0.9, reviewBelow: 0.1), expected)
            XCTAssertEqual(FieldMappingPresetStore(defaults: d).add(preset), expected)
        }
        edit(false)
        for key in keys {
            XCTAssertEqual(d.string(forKey: key), "future")
            d.removeObject(forKey: key)
        }
        edit(true)
        XCTAssertEqual(SmartFilterStore.load(defaults: d), [filter])
        XCTAssertEqual(CategoryAppearanceStore.load(defaults: d).appearance(for: category), appearance)
        XCTAssertEqual(MerchantDirectionOverrideStore.load(defaults: d).first?.direction, .credit)
        XCTAssertEqual(CustomTemplateStore.load(defaults: d), [template])
        XCTAssertEqual(ConfidenceThresholdStore.load(defaults: d).trustAbove, 0.9)
        XCTAssertEqual(FieldMappingPresetStore.load(defaults: d), [preset])
    }

    func testArchiveReplacementDenialThenRetryAndRelaunch() throws {
        let source = fixture()
        let d = fixture()
        let budgets = BudgetStore(defaults: source)
        let salary = SalaryStore(defaults: source)
        let goals = GoalStore(defaults: source)
        let bills = RecurringStore(defaults: source)
        XCTAssertTrue(budgets.upsert(Budget(name: "Test", capMinor: 5)))
        XCTAssertTrue(salary.save(SalaryProfile(amountMinor: 30, payday: 10)))
        XCTAssertTrue(goals.upsert(Goal(name: "Test", targetMinor: 25)))
        XCTAssertTrue(bills.upsert(RecurringItem(name: "Test", amount: Money(amountMinor: 4, currency: .omr),
                                                 frequency: .monthly, nextDueDate: Date())))
        let targetBudgets = BudgetStore(defaults: d)
        let targetSalary = SalaryStore(defaults: d)
        let targetGoals = GoalStore(defaults: d)
        let targetBills = RecurringStore(defaults: d)
        d.denied = [BudgetStore.storageKey, SalaryStore.storageKey, GoalStore.storageKey, RecurringStore.storageKey]
        XCTAssertThrowsError(try targetBudgets.replaceAll(with: budgets.exportPayload()))
        XCTAssertThrowsError(try targetSalary.replaceAll(with: salary.exportPayload()))
        XCTAssertThrowsError(try targetGoals.replaceAll(with: goals.exportPayload()))
        XCTAssertThrowsError(try targetBills.replaceAll(with: bills.exportPayload()))
        XCTAssertTrue(targetBudgets.budgets.isEmpty)
        XCTAssertNil(targetSalary.profile)
        XCTAssertTrue(targetGoals.goals.isEmpty)
        XCTAssertTrue(targetBills.items.isEmpty)
        d.denied.removeAll()
        try targetBudgets.replaceAll(with: budgets.exportPayload())
        try targetSalary.replaceAll(with: salary.exportPayload())
        try targetGoals.replaceAll(with: goals.exportPayload())
        try targetBills.replaceAll(with: bills.exportPayload())
        XCTAssertEqual(try BudgetStore(defaults: d).exportPayload(), try budgets.exportPayload())
        XCTAssertEqual(try SalaryStore(defaults: d).exportPayload(), try salary.exportPayload())
        XCTAssertEqual(try GoalStore(defaults: d).exportPayload(), try goals.exportPayload())
        XCTAssertEqual(try RecurringStore(defaults: d).exportPayload(), try bills.exportPayload())
        try targetSalary.replaceAll(with: SalaryStore(defaults: fixture()).exportPayload())
        XCTAssertNil(d.object(forKey: SalaryStore.storageKey))
    }
}
