import XCTest
@testable import Ghawazi

private final class SelectiveDefaults: UserDefaults {
    var deniedKey: String?

    override func set(_ value: Any?, forKey key: String) {
        if key != deniedKey { super.set(value, forKey: key) }
    }
}

@MainActor
final class SharingRecoveryTests: XCTestCase {
    private func fixture() -> SelectiveDefaults {
        let suite = "test.sharing.recovery.\(UUID().uuidString)"
        let defaults = SelectiveDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    func testCorruptHouseholdCannotBeOverwrittenOrExported() throws {
        let defaults = fixture()
        let bytes = Data("[".utf8)
        defaults.set(bytes, forKey: SharingStore.householdsKey)
        let store = SharingStore(defaults: defaults)
        store.upsertHousehold(Household(name: "Test"))
        XCTAssertEqual(defaults.data(forKey: SharingStore.householdsKey), bytes)
        XCTAssertTrue(store.households.isEmpty)
        XCTAssertThrowsError(try store.exportPayload())
        defaults.set(Data("[]".utf8), forKey: SharingStore.householdsKey)
        XCTAssertTrue(store.retryLoad())
        XCTAssertTrue(store.upsertHousehold(Household(name: "Test")))
        XCTAssertEqual(SharingStore(defaults: defaults).households, store.households)
    }

    func testDeniedSecondWriteRollsBackHouseholdAndEntry() throws {
        let defaults = fixture()
        let store = SharingStore(defaults: defaults)
        let payer = SplitParticipant(name: "Test")
        let home = Household(name: "Test", members: [payer])
        let entry = HouseholdLedgerEntry(householdId: home.id, payerId: payer.id, title: "Test", amountMinor: 1)
        store.upsertHousehold(home)
        store.addHouseholdEntry(entry)
        let before = defaults.data(forKey: SharingStore.householdsKey)
        defaults.deniedKey = SharingStore.householdEntriesKey
        XCTAssertFalse(store.removeHousehold(home))
        XCTAssertEqual(store.households, [home])
        XCTAssertEqual(store.householdEntries, [entry])
        XCTAssertEqual(defaults.data(forKey: SharingStore.householdsKey), before)
        XCTAssertEqual(SharingStore(defaults: defaults).householdEntries, [entry])
        defaults.deniedKey = nil
        XCTAssertTrue(store.retryLoad())
        XCTAssertTrue(store.removeHousehold(home))
        XCTAssertTrue(SharingStore(defaults: defaults).householdEntries.isEmpty)
    }

    func testEnabledLimitCannotBecomeNilOnInvalidInput() throws {
        let defaults = fixture()
        let store = SharingStore(defaults: defaults)
        let lastPaid = Date(timeIntervalSinceReferenceDate: 100)
        let allowance = AllowanceSchedule(amountMinor: 100, cadence: .weekly, lastPaidAt: lastPaid)
        let sub = SubAccount(name: "Test", allowance: allowance, spendingCapMinor: 500)
        store.upsertSubAccount(sub)
        for bad in ["", " ", "0", "-1", "2.0001", "1,0001", "١٫٠٠٠١", "1,,2", "1."] {
            XCTAssertNil(SubAccountLimits(allowance: "1", cap: bad, currency: .omr))
            XCTAssertNil(SubAccountLimits(allowance: bad, cap: "1", currency: .omr))
        }
        XCTAssertEqual(SharingStore(defaults: defaults).subAccounts, [sub])
        let limits = try XCTUnwrap(SubAccountLimits(allowance: "١٫٠٠١", cap: "2.345", currency: .omr))
        XCTAssertEqual(limits.allowanceMinor, 1001)
        XCTAssertEqual(limits.capMinor, 2345)
        let updated = limits.applying(to: sub, cadence: .monthly)
        XCTAssertEqual(updated.allowance?.lastPaidAt, lastPaid)
        XCTAssertTrue(store.upsertSubAccount(updated))
        XCTAssertEqual(SharingStore(defaults: defaults).subAccounts, [updated])
        let disabled = try XCTUnwrap(SubAccountLimits(allowance: nil, cap: nil, currency: .omr))
        XCTAssertTrue(store.upsertSubAccount(disabled.applying(to: updated, cadence: .monthly)))
        let reloaded = try XCTUnwrap(SharingStore(defaults: defaults).subAccounts.first)
        XCTAssertEqual(reloaded.id, sub.id)
        XCTAssertNil(reloaded.spendingCapMinor)
        XCTAssertNil(reloaded.allowance)
    }
}

extension SharingRecoveryTests {
    func testMoneyEntryRespectsCurrencyAndLocale() throws {
        let german = Locale(identifier: "de_DE")
        XCTAssertEqual(try MoneyEntry.parse("1.234,56", currency: .usd, locale: german).get().amountMinor, 123456)
        XCTAssertEqual(try MoneyEntry.parse("1,5", currency: .omr, locale: german).get().amountMinor, 1500)
        XCTAssertEqual(try MoneyEntry.parse("١٬٢٣٤٫٥٦٧", currency: .omr).get().amountMinor, 1234567)
        XCTAssertEqual(try MoneyEntry.parse("۱.۲۳", currency: .usd).get().amountMinor, 123)
        XCTAssertEqual(try MoneyEntry.parse("٠", currency: .omr, allowZero: true).get().amountMinor, 0)
        XCTAssertThrowsError(try MoneyEntry.parse("1,234", currency: .usd).get())
        XCTAssertThrowsError(try MoneyEntry.parse("1.0", currency: Currency(code: "JPY")).get())
        XCTAssertThrowsError(try MoneyEntry.parse("999999999999999999999", currency: .omr).get())
    }

