// v0.4.4-alpha — category assignment.
// Done-when (this half): a transaction can be (re)categorized. The SwiftUI body isn't testable
// headlessly, so this covers the pure grouping the picker renders, plus the frozen-tree shape.
import XCTest
@testable import Ghawazi

final class CategoryPickerTests: XCTestCase {

    private let en = Locale(identifier: "en")

    // MARK: - Frozen tree (v0.0.2)

    func testFrozenTreeHasEighteenFlatCategories() {
        XCTAssertEqual(SampleData.categories.count, 18)
        XCTAssertTrue(SampleData.categories.allSatisfy { $0.isTopLevel }, "v1 freeze is flat")
        XCTAssertEqual(Set(SampleData.categories.map(\.id)).count, 18, "ids are unique")
    }

    func testFrozenDirections() {
        func direction(_ id: UUID) -> CategoryDirection? {
            SampleData.categories.first { $0.id == id }?.direction
        }
        XCTAssertEqual(direction(SampleData.catSalaryId), .income)
        XCTAssertEqual(direction(SampleData.catReimbursementId), .income)
        XCTAssertEqual(direction(SampleData.catInvestmentId), .transfer)
        XCTAssertEqual(direction(SampleData.catLoansId), .transfer)
        XCTAssertEqual(direction(SampleData.catATMId), .transfer)
        XCTAssertEqual(direction(SampleData.catFoodId), .expense)
    }

    // MARK: - Grouping the picker renders

    func testGroupsOrderAndCounts() {
        let groups = CategoryPickerView.groups(from: SampleData.categories, locale: en)

        XCTAssertEqual(groups.map(\.direction), [.expense, .income, .transfer], "fixed display order")
        XCTAssertEqual(groups.first(where: { $0.direction == .expense })?.items.count, 13)
        XCTAssertEqual(groups.first(where: { $0.direction == .income })?.items.count, 2)
        XCTAssertEqual(groups.first(where: { $0.direction == .transfer })?.items.count, 3)
    }

    func testItemsAreAlphabeticalWithinGroup() throws {
        let groups = CategoryPickerView.groups(from: SampleData.categories, locale: en)
        let transfer = try XCTUnwrap(groups.first { $0.direction == .transfer })
        XCTAssertEqual(transfer.items.map { $0.localizedName(locale: en) }, ["ATM", "Investment", "Loans"])
    }

    func testEmptyGroupsAreOmitted() {
        let onlyExpense = SampleData.categories.filter { $0.direction == .expense }
        let groups = CategoryPickerView.groups(from: onlyExpense, locale: en)
        XCTAssertEqual(groups.map(\.direction), [.expense])
    }

    func testSubcategoriesAreExcludedFromTopLevelGroups() {
        let child = Category(nameEn: "Coffee", nameAr: "قهوة", direction: .expense, parentId: SampleData.catFoodId)
        let groups = CategoryPickerView.groups(from: SampleData.categories + [child], locale: en)
        let allItems = groups.flatMap(\.items)
        XCTAssertFalse(allItems.contains(child), "a subcategory is not listed at the top level")
    }
}
