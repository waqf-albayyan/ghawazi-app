// v0.5.0-alpha — Account/card setup.
// Done-when: a user can create accounts/cards across multiple banks (persistence is covered by
// AccountStoreTests). The view body can't be unit-tested headlessly, so these exercise the pure
// `AccountDraft` (validation + Account build) and the same repository write the view performs.
import XCTest
import SwiftData
@testable import Ghawazi

final class AccountEditTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStore() throws -> AccountStore {
        let schema = Schema([AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return AccountStore(modelContainer: container)
    }

    private func draft(
        name: String = "Bank Muscat Current",
        bankName: String = "Bank Muscat",
        type: AccountType = .debit,
        currency: Currency = .omr,
        isArchived: Bool = false
    ) -> AccountDraft {
        AccountDraft(name: name, bankName: bankName, type: type, currency: currency, isArchived: isArchived)
    }

    // MARK: - Valid builds

    func testValidDebitDraftBuildsAccount() throws {
        let acct = try draft().makeAccount().get()
        XCTAssertEqual(acct.name, "Bank Muscat Current")
        XCTAssertEqual(acct.bankName, "Bank Muscat")
        XCTAssertEqual(acct.type, .debit)
        XCTAssertEqual(acct.currency, .omr)
        XCTAssertFalse(acct.isArchived)
    }

    func testCreditCardDraftBuildsAccount() throws {
        let acct = try draft(name: "Alizz Card", bankName: "Alizz Islamic Bank", type: .credit).makeAccount().get()
        XCTAssertEqual(acct.type, .credit)
        XCTAssertTrue(acct.isCreditCard)
    }

    func testCashDraftDropsBankNameEvenIfTyped() throws {
        // A cash account has no institution: whatever is in the bank field is discarded.
        let acct = try draft(name: "Wallet", bankName: "ignored", type: .cash).makeAccount().get()
        XCTAssertNil(acct.bankName)
        XCTAssertTrue(acct.isCash)
    }

    func testNameAndBankAreTrimmed() throws {
        let acct = try draft(name: "  Savings  ", bankName: "  Bank Nizwa  ", type: .savings).makeAccount().get()
        XCTAssertEqual(acct.name, "Savings")
        XCTAssertEqual(acct.bankName, "Bank Nizwa")
    }

    func testCurrencySelectionCarries() throws {
        let acct = try draft(currency: .aed).makeAccount().get()
        XCTAssertEqual(acct.currency.code, "AED")
        XCTAssertEqual(acct.currency.minorUnitScale, 2)
    }

    func testArchivedFlagCarries() throws {
        let acct = try draft(isArchived: true).makeAccount().get()
        XCTAssertTrue(acct.isArchived)
    }

    // MARK: - Editing preserves identity

    func testEditPreservesId() throws {
        let original = Account(name: "Old", bankName: "Bank Muscat", type: .debit, currency: .omr)
        var d = AccountDraft(account: original)
        d.name = "Renamed"
        let edited = try d.makeAccount(existingId: original.id).get()
        XCTAssertEqual(edited.id, original.id, "an edit updates in place rather than minting a new account")
        XCTAssertEqual(edited.name, "Renamed")
    }

    func testDraftFromAccountReflectsItsFields() {
        let acct = Account(name: "Wallet", bankName: nil, type: .cash, currency: .usd, isArchived: true)
        let d = AccountDraft(account: acct)
        XCTAssertEqual(d.name, "Wallet")
        XCTAssertEqual(d.bankName, "", "nil bank becomes an empty editable field")
        XCTAssertEqual(d.type, .cash)
        XCTAssertEqual(d.currency, .usd)
        XCTAssertTrue(d.isArchived)
    }

    // MARK: - Validation failures

    func testEmptyNameFails() {
        XCTAssertEqual(draft(name: "   ").makeAccount(), .failure(.emptyName))
        XCTAssertFalse(draft(name: "").isValid)
    }

    func testNonCashRequiresBank() {
        XCTAssertEqual(draft(bankName: "  ", type: .debit).makeAccount(), .failure(.missingBank))
        XCTAssertFalse(draft(bankName: "", type: .savings).isValid)
    }

    func testCashIsValidWithoutBank() {
        XCTAssertTrue(draft(name: "Cash", bankName: "", type: .cash).isValid)
    }

    func testValidDraftIsValid() {
        XCTAssertTrue(draft().isValid)
    }

    // MARK: - Persistence (the save path the view performs)

    func testCreatedAccountPersistsAndAppearsInStore() async throws {
        let store = try makeStore()
        let acct = try draft(name: "Dhofar Current", bankName: "Bank Dhofar").makeAccount().get()

        try await store.insert(acct)   // exactly what AccountEditView.save() performs on create

        let all = try await store.fetchAll()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.name, "Dhofar Current")
        XCTAssertEqual(all.first?.bankName, "Bank Dhofar")
    }