    func testLegacyMissingFieldsLoadButFutureFieldIsPreserved() throws {
        let defaults = fixture()
        let key = SharingStore.householdsKey
        let home = Household(name: "Test", createdAt: Date(timeIntervalSinceReferenceDate: 5))
        var record: [String: Any] = ["name": home.name, "id": home.id.uuidString, "createdAt": 5]
        let old = try JSONSerialization.data(withJSONObject: [record])
        defaults.set(old, forKey: key)
        let store = SharingStore(defaults: defaults)
        XCTAssertNil(store.failure)
        XCTAssertEqual(store.households, [home])
        XCTAssertEqual(defaults.data(forKey: key), old)
        record["futureField"] = 1
        let future = try JSONSerialization.data(withJSONObject: [record])
        defaults.set(future, forKey: key)
        XCTAssertFalse(store.retryLoad())
        XCTAssertEqual(store.failure, .incompatible)
        XCTAssertEqual(store.households, [home])
        XCTAssertFalse(store.removeHousehold(home))
        XCTAssertEqual(defaults.data(forKey: key), future)
    }

    func testIncompatibleOrDamagedKeyBlocksAllSharingWrites() throws {
        for key in [SharingStore.householdsKey, SharingStore.householdEntriesKey, SharingStore.splitsKey,
                    SharingStore.jointGoalsKey, SharingStore.subAccountsKey] {
            let defaults = fixture()
            let store = SharingStore(defaults: defaults)
            let empty = try store.exportPayload()
            for bytes in [Data(), Data("{".utf8), Data("{}".utf8)] {
                defaults.set(bytes, forKey: key)
                XCTAssertFalse(store.retryLoad())
                XCTAssertEqual(store.failure, bytes == Data("{}".utf8) ? .incompatible : .damaged)
                XCTAssertThrowsError(try store.replaceAll(with: empty))
                XCTAssertThrowsError(try store.exportPayload())
                XCTAssertFalse(store.upsertSubAccount(SubAccount(name: "Test")))
                XCTAssertEqual(defaults.data(forKey: key), bytes)
            }
            defaults.set("invalid", forKey: key)
            XCTAssertFalse(store.retryLoad())
            XCTAssertEqual(store.failure, .incompatible)
            XCTAssertFalse(store.upsertHousehold(Household(name: "Test")))
            XCTAssertEqual(defaults.string(forKey: key), "invalid")
        }
    }

