// v0.4.1-alpha — Transaction detail + edit.
// Done-when: editing a field persists and reflects in the list. The SwiftUI body can't be tested
// headlessly, so these exercise the pure `TransactionEditDraft` (seed → edit → rebuild, preserving
// identity) and the exact persist path the view's Save performs (repository.update), then reload the
// list view model to confirm the edit shows up. In-memory repo double lives in ProtocolTests.swift.
import XCTest
@testable import Ghawazi

@MainActor
final class TransactionDetailTests: XCTestCase {

    // MARK: - Fixtures

    private let txId = UUID(uuidString: "C0000001-0000-0000-0000-000000000001")!
    private let accountId = UUID(uuidString: "C0000001-0000-0000-0000-000000000002")!
    private let createdAt = Date(timeIntervalSince1970: 1_699_000_000)
    private let txDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func base(
        merchant: String? = "Lulu",
        amountMinor: Int64 = 12_500,
        direction: TransactionDirection = .debit,
        confidence: Confidence = .high,
        categoryId: UUID? = nil,
        note: String? = nil
    ) -> Transaction {
        Transaction(
            id: txId,
            accountId: accountId,
            amount: Money(amountMinor: amountMinor, currency: .omr),
            direction: direction,
            date: txDate,
            merchantName: merchant,
            categoryId: categoryId,
            confidence: confidence,
            note: note,
            createdAt: createdAt
        )
    }

    private var account: Account {
        Account(id: accountId, name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr)
    }

    // MARK: - Seeding

    func testDraftSeedsFromTransaction() {
        let draft = TransactionEditDraft(transaction: base(merchant: "Lulu", note: "weekly"))
        XCTAssertEqual(draft.amountText, "12.500", "OMR 12500 baisa shows as 12.500")
        XCTAssertEqual(draft.direction, .debit)
        XCTAssertEqual(draft.merchantName, "Lulu")
        XCTAssertEqual(draft.note, "weekly")
        XCTAssertEqual(draft.date, txDate)
        XCTAssertEqual(draft.currency.code, "OMR")
    }

    func testNilMerchantAndNoteSeedAsEmptyStrings() {
        let draft = TransactionEditDraft(transaction: base(merchant: nil, note: nil))
        XCTAssertEqual(draft.merchantName, "")
        XCTAssertEqual(draft.note, "")
    }

    // MARK: - Editing preserves identity, changes values

    func testEditAmountPreservesIdentityAndUpdatesValue() throws {
        var draft = TransactionEditDraft(transaction: base(categoryId: SampleData.catGroceryId))
        draft.amountText = "20.000"

        let edited = try draft.makeTransaction().get()
        XCTAssertEqual(edited.id, txId, "the same transaction, not a new one")
        XCTAssertEqual(edited.accountId, accountId)
        XCTAssertEqual(edited.createdAt, createdAt, "createdAt is preserved")
        XCTAssertEqual(edited.categoryId, SampleData.catGroceryId, "an unchanged category is carried through")
        XCTAssertEqual(edited.amount.amountMinor, 20_000)
    }

    // MARK: - Category assignment (v0.4.4)

    func testAssigningCategoryChangesValueAndCountsAsAChange() throws {
        var draft = TransactionEditDraft(transaction: base(categoryId: nil))
        draft.categoryId = SampleData.catFoodId

        XCTAssertEqual(try draft.makeTransaction().get().categoryId, SampleData.catFoodId)
        XCTAssertTrue(draft.hasChanges(from: base(categoryId: nil)), "(re)categorizing enables Save")
    }

    func testClearingCategorySetsNil() throws {
        var draft = TransactionEditDraft(transaction: base(categoryId: SampleData.catFoodId))
        draft.categoryId = nil

        XCTAssertNil(try draft.makeTransaction().get().categoryId)
        XCTAssertTrue(draft.hasChanges(from: base(categoryId: SampleData.catFoodId)))
    }

    func testEditMerchantAndDirection() throws {
        var draft = TransactionEditDraft(transaction: base())
        draft.merchantName = "Carrefour"
        draft.direction = .credit

        let edited = try draft.makeTransaction().get()
        XCTAssertEqual(edited.merchantName, "Carrefour")
        XCTAssertEqual(edited.direction, .credit)
    }

    func testBlankMerchantBecomesNil() throws {
        var draft = TransactionEditDraft(transaction: base(merchant: "Lulu"))
        draft.merchantName = "   "
        XCTAssertNil(try draft.makeTransaction().get().merchantName)
    }

    /// PART B — verifies editing a blank/Unknown merchant is NOT impossible: a transaction the parser
    /// left with no merchant (seeded as `""` per `testNilMerchantAndNoteSeedAsEmptyStrings`) can be typed
    /// into and saved with a real name, exactly like editing any other field. The view's `TextField` binds
    /// directly to this plain `String` — there is no separate "locked while Unknown" state to unblock.
    func testEditingFromBlankMerchantToARealNameWorks() throws {
        var draft = TransactionEditDraft(transaction: base(merchant: nil))
        XCTAssertEqual(draft.merchantName, "", "an Unknown/unparsed merchant seeds as an editable empty string")
        draft.merchantName = "Lulu Hypermarket"
        let edited = try draft.makeTransaction().get()
        XCTAssertEqual(edited.merchantName, "Lulu Hypermarket")
        XCTAssertTrue(draft.hasChanges(from: base(merchant: nil)), "naming a previously-Unknown merchant enables Save")
    }

    func testConfidenceIsPreservedOnEdit() throws {
        // Editing a field here must NOT silently promote confidence — clearing review is v0.4.3.
        var draft = TransactionEditDraft(transaction: base(confidence: .low))
        draft.amountText = "5.000"
        XCTAssertEqual(try draft.makeTransaction().get().confidence.level, .low)
    }

