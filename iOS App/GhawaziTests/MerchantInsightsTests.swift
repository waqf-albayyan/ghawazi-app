// Pure MerchantInsights logic: per-merchant summary (45), first-visit (47), largest list (48), nudges (53).
import XCTest
@testable import Ghawazi

final class MerchantInsightsTests: XCTestCase {

    private let insights = MerchantInsights()
    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }
    private func tx(_ minor: Int64, _ date: Date, merchant: String?, dir: TransactionDirection = .debit,
                    created: Date? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr), direction: dir,
                    date: date, merchantName: merchant, createdAt: created ?? date)
    }

    func testMerchantKeyNormalizesViaNormalizer() {
        let t = tx(1, date(2026, 1, 1), merchant: "LULU HYPERMARKET BARKA OM")
        XCTAssertEqual(insights.merchantKey(for: t), "Lulu Hypermarket")
    }

    /// Task 49 — a user-authored alias merge folds into `MerchantInsights`' own grouping key, so two
    /// merged spellings roll up into ONE merchant's spend summary instead of two separate ones. Before
    /// this was wired, `MerchantAliasResolver` had zero production callers and this would have produced
    /// two distinct summaries for what the user explicitly told the app is one merchant.
    func testMerchantKeyAppliesUserAliasMerge() {
        let alias = MerchantAlias(canonical: "My Cafe",
                                  foldedSources: [MerchantNormalizer.fold("My Cafe"),
                                                  MerchantNormalizer.fold("MY CAFE LLC")])
        let resolver = MerchantAliasResolver(aliases: [alias])
        let merged = MerchantInsights(resolver: resolver)

        let txns = [
            tx(10_000, date(2026, 1, 1), merchant: "My Cafe"),
            tx(20_000, date(2026, 1, 5), merchant: "MY CAFE LLC"),
        ]
        XCTAssertEqual(merged.merchantKey(for: txns[0]), "My Cafe")
        XCTAssertEqual(merged.merchantKey(for: txns[1]), "My Cafe", "the merged spelling resolves to the SAME key")

        let summary = merged.summary(forMerchant: "My Cafe", currency: .omr, in: txns)
        XCTAssertEqual(summary.debitCount, 2, "both spellings roll into the one merged summary")
        XCTAssertEqual(summary.totalSpent.amountMinor, 30_000)
    }

    func testSummaryAggregatesDebitsOnlyAndCountsCredits() {
        let txns = [
            tx(10_000, date(2026, 1, 1), merchant: "LULU"),
            tx(20_000, date(2026, 1, 5), merchant: "Lulu Hypermarket"),
            tx(5_000,  date(2026, 1, 8), merchant: "LULU", dir: .credit),   // refund
            tx(99_000, date(2026, 1, 2), merchant: "Carrefour"),            // other merchant
        ]
        let s = insights.summary(forMerchant: "Lulu Hypermarket", currency: .omr, in: txns)
        XCTAssertEqual(s.totalSpent.amountMinor, 30_000)
        XCTAssertEqual(s.debitCount, 2)
        XCTAssertEqual(s.creditCount, 1)
        XCTAssertEqual(s.average.amountMinor, 15_000)
        XCTAssertEqual(s.largest?.amountMinor, 20_000)
        XCTAssertEqual(s.firstDate, date(2026, 1, 1))
        XCTAssertEqual(s.lastDate, date(2026, 1, 5))
    }

    func testFirstVisitDetection() {
        let first = tx(10_000, date(2026, 1, 1), merchant: "LULU")
        let second = tx(20_000, date(2026, 1, 5), merchant: "Lulu Hypermarket")
        let history = [first, second]
        XCTAssertTrue(insights.isFirstVisit(first, in: history))
        XCTAssertFalse(insights.isFirstVisit(second, in: history))
        XCTAssertEqual(insights.firstVisitIds(in: history), [first.id])
    }

    func testFirstVisitFalseForUnkeyableMerchant() {
        let t = tx(10_000, date(2026, 1, 1), merchant: nil)
        XCTAssertFalse(insights.isFirstVisit(t, in: [t]))
    }

    func testLargestTransactionsOrderedAndLimited() {
        let txns = [
            tx(10_000, date(2026, 1, 1), merchant: "A"),
            tx(50_000, date(2026, 1, 2), merchant: "B"),
            tx(30_000, date(2026, 1, 3), merchant: nil),
            tx(5_000,  date(2026, 1, 4), merchant: "C", dir: .credit),   // credit excluded
        ]
        let rows = insights.largestTransactions(currency: .omr, in: txns, limit: 2, unknownMerchantLabel: "Unknown")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.transaction.amount.amountMinor, 50_000)
        XCTAssertEqual(rows.last?.transaction.amount.amountMinor, 30_000)
        XCTAssertEqual(rows.last?.merchantLabel, "Unknown")
    }

    func testSpendNudgeFiresWhenRecentExceedsBaseline() {
        let now = date(2026, 3, 31)
        // Baseline: ~10.000 in each of two prior 30-day windows; recent window ~30.000 (3x).
        let txns = [
            tx(10_000, date(2026, 1, 15), merchant: "Coffee"),   // window -3
            tx(10_000, date(2026, 2, 15), merchant: "Coffee"),   // window -2 (prior)
            tx(30_000, date(2026, 3, 20), merchant: "Coffee"),   // recent window
        ]
        let nudges = insights.spendNudges(currency: .omr, in: txns, now: now, windowDays: 30, threshold: 1.5)
        XCTAssertEqual(nudges.count, 1)
        XCTAssertEqual(nudges.first?.merchant, "Coffee")
        XCTAssertGreaterThanOrEqual(nudges.first?.ratio ?? 0, 1.5)
    }

    func testSpendNudgeSilentWithoutBaseline() {
        let now = date(2026, 3, 31)
        let txns = [tx(30_000, date(2026, 3, 20), merchant: "Coffee")]   // no prior windows
        XCTAssertTrue(insights.spendNudges(currency: .omr, in: txns, now: now).isEmpty)
    }

    // MARK: - Part B: unattributed spend (the "how much has no identified merchant" bucket)

    func testUnattributedSpendSummaryTotalsOnlyUnkeyableDebits() {
        let txns = [
            tx(10_000, date(2026, 1, 1), merchant: "Lulu"),          // keyed — excluded
            tx(30_000, date(2026, 1, 2), merchant: nil),             // unattributed
            tx(5_000,  date(2026, 1, 3), merchant: "   "),           // blank — also unattributed
            tx(9_000,  date(2026, 1, 4), merchant: nil, dir: .credit), // credit — excluded regardless
        ]
        let summary = insights.unattributedSpendSummary(currency: .omr, in: txns)
        XCTAssertEqual(summary.debitCount, 2)
        XCTAssertEqual(summary.totalSpent.amountMinor, 35_000)
        XCTAssertFalse(summary.isEmpty)
    }

    func testUnattributedSpendSummaryEmptyWhenEveryDebitHasAMerchant() {
        let txns = [tx(10_000, date(2026, 1, 1), merchant: "Lulu")]
        let summary = insights.unattributedSpendSummary(currency: .omr, in: txns)
        XCTAssertTrue(summary.isEmpty)
        XCTAssertEqual(summary.totalSpent.amountMinor, 0)
    }

    func testUnattributedTransactionsReturnsOnlyUnkeyableDebitsNewestFirst() {
        let keyed = tx(10_000, date(2026, 1, 1), merchant: "Lulu")
        let older = tx(20_000, date(2026, 1, 2), merchant: nil)
        let newer = tx(30_000, date(2026, 1, 10), merchant: nil)
        let txns = [keyed, older, newer]
        XCTAssertEqual(insights.unattributedTransactions(currency: .omr, in: txns).map(\.id), [newer.id, older.id])
    }

    /// Trap 3 — unattributed spend must be a SEPARATE, honestly-labelled total, never a fake "Unknown"
    /// merchant entry inside `allMerchantSummaries` (which would let it masquerade as a real business and
    /// show up as a "top merchant"). The two partitions are complementary: every debit in `currency` is
    /// counted in EXACTLY ONE of "some real merchant's summary" or "the unattributed total" — never both,
    /// never neither — so their totals must reconcile to the whole.
    func testUnattributedSpendNeverAppearsAsAMerchantSummary() {
        let txns = [
            tx(10_000, date(2026, 1, 1), merchant: "Lulu"),
            tx(20_000, date(2026, 1, 2), merchant: "Carrefour"),
            tx(30_000, date(2026, 1, 3), merchant: nil),
            tx(15_000, date(2026, 1, 4), merchant: "   "),
        ]
        let merchantSummaries = insights.allMerchantSummaries(currency: .omr, in: txns)
        XCTAssertEqual(merchantSummaries.count, 2, "only the two REAL merchants — no synthetic 'Unknown' row")
        XCTAssertFalse(merchantSummaries.contains { $0.merchant.lowercased().contains("unknown") })

        let unattributed = insights.unattributedSpendSummary(currency: .omr, in: txns)
        let merchantTotal = merchantSummaries.reduce(Int64(0)) { $0 + $1.totalSpent.amountMinor }
        let grandTotal = txns.filter { $0.direction == .debit }.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        XCTAssertEqual(merchantTotal + unattributed.totalSpent.amountMinor, grandTotal,
                       "every debit is counted in exactly one of the two partitions")
    }

    /// Trap 3 (continued) — an unattributed transaction must never win "first visit" (there is no
    /// merchant identity to be first AT) and must never appear in the largest-transactions list as though
    /// keyed to a real counterparty (it still appears with the caller-supplied fallback LABEL, which is
    /// display-only — `MerchantInsightsTests.testLargestTransactionsOrderedAndLimited` already covers
    /// that it isn't silently dropped from the list; this pins that it isn't a `firstVisitIds` winner).
    func testUnattributedTransactionIsNeverAFirstVisitWinner() {
        let unattributed = tx(10_000, date(2026, 1, 1), merchant: nil)
        let keyed = tx(20_000, date(2026, 1, 2), merchant: "Lulu")
        let ids = insights.firstVisitIds(in: [unattributed, keyed])
        XCTAssertEqual(ids, [keyed.id], "only the real merchant can be a 'first visit' — an unkeyable row never is")
    }
}