    func testEditedAccountUpdatesInStore() async throws {
        let store = try makeStore()
        let acct = try draft(name: "Before").makeAccount().get()
        try await store.insert(acct)

        var d = AccountDraft(account: acct)
        d.name = "After"
        let edited = try d.makeAccount(existingId: acct.id).get()
        try await store.update(edited)   // the view's edit save path

        let all = try await store.fetchAll()
        XCTAssertEqual(all.count, 1, "edit updates in place, no duplicate")
        XCTAssertEqual(all.first?.name, "After")
    }

    // MARK: - JI-04: account policy re-checked at save time (local accounts are free for every tier)

    func testEvaluateSaveCapAllowsNetNewAddUnderLegacyLimit() {
        let decision = AccountEditView.evaluateSaveCap(isEditing: false, currentAccountCount: 1, tier: .free)
        XCTAssertTrue(decision.isAllowed)
    }

    func testEvaluateSaveCapAllowsFreeNetNewAddAtAndPastLegacyLimit() {
        // freeAccountLimit == 2 is historical; the save-time check must not reintroduce it.
        for count in [EntitlementService.freeAccountLimit, 5, 50] {
            let decision = AccountEditView.evaluateSaveCap(isEditing: false, currentAccountCount: count, tier: .free)
            XCTAssertTrue(decision.isAllowed, "free must be able to add an account at count \(count)")
            XCTAssertNil(decision.prompt, "an allowed save must not carry an upgrade prompt")
        }
    }

    func testEvaluateSaveCapAllowsEditingRegardlessOfCount() {
        // Edits never insert a net-new account, so no account policy applies, matching
        // BackupService restores (not routed through this view at all).
        let decision = AccountEditView.evaluateSaveCap(isEditing: true, currentAccountCount: 99, tier: .free)
        XCTAssertTrue(decision.isAllowed)
    }

    func testEvaluateSaveCapAllowsPremiumAndRetiredTierUnlimited() throws {
        XCTAssertTrue(AccountEditView.evaluateSaveCap(isEditing: false, currentAccountCount: 50, tier: .premium).isAllowed)
        let migrated = try XCTUnwrap(Tier(rawValue: "lifetime"))
        XCTAssertTrue(AccountEditView.evaluateSaveCap(isEditing: false, currentAccountCount: 50, tier: migrated).isAllowed)
    }

    func testFreeSaveInsertsThirdAccount() async throws {
        // Mirrors what AccountEditView.save() does for a net-new add: an allowed decision inserts.
        let store = try makeStore()
        try await store.insert(try draft(name: "One").makeAccount().get())
        try await store.insert(try draft(name: "Two").makeAccount().get())

        let currentCount = try await store.fetchAll(includeArchived: true).count
        let decision = AccountEditView.evaluateSaveCap(isEditing: false, currentAccountCount: currentCount, tier: .free)
        XCTAssertTrue(decision.isAllowed)

        if case .allowed = decision {
            try await store.insert(try draft(name: "Three").makeAccount().get())
        }

        let all = try await store.fetchAll()
        XCTAssertEqual(all.count, 3, "a third free account must be saved")
    }
}
