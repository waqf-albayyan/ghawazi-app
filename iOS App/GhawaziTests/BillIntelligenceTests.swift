// Tasks 29–37 — pure bill/subscription/recurring intelligence detectors.
// Exercises `BillIntelligenceService` over RecurringItem + Transaction with a deterministic calendar.
import XCTest
@testable import Ghawazi

final class BillIntelligenceTests: XCTestCase {

    private let svc = BillIntelligenceService()
    private let cal = ReportingService.reportCalendar

    // MARK: - Builders

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }

    private func item(
        _ name: String,
        minor: Int64,
        currency: Currency = .omr,
        freq: RecurrenceFrequency = .monthly,
        direction: TransactionDirection = .debit,
        due: Date,
        active: Bool = true,
        created: Date? = nil,
        id: UUID = UUID()
    ) -> RecurringItem {
        RecurringItem(
            id: id, name: name,
            amount: Money(amountMinor: minor, currency: currency),
            frequency: freq, direction: direction,
            nextDueDate: due, isActive: active,
            createdAt: created ?? due
        )
    }

    private func tx(_ merchant: String, _ minor: Int64, _ date: Date, currency: Currency = .omr, dir: TransactionDirection = .debit) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: currency), direction: dir, date: date, merchantName: merchant)
    }

    // MARK: - 29 Bill calendar

    func testBillCalendarExpandsOccurrencesWithinWindow() {
        let now = date(2026, 6, 1)
        let weekly = item("Gym", minor: 5_000, freq: .weekly, due: date(2026, 6, 3))
        let entries = svc.billCalendar(items: [weekly], within: 30, from: now)
        // Jun 3, 10, 17, 24, Jul 1 — 5 occurrences inside 30 days.
        XCTAssertEqual(entries.count, 5)
        XCTAssertEqual(entries.first?.dueDate, date(2026, 6, 3))
        XCTAssertTrue(entries.allSatisfy { $0.name == "Gym" })
    }

    func testBillCalendarIncludesOverdueAndSortsByDate() {
        let now = date(2026, 6, 10)
        let overdue = item("Rent", minor: 200_000, freq: .yearly, due: date(2026, 6, 5))   // overdue
        let soon = item("Netflix", minor: 4_990, freq: .yearly, due: date(2026, 6, 20))
        let entries = svc.billCalendar(items: [soon, overdue], within: 30, from: now)
        XCTAssertEqual(entries.map(\.name), ["Rent", "Netflix"])
        XCTAssertTrue(entries.first!.isOverdue)
        XCTAssertEqual(entries.first?.daysUntil, -5)
    }

    func testBillCalendarExcludesCreditAndInactive() {
        let now = date(2026, 6, 1)
        let salary = item("Salary", minor: 450_000, freq: .monthly, direction: .credit, due: date(2026, 6, 5))
        let paused = item("Paused", minor: 1_000, freq: .monthly, due: date(2026, 6, 5), active: false)
        XCTAssertTrue(svc.billCalendar(items: [salary, paused], within: 30, from: now).isEmpty)
    }

    // MARK: - 30 Trials ending

    func testTrialsEndingWithinWindowOnly() {
        let now = date(2026, 6, 1)
        let a = item("TrialSoon", minor: 9_990, due: date(2026, 7, 1))
        let b = item("TrialFar", minor: 9_990, due: date(2026, 7, 1))
        let c = item("TrialPast", minor: 9_990, due: date(2026, 7, 1))
        let trials = svc.trialsEnding(
            items: [a, b, c],
            trialEndDates: [a.id: date(2026, 6, 10), b.id: date(2026, 7, 15), c.id: date(2026, 5, 20)],
            within: 14, from: now
        )
        XCTAssertEqual(trials.map(\.name), ["TrialSoon"])
        XCTAssertEqual(trials.first?.amount.amountMinor, 9_990)
        XCTAssertEqual(trials.first?.daysUntil, 9)
    }

    // MARK: - 31 Price increases

    func testPriceIncreaseDetectedAboveThreshold() {
        let txns = [
            tx("Spotify", 4_990, date(2026, 1, 5)),
            tx("Spotify", 5_990, date(2026, 2, 5)),   // +20% → flagged
            tx("Spotify", 5_990, date(2026, 3, 5)),   // flat → not flagged
        ]
        let changes = svc.priceIncreases(transactions: txns)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.deltaMinor, 1_000)
        XCTAssertEqual(changes.first?.percentTimes100, 2004, "≈20.04% by integer math")
    }

    func testPriceIncreaseIgnoresTinyChangeAndKeepsCurrenciesSeparate() {
        let txns = [
            tx("ACME", 10_000, date(2026, 1, 1)),
            tx("ACME", 10_010, date(2026, 2, 1)),                 // +0.1% → below 5% threshold
            tx("ACME", 100, date(2026, 1, 1), currency: .usd),
            tx("ACME", 200, date(2026, 2, 1), currency: .usd),   // USD doubled → flagged, separate currency
        ]
        let changes = svc.priceIncreases(transactions: txns)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.currentAmount.currency.code, "USD")
    }

    // MARK: - 32 Forgotten subscriptions

    func testForgottenSubscriptionWhenNoRecentTransaction() {
        let now = date(2026, 6, 1)
        let active = item("OldStream", minor: 4_990, freq: .monthly, due: date(2026, 6, 5))
        let used = item("Netflix", minor: 4_990, freq: .monthly, due: date(2026, 6, 5))
        let txns = [
            tx("OldStream", 4_990, date(2026, 1, 1)),   // > 90 days ago → forgotten
            tx("Netflix", 4_990, date(2026, 5, 20)),    // recent → not forgotten
        ]
        let forgotten = svc.forgottenSubscriptions(items: [active, used], transactions: txns, staleDays: 90, from: now)
        XCTAssertEqual(forgotten.map(\.name), ["OldStream"])
        XCTAssertEqual(forgotten.first?.annualizedCost.amountMinor, 4_990 * 12)
    }

    func testForgottenSubscriptionNeverSeenIsFlagged() {
        let now = date(2026, 6, 1)
        let ghost = item("Ghost", minor: 1_000, freq: .monthly, due: date(2026, 6, 5), created: date(2026, 1, 1))
        let forgotten = svc.forgottenSubscriptions(items: [ghost], transactions: [], from: now)
        XCTAssertEqual(forgotten.map(\.name), ["Ghost"])
    }

    // MARK: - 33 Duplicates

    func testDuplicateSubscriptionDetected() {
        let dueA = date(2026, 6, 5)
        let items = [
            item("Netflix", minor: 4_990, freq: .monthly, due: dueA),
            item("netflix ", minor: 4_990, freq: .monthly, due: dueA),   // normalizes to same key
            item("Spotify", minor: 5_990, freq: .monthly, due: dueA),
        ]
        let groups = svc.duplicateSubscriptions(items: items)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.items.count, 2)
        XCTAssertEqual(groups.first?.combinedAnnualCost.amountMinor, 4_990 * 12 * 2)
    }

    func testDuplicatesAreCurrencyScoped() {
        let due = date(2026, 6, 5)
        let items = [
            item("Cloud", minor: 999, currency: .usd, due: due),
            item("Cloud", minor: 990, currency: .omr, due: due),   // same name, different currency → NOT a dup
        ]
        XCTAssertTrue(svc.duplicateSubscriptions(items: items).isEmpty)
    }

    // MARK: - 34 Annual projection

    func testAnnualProjectionAnnualizesEachFrequency() {
        let due = date(2026, 6, 5)
        let items = [
            item("Weekly", minor: 1_000, freq: .weekly, due: due),       // ×52 = 52_000
            item("Monthly", minor: 5_000, freq: .monthly, due: due),     // ×12 = 60_000
            item("Yearly", minor: 100_000, freq: .yearly, due: due),     // ×1  = 100_000
            item("Income", minor: 450_000, freq: .monthly, direction: .credit, due: due),  // excluded
        ]
        let proj = svc.annualProjection(items: items)
        XCTAssertEqual(proj.count, 1)
        XCTAssertEqual(proj.first?.total.amountMinor, 52_000 + 60_000 + 100_000)
        XCTAssertEqual(proj.first?.breakdown.first?.name, "Yearly", "largest annual cost first")
    }

    func testAnnualProjectionKeepsCurrenciesSeparate() {
        let due = date(2026, 6, 5)
        let proj = svc.annualProjection(items: [
            item("OMR", minor: 1_000, currency: .omr, freq: .monthly, due: due),
            item("USD", minor: 999, currency: .usd, freq: .monthly, due: due),
        ])
        XCTAssertEqual(proj.map(\.currency.code), ["OMR", "USD"])
    }

    // MARK: - 35 Cancellation checklist

    func testCancellationChecklistOrderedAndKeyed() {
        let monthly = item("Netflix", minor: 4_990, freq: .monthly, due: date(2026, 6, 5))
        let steps = svc.cancellationChecklist(for: monthly)
        XCTAssertEqual(steps.map(\.order), Array(0..<steps.count))
        XCTAssertEqual(steps.first?.titleKey, "bills.cancel.step.locateAccount")
        XCTAssertEqual(steps.last?.titleKey, "bills.cancel.step.markInactive")
    }

    func testCancellationChecklistAddsRenewalStepForYearly() {
        let yearly = item("Insurance", minor: 200_000, freq: .yearly, due: date(2026, 6, 5))
        let monthly = item("Netflix", minor: 4_990, freq: .monthly, due: date(2026, 6, 5))
        XCTAssertTrue(svc.cancellationChecklist(for: yearly).contains { $0.titleKey == "bills.cancel.step.beforeRenewal" })
        XCTAssertFalse(svc.cancellationChecklist(for: monthly).contains { $0.titleKey == "bills.cancel.step.beforeRenewal" })
    }

    // MARK: - 36 Utility usage trend

    func testUtilityUsageTrendRisingWithZeroFilledGaps() {
        let txns = [
            tx("OEDC", 10_000, date(2026, 1, 15)),
            tx("OEDC", 12_000, date(2026, 2, 15)),
            // Mar gap → zero-filled
            tx("OEDC", 30_000, date(2026, 4, 15)),
            tx("OEDC", 32_000, date(2026, 5, 15)),
        ]
        let trend = svc.utilityUsageTrend(merchant: "OEDC", currency: .omr, transactions: txns, period: .monthly)
        XCTAssertEqual(trend.points.count, 5, "Jan..May contiguous incl. zero-filled March")
        XCTAssertEqual(trend.points[2].amount.amountMinor, 0, "March is a zero gap")
        XCTAssertEqual(trend.direction, .rising)
    }

    func testUtilityUsageTrendFlatWithinBand() {
        let txns = [
            tx("Water", 10_000, date(2026, 1, 15)),
            tx("Water", 10_100, date(2026, 2, 15)),
        ]
        let trend = svc.utilityUsageTrend(merchant: "Water", currency: .omr, transactions: txns)
        XCTAssertEqual(trend.direction, .flat)
        XCTAssertEqual(trend.average.amountMinor, 10_050)
    }

    // MARK: - 37 Bill vs expected variance

    func testBillVarianceDetectsOvercharge() {
        let due = date(2026, 6, 5)
        let netflix = item("Netflix", minor: 4_990, freq: .monthly, due: due)
        let txns = [tx("Netflix", 5_990, date(2026, 6, 4))]   // billed 1.000 more, within 7-day window
        let variances = svc.billVariances(items: [netflix], transactions: txns)
        XCTAssertEqual(variances.count, 1)
        XCTAssertEqual(variances.first?.deltaMinor, 1_000)
        XCTAssertTrue(variances.first!.isOvercharge)
    }

    func testBillVarianceIgnoresMatchOutsideWindowAndExactMatch() {
        let due = date(2026, 6, 5)
        let exact = item("Spotify", minor: 5_990, freq: .monthly, due: due)
        let farOff = item("Gym", minor: 10_000, freq: .monthly, due: due)
        let txns = [
            tx("Spotify", 5_990, date(2026, 6, 5)),   // exact → no variance
            tx("Gym", 99_999, date(2026, 5, 1)),      // outside ±7 days → ignored
        ]
        XCTAssertTrue(svc.billVariances(items: [exact, farOff], transactions: txns).isEmpty)
    }

    // MARK: - Helpers

    func testAnnualCostMultipliers() {
        let due = date(2026, 6, 5)
        XCTAssertEqual(BillIntelligenceService.annualCost(of: item("w", minor: 100, freq: .weekly, due: due)).amountMinor, 5_200)
        XCTAssertEqual(BillIntelligenceService.annualCost(of: item("b", minor: 100, freq: .biweekly, due: due)).amountMinor, 2_600)
        XCTAssertEqual(BillIntelligenceService.annualCost(of: item("q", minor: 100, freq: .quarterly, due: due)).amountMinor, 400)
    }

    func testNormalizeCollapsesWhitespaceAndCase() {
        XCTAssertEqual(BillIntelligenceService.defaultNormalize("  Net   FLIX  "), "net flix")
    }
}