    func testStaleStoreCannotOverwriteAnotherStore() throws {
        let defaults = fixture()
        let first = SharingStore(defaults: defaults)
        let second = SharingStore(defaults: defaults)
        let home = Household(name: "Test")
        XCTAssertTrue(first.upsertHousehold(home))
        XCTAssertFalse(second.upsertHousehold(Household(name: "Other")))
        XCTAssertEqual(second.failure, .stale)
        XCTAssertThrowsError(try second.exportPayload())
        XCTAssertTrue(second.retryLoad())
        XCTAssertEqual(second.households, [home])
    }

    func testFailedEncodingAndDeniedAllowanceDoNotPublishAnEdit() throws {
        let defaults = fixture()
        let store = SharingStore(defaults: defaults)
        let sub = SubAccount(name: "Test", allowance: .init(amountMinor: 123, cadence: .monthly))
        XCTAssertTrue(store.upsertSubAccount(sub))
        let before = try XCTUnwrap(defaults.data(forKey: SharingStore.subAccountsKey))
        let bad = SubAccountEntry(amountMinor: 1, date: Date(timeIntervalSinceReferenceDate: .infinity))
        XCTAssertNil(store.addSubAccountEntry(bad, to: sub.id))
        XCTAssertEqual(store.failure, .encoding)
        XCTAssertEqual(store.subAccounts, [sub])
        XCTAssertEqual(defaults.data(forKey: SharingStore.subAccountsKey), before)
        XCTAssertTrue(store.retryLoad())
        defaults.deniedKey = SharingStore.subAccountsKey
        XCTAssertFalse(store.confirmAllowance(subId: sub.id))
        XCTAssertEqual(store.failure, .writeDenied)
        XCTAssertEqual(store.subAccounts, [sub])
        XCTAssertEqual(defaults.data(forKey: SharingStore.subAccountsKey), before)
        defaults.deniedKey = nil
        XCTAssertTrue(store.retryLoad())
        XCTAssertTrue(store.confirmAllowance(subId: sub.id))
        XCTAssertEqual(SharingStore(defaults: defaults).subAccounts.first?.entries.map(\.amountMinor), [123])
    }

    func testInvalidRelationshipsCannotBePublishedOrRestored() throws {
        let defaults = fixture()
        let store = SharingStore(defaults: defaults)
        let home = Household(name: "Test")
        let entry = HouseholdLedgerEntry(householdId: home.id, payerId: UUID(), title: "Test", amountMinor: 1)
        XCTAssertTrue(store.upsertHousehold(home))
        XCTAssertFalse(store.addHouseholdEntry(entry))
        XCTAssertNil(defaults.object(forKey: SharingStore.householdEntriesKey))
        XCTAssertTrue(store.retryLoad())
        let invalid = SharingDurabilityValue(splits: [], subAccounts: [], jointGoals: [],
                                             households: [home], householdEntries: [entry])
        XCTAssertThrowsError(try store.replaceAll(with: DurabilityPayloadCoder.encode(invalid, recordCount: 2)))
        let orphan = JointGoalContribution(memberId: UUID(), amountMinor: 1)
        XCTAssertFalse(store.upsertJointGoal(JointGoal(name: "Test", targetMinor: 2, contributions: [orphan])))
        XCTAssertTrue(store.jointGoals.isEmpty)
    }

