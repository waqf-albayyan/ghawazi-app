// v0.6.4-alpha — Insight cards.
// Done-when: at least one accurate insight card renders on Home.
// The SwiftUI cards can't be tested headlessly, so these pin the pure InsightGenerator (the accuracy
// of each insight) and that HomeViewModel.load() populates `insights` from the store.
// A fixed UTC gregorian calendar + a mid-month "now" keep this-month/last-month deterministic.
import XCTest
@testable import Ghawazi

final class InsightGeneratorTests: XCTestCase {

    func testUnsettledFutureAndLaterPriorMonthRowsDoNotInflateInsights() {
        let category = UUID()
        let names: (UUID?) -> String = { _ in "Synthetic category" }
        let current = tx(10_000, .debit, category: category, on: now)
        let prior = tx(10_000, .debit, category: category, on: date(2026, 5, 15))
        var declined = tx(99_000, .debit, category: category, on: now)
        declined.status = .declined
        var unpaid = tx(99_000, .debit, category: category, on: now)
        unpaid.status = .unpaid
        let future = tx(99_000, .debit, category: category, on: date(2026, 6, 16))
        let latePrior = tx(99_000, .debit, category: category, on: date(2026, 5, 16))
        let result = insights([current, prior, declined, unpaid, future, latePrior], names: names)
        XCTAssertEqual(result.first { $0.id == "topCategory" }?.detail,
                       "Synthetic category · \(current.amount.displayString(showCode: false))")
        XCTAssertEqual(result.first { $0.id == "monthOverMonth" }?.icon, "equal")
        XCTAssertEqual(result.first { $0.id == "largestPurchase" }?.detail,
                       "Synthetic category · \(current.amount.displayString(showCode: false))")
    }

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    /// Mid-month so neither this-month nor last-month sits on a boundary.
    private var now: Date { date(2026, 6, 15) }

