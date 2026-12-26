// Tests for the F4/F14/F17 feature work: transfer-category exclusion from spending, the new budget and
// salary stores, and salary buffer math. Pure/deterministic; stores use isolated UserDefaults suites.
import XCTest
@testable import Ghawazi

final class TransferExclusionTests: XCTestCase {

    private let svc = ReportingService()
    private let insights = InsightsService()
    private let cal = ReportingService.reportCalendar
    private let transferId = UUID()
    private let foodId = UUID()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }

    private func debit(_ minor: Int64, _ date: Date, category: UUID?) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: .debit, date: date, categoryId: category)
    }

    // A big ATM (transfer) debit alongside a smaller real purchase, same month.
    private func sample() -> [Transaction] {
        [
            debit(50_000, date(2026, 6, 10), category: transferId),   // ATM withdrawal (transfer)
            debit(12_000, date(2026, 6, 11), category: foodId)        // real purchase
        ]
    }

    func testLargestDebitIgnoresTransferCategory() {
        let txns = sample()
        // Without the exclusion, the 50.000 ATM wins; with it, the 12.000 purchase is the largest.
        let largest = svc.largestDebit(currency: .omr, transactions: txns, transferCategoryIds: [transferId])
        XCTAssertEqual(largest?.amount.amountMinor, 12_000)
    }

    func testReportTotalExcludesTransfers() {
        let report = svc.report(period: .monthly, currency: .omr, transactions: sample(), transferCategoryIds: [transferId])
        XCTAssertEqual(report.total.amountMinor, 12_000)   // only the real purchase
    }

    func testCategoryBreakdownExcludesTransfers() {
        let breakdown = svc.categoryBreakdown(currency: .omr, transactions: sample(), transferCategoryIds: [transferId])
        XCTAssertFalse(breakdown.contains { $0.categoryId == transferId })
        XCTAssertEqual(breakdown.first?.categoryId, foodId)
    }

    func testEmptyTransferSetPreservesPriorBehavior() {
        // Regression guard: with no transfer ids, the ATM still counts (default behavior unchanged).
        let largest = svc.largestDebit(currency: .omr, transactions: sample())
        XCTAssertEqual(largest?.amount.amountMinor, 50_000)
    }

    func testMonthlyStorySpentExcludesTransfers() {
        let story = insights.monthlyStory(currency: .omr, transactions: sample(),
                                          reference: date(2026, 6, 15), transferCategoryIds: [transferId])
        XCTAssertEqual(story.totalSpent.amountMinor, 12_000)
    }
}

final class SalaryProfileMathTests: XCTestCase {

    func testNoBufferPlannableEqualsAmount() {
        let p = SalaryProfile(amountMinor: 1_000_000, currency: .omr, payday: 25)
        XCTAssertEqual(p.plannableMinor, 1_000_000)
    }

    func testBufferReducesPlannable() {
        // 10% buffer on OMR 1000.000 → plan against OMR 900.000.
        let p = SalaryProfile(amountMinor: 1_000_000, currency: .omr, payday: 25, bufferBps: 1000)
        XCTAssertEqual(p.plannableMinor, 900_000)
    }

    func testPaydayAndBufferAreClamped() {
        let p = SalaryProfile(amountMinor: -50, currency: .omr, payday: 99, bufferBps: 99_999)
        XCTAssertEqual(p.amountMinor, 0)      // negative amount clamped to zero
        XCTAssertEqual(p.payday, 31)          // payday clamped to 31 (S9: 29–31 supported; 31 ⇒ last day of month)
        XCTAssertEqual(p.bufferBps, 10_000)   // buffer clamped to 100%
    }
}

@MainActor
final class DeferredStoreTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let suite = "test.deferred.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    func testBudgetStoreRoundTrip() {
        let defaults = makeDefaults()
        let store = BudgetStore(defaults: defaults)
        let budget = Budget(name: "Eating out", capMinor: 80_000)
        store.upsert(budget)
        XCTAssertEqual(store.active.count, 1)

        let reloaded = BudgetStore(defaults: defaults)
        XCTAssertEqual(reloaded.budgets.first?.name, "Eating out")
        XCTAssertEqual(reloaded.budgets.first?.capMinor, 80_000)
    }

    func testBudgetStoreArchiveHidesFromActive() {
        let store = BudgetStore(defaults: makeDefaults())
        let budget = Budget(name: "Old", capMinor: 10_000)
        store.upsert(budget)
        store.setArchived(budget, archived: true)
        XCTAssertTrue(store.active.isEmpty)
        XCTAssertEqual(store.budgets.count, 1)
    }

    func testSalaryStoreRoundTripAndClear() {
        let defaults = makeDefaults()
        let store = SalaryStore(defaults: defaults)
        XCTAssertFalse(store.hasProfile)
        store.save(SalaryProfile(amountMinor: 1_200_000, currency: .omr, payday: 27))
        XCTAssertTrue(store.hasProfile)

        let reloaded = SalaryStore(defaults: defaults)
        XCTAssertEqual(reloaded.profile?.amountMinor, 1_200_000)
        XCTAssertEqual(reloaded.profile?.payday, 27)

        reloaded.clear()
        XCTAssertNil(SalaryStore.load(defaults: defaults))
    }
}