    func testAllSharingCollectionsRelaunchAndArchiveRoundTrip() throws {
        let source = SharingStore(defaults: fixture())
        let member = SplitParticipant(name: "Test")
        let home = Household(name: "Test", members: [member])
        let entry = HouseholdLedgerEntry(householdId: home.id, payerId: member.id, title: "Test", amountMinor: 1)
        let contribution = JointGoalContribution(memberId: member.id, amountMinor: 1)
        XCTAssertTrue(source.upsertHousehold(home))
        XCTAssertTrue(source.addHouseholdEntry(entry))
        XCTAssertTrue(source.upsertJointGoal(JointGoal(name: "Test", targetMinor: 2,
                                                       members: [member], contributions: [contribution])))
        XCTAssertTrue(source.upsertSplit(BillSplit(title: "Test", currency: .omr, totalMinor: 1,
                                                   method: .equal, participants: [member])))
        XCTAssertTrue(source.upsertSubAccount(SubAccount(name: "Test", spendingCapMinor: 1001)))
        let archive = try source.exportPayload()
        let defaults = fixture()
        let target = SharingStore(defaults: defaults)
        let before = try target.exportPayload()
        defaults.deniedKey = SharingStore.householdEntriesKey
        XCTAssertThrowsError(try target.replaceAll(with: archive))
        XCTAssertTrue(target.households.isEmpty)
        XCTAssertNil(defaults.object(forKey: SharingStore.splitsKey))
        XCTAssertNil(defaults.object(forKey: SharingStore.subAccountsKey))
        XCTAssertNil(defaults.object(forKey: SharingStore.jointGoalsKey))
        XCTAssertNil(defaults.object(forKey: SharingStore.householdsKey))
        try target.replaceAll(with: before)
        XCTAssertEqual(try target.exportPayload(), before)
        defaults.deniedKey = nil
        XCTAssertTrue(target.retryLoad())
        try target.replaceAll(with: archive)
        let relaunched = SharingStore(defaults: defaults)
        XCTAssertEqual(try relaunched.exportPayload(), archive)
        XCTAssertEqual(relaunched.entries(for: home.id), [entry])
    }
}

extension SharingRecoveryTests {
    /// Inventory of the other 15 DefaultsJSON consumers, including all five Islamic lists.
    /// Exercise the same generic Encodable boundary as IslamicFinanceStore.
    func testCompanionTypesRejectMalformedAndDeniedWrites() {
        let defaults = fixture()
        func check<T: Encodable>(_ value: T, _ key: String) {
            let malformed = Data("[".utf8)
            defaults.set(malformed, forKey: key)
            XCTAssertFalse(DefaultsJSON.persist(value, forKey: key, in: defaults), key)
            XCTAssertEqual(defaults.data(forKey: key), malformed, key)
            defaults.removeObject(forKey: key)
            defaults.deniedKey = key
            XCTAssertFalse(DefaultsJSON.persist(value, forKey: key, in: defaults), key)
            XCTAssertNil(defaults.object(forKey: key), key)
            defaults.deniedKey = nil
            XCTAssertTrue(DefaultsJSON.persist(value, forKey: key, in: defaults), key)
            XCTAssertTrue(DefaultsJSON.persist(value, forKey: key, in: defaults), key)
        }
        check([SmartFilter](), SmartFilterStore.storageKey)
        check(ConfidenceThresholds.default, ConfidenceThresholdStore.storageKey)
        check([CustomTemplate](), CustomTemplateStore.storageKey)
        check([FieldMappingPreset](), FieldMappingPresetStore.storageKey)
        check([MerchantDirectionOverride](), MerchantDirectionOverrideStore.storageKey)
        check([Budget](), BudgetStore.storageKey)
        check(CategoryAppearanceMap(), CategoryAppearanceStore.storageKey)
        check(DuplicateLedger(), DuplicateLedgerStore.storageKey)
        check([Goal](), GoalStore.storageKey)
        check([MetalHolding](), IslamicFinanceStore.metalHoldingsKey)
        check([MetalPrice](), IslamicFinanceStore.metalPricesKey)
        check([SadaqahEntry](), IslamicFinanceStore.sadaqahKey)
        check([SpendingEnvelope](), IslamicFinanceStore.envelopesKey)
        check([GoldGoal](), IslamicFinanceStore.goldGoalsKey)
        check(RuleLearner(), LearnedRuleStore.storageKey)
        check([RecurringItem](), RecurringStore.storageKey)
        check(SalaryProfile(amountMinor: 1, payday: 1), SalaryStore.storageKey)
        check([TransactionLandedEvent](), TransactionLandedEventStore.storageKey)
        check([DeletedTransaction](), RecentlyDeletedStore.storageKey)
    }
}