    private func tx(_ minor: Int64, _ direction: TransactionDirection, currency: Currency = .omr, category: UUID? = nil, merchant: String? = nil, on date: Date) -> Transaction {
        Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: minor, currency: currency),
            direction: direction,
            date: date,
            merchantName: merchant,
            categoryId: category
        )
    }

    private func insights(_ txs: [Transaction], names: @escaping (UUID?) -> String = { _ in "Uncategorized" }) -> [Insight] {
        InsightGenerator.insights(transactions: txs, categoryName: names, now: now, calendar: calendar)
    }

    // MARK: - Top category this month

    func testTopCategoryThisMonth() {
        let food = UUID(); let grocery = UUID()
        let names: (UUID?) -> String = { id in id == food ? "Food" : (id == grocery ? "Grocery" : "Uncategorized") }
        let txs = [
            tx(10_000, .debit, category: food, on: date(2026, 6, 5)),
            tx(20_000, .debit, category: grocery, on: date(2026, 6, 10)),
            tx(99_000, .debit, category: food, on: date(2026, 5, 20)),   // last month — excluded
        ]
        let top = insights(txs, names: names).first { $0.id == "topCategory" }
        // ACC-08: insight sentences render money via displayString(showCode: false) (the code is dropped in
        // sentences; primary amounts keep the symbol). Build the expectation the same way.
        XCTAssertEqual(top?.detail, "Grocery · \(Money(amountMinor: 20_000, currency: .omr).displayString(showCode: false))", "largest this-month category, accurate amount")
    }

    // MARK: - Month over month

    func testMonthOverMonthMore() {
        let txs = [
            tx(30_000, .debit, on: date(2026, 6, 10)),   // this month
            tx(20_000, .debit, on: date(2026, 5, 10)),   // last month
        ]
        let mom = insights(txs).first { $0.id == "monthOverMonth" }
        XCTAssertEqual(mom?.icon, "arrow.up.right")
        // Built via the same `String(localized:)` interpolation the source uses — `percent` is an Int
        // interpolated into a locale-aware format, so it renders in the run's native digits (e.g.
        // Arabic-indic under ar/OM), not the Swift-default ASCII a hard-coded "50%" would assume.
        let thisDisplay = Money(amountMinor: 30_000, currency: .omr).displayString(showCode: false)
        let percent = 50   // (30-20)/20 = 50%
        let expected = String(localized: "You've spent \(thisDisplay) this month — \(percent)% more than last month.")
        XCTAssertEqual(mom?.detail, expected)
    }

    func testMonthOverMonthLess() {
        let txs = [
            tx(10_000, .debit, on: date(2026, 6, 10)),   // this month
            tx(40_000, .debit, on: date(2026, 5, 10)),   // last month
        ]
        let mom = insights(txs).first { $0.id == "monthOverMonth" }
        XCTAssertEqual(mom?.icon, "arrow.down.right")
        let thisDisplay = Money(amountMinor: 10_000, currency: .omr).displayString(showCode: false)
        let percent = 75   // (40-10)/40 = 75%
        let expected = String(localized: "You've spent \(thisDisplay) this month — \(percent)% less than last month.")
        XCTAssertEqual(mom?.detail, expected)
    }

    func testNoMonthOverMonthWithoutLastMonthSpend() {
        let txs = [tx(10_000, .debit, on: date(2026, 6, 10))]  // nothing last month
        XCTAssertNil(insights(txs).first { $0.id == "monthOverMonth" })
    }

    // MARK: - Largest purchase

    func testLargestPurchaseThisMonth() {
        let txs = [
            tx(5_000, .debit, merchant: "Coffee", on: date(2026, 6, 3)),
            tx(40_000, .debit, merchant: "Electronics", on: date(2026, 6, 7)),
            tx(99_000, .debit, merchant: "Big Ticket", on: date(2026, 5, 1)),  // last month — excluded
        ]
        let largest = insights(txs).first { $0.id == "largestPurchase" }
        XCTAssertEqual(largest?.detail, "Electronics · \(Money(amountMinor: 40_000, currency: .omr).displayString(showCode: false))")
    }

    /// R1 — a nil-merchant purchase falls back to its category name (not the unhelpful "Unknown merchant"),
    /// but only when a category is actually assigned.
    func testLargestPurchaseFallsBackToCategoryWhenMerchantMissing() {
        let shopping = UUID()
        let names: (UUID?) -> String = { id in id == shopping ? "Shopping" : "Uncategorized" }
        let txs = [tx(23_900, .debit, category: shopping, merchant: nil, on: date(2026, 6, 7))]
        let largest = insights(txs, names: names).first { $0.id == "largestPurchase" }
        XCTAssertEqual(largest?.detail,
                       "Shopping · \(Money(amountMinor: 23_900, currency: .omr).displayString(showCode: false))")
    }

    /// R1 — a purchase with NEITHER merchant nor category still reads "Unknown merchant" (the category
    /// fallback must not surface the placeholder "Uncategorized").
    func testLargestPurchaseKeepsUnknownWhenNoMerchantAndNoCategory() {
        let txs = [tx(23_900, .debit, category: nil, merchant: nil, on: date(2026, 6, 7))]
        let largest = insights(txs).first { $0.id == "largestPurchase" }
        XCTAssertEqual(largest?.detail,
                       "\(LocalizedTestString.string("Unknown merchant")) · \(Money(amountMinor: 23_900, currency: .omr).displayString(showCode: false))")
    }

    // MARK: - Guards: only accurate, supported insights

    func testNoInsightsWithoutSpending() {
        let txs = [tx(100_000, .credit, on: date(2026, 6, 10))]   // income only
        XCTAssertTrue(insights(txs).isEmpty)
    }

    func testIgnoresOtherCurrencyAndCredits() {
        // J2-01: the dominant spending currency is chosen by actual spend volume, not alphabetically —
        // OMR is given a clearly larger/more frequent debit history than the single small USD debit, so
        // OMR wins under any reasonable "dominant" metric (count or total), and only its debits
        // participate.
        let txs = [
            tx(10_000, .debit, on: date(2026, 6, 5)),                       // OMR debit — counts
            tx(20_000, .debit, on: date(2026, 6, 6)),                       // OMR debit — counts, and is the largest
            tx(500, .debit, currency: .usd, on: date(2026, 6, 5)),          // USD — different currency, clearly minor
            tx(99_000, .credit, on: date(2026, 6, 5)),                      // credit — not spend
        ]
        let largest = insights(txs).first { $0.id == "largestPurchase" }
        XCTAssertEqual(largest?.detail, "\(LocalizedTestString.string("Unknown merchant")) · \(Money(amountMinor: 20_000, currency: .omr).displayString(showCode: false))")
    }

    func testAtLeastOneInsightWhenSpendingExists() {
        let txs = [tx(12_000, .debit, on: date(2026, 6, 10))]
        XCTAssertFalse(insights(txs).isEmpty, "any this-month spend yields at least the top-category card")
    }
}

@MainActor
final class HomeInsightsTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    /// The done-when at the data level: loading populates insights from the provided transactions.
    func testLoadComputesInsights() async {
        let now = date(2026, 6, 15)
        let accountId = UUID()
        let txs = [
            Transaction(accountId: accountId, amount: Money(amountMinor: 12_000, currency: .omr), direction: .debit, date: now)
        ]
        let vm = HomeViewModel(
            fetchAccounts: { [Account(id: accountId, name: "A", bankName: "Bank", type: .debit, currency: .omr)] },
            fetchTransactions: { txs },
            now: { now },
            calendar: calendar
        )

        await vm.load()

        XCTAssertFalse(vm.insights.isEmpty, "this-month spending produces at least one insight on Home")
    }

    func testNoInsightsWithoutSpending() async {
        let now = date(2026, 6, 15)
        let vm = HomeViewModel(
            fetchAccounts: { [] },
            fetchTransactions: { [] },
            now: { now },
            calendar: calendar
        )
        await vm.load()
        XCTAssertTrue(vm.insights.isEmpty)
    }
}