    // MARK: - Validation

    func testInvalidAmountFails() {
        var draft = TransactionEditDraft(transaction: base())
        draft.amountText = "abc"
        XCTAssertEqual(draft.makeTransaction(), .failure(.invalidAmount("abc")))
        XCTAssertFalse(draft.isValid)
    }

    func testTooManyDecimalsForCurrencyFails() {
        var draft = TransactionEditDraft(transaction: base())
        draft.amountText = "1.2345"   // OMR allows 3
        XCTAssertEqual(draft.makeTransaction(), .failure(.invalidAmount("1.2345")))
    }

    func testZeroAmountFails() {
        var draft = TransactionEditDraft(transaction: base())
        draft.amountText = "0.000"
        XCTAssertEqual(draft.makeTransaction(), .failure(.nonPositiveAmount))
    }

    // MARK: - Change detection (drives Save enablement)

    func testNoEditsMeansNoChanges() {
        let draft = TransactionEditDraft(transaction: base())
        XCTAssertFalse(draft.hasChanges(from: base()), "an untouched draft rebuilds the same transaction")
    }

    func testEditingAFieldIsAChange() {
        var draft = TransactionEditDraft(transaction: base())
        draft.amountText = "13.000"
        XCTAssertTrue(draft.hasChanges(from: base()))
    }

    // MARK: - Done-when: edit persists and reflects in the list

    func testEditPersistsAndReflectsInList() async throws {
        let repo = InMemoryTransactionRepository()
        try await repo.insert(base(merchant: "Lulu", amountMinor: 12_500))

        // Edit exactly as TransactionDetailView.save() does: rebuild then update.
        var draft = TransactionEditDraft(transaction: base())
        draft.merchantName = "Lulu Hypermarket"
        draft.amountText = "9.750"
        let updated = try draft.makeTransaction().get()
        try await repo.update(updated)

        // The list, reloaded, shows the edited values.
        let listVM = TransactionListViewModel(repository: repo, accounts: [account])
        await listVM.load()

        XCTAssertEqual(listVM.rows.count, 1)
        let row = try XCTUnwrap(listVM.rows.first)
        XCTAssertEqual(row.id, txId, "still the same transaction")
        XCTAssertEqual(row.merchant, "Lulu Hypermarket", "edited merchant reflects in the list")
        XCTAssertEqual(row.amount.amountMinor, 9_750, "edited amount reflects in the list")
    }

    // MARK: - v0.7.4: explainability ("why this category")
    // Done-when: detail shows a plain explanation when AI assigned a category. The SwiftUI body isn't
    // headless-testable, so these exercise the pure `CategoryExplanation` the view renders.

    func testExplanationForImportedAICategoryNamesCategoryAndMerchant() throws {
        let text = try XCTUnwrap(CategoryExplanation.text(
            importedRawMessage: "Bank Muscat: debited OMR 5.000 at LULU",
            originalCategoryId: SampleData.catGroceryId,
            currentCategoryId: SampleData.catGroceryId,
            merchant: "Lulu Hypermarket",
            categories: SampleData.categories,
            locale: Locale(identifier: "en")
        ))
        XCTAssertTrue(text.contains("Grocery"), "names the assigned category")
        XCTAssertTrue(text.contains("Lulu Hypermarket"), "cites the merchant it used")
    }

    func testExplanationUsesLocalizedCategoryName() throws {
        let ar = try XCTUnwrap(CategoryExplanation.text(
            importedRawMessage: "raw",
            originalCategoryId: SampleData.catGroceryId,
            currentCategoryId: SampleData.catGroceryId,
            merchant: "Lulu",
            categories: SampleData.categories,
            locale: Locale(identifier: "ar")
        ))
        XCTAssertTrue(ar.contains("بقالة"), "Arabic locale uses the Arabic category name")
    }

    func testExplanationWithoutMerchantFallsBackToMessageWording() throws {
        let text = try XCTUnwrap(CategoryExplanation.text(
            importedRawMessage: "raw",
            originalCategoryId: SampleData.catGroceryId,
            currentCategoryId: SampleData.catGroceryId,
            merchant: "   ",                       // blank merchant
            categories: SampleData.categories,
            locale: Locale(identifier: "en")
        ))
        XCTAssertTrue(text.contains("imported message"))
        XCTAssertFalse(text.contains("merchant"))
    }

    func testNoExplanationForManualEntry() {
        // Manual entries have no raw message → the category was the user's, not AI's.
        XCTAssertNil(CategoryExplanation.text(
            importedRawMessage: nil,
            originalCategoryId: SampleData.catGroceryId,
            currentCategoryId: SampleData.catGroceryId,
            merchant: "Lulu",
            categories: SampleData.categories
        ))
    }

    func testNoExplanationWhenUncategorized() {
        XCTAssertNil(CategoryExplanation.text(
            importedRawMessage: "raw",
            originalCategoryId: nil,
            currentCategoryId: nil,
            merchant: "Lulu",
            categories: SampleData.categories
        ))
    }

    func testNoExplanationAfterUserOverridesImportedCategory() {
        // User picked a different category this session → it's their choice; withdraw the AI rationale.
        XCTAssertNil(CategoryExplanation.text(
            importedRawMessage: "raw",
            originalCategoryId: SampleData.catGroceryId,
            currentCategoryId: SampleData.catFoodId,
            merchant: "Lulu",
            categories: SampleData.categories
        ))
    }

    func testNoExplanationWhenCategoryNotInCatalog() {
        let unknown = UUID()
        XCTAssertNil(CategoryExplanation.text(
            importedRawMessage: "raw",
            originalCategoryId: unknown,
            currentCategoryId: unknown,
            merchant: "Lulu",
            categories: SampleData.categories
        ))
    }
}
