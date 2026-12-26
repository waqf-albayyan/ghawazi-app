// Pure decision logic for proactive alerts (items 54–60). No notification center, no UI — just the
// thresholds, so every rule is verified deterministically over integer minor units.
import XCTest
@testable import Ghawazi

final class NotificationDecisionEngineTests: XCTestCase {

    private let engine = NotificationDecisionEngine()
    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }
    private func debit(_ minor: Int64, currency: Currency = .omr, merchant: String? = nil, _ d: Date? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: currency),
                    direction: .debit, date: d ?? date(2026, 6, 20), merchantName: merchant)
    }
    private func credit(_ minor: Int64, currency: Currency = .omr, _ d: Date? = nil) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: currency),
                    direction: .credit, date: d ?? date(2026, 6, 25))
    }

    // MARK: - 54 Large-transaction

    func testLargeTransactionFiresAtOrAboveThreshold() {
        let threshold = Money(amountMinor: 100_000, currency: .omr)   // OMR 100.000 (3-decimal)
        XCTAssertNotNil(engine.largeTransaction(for: debit(100_000), threshold: threshold))
        XCTAssertNotNil(engine.largeTransaction(for: debit(250_000), threshold: threshold))
        XCTAssertNil(engine.largeTransaction(for: debit(99_999), threshold: threshold))
    }

    func testLargeTransactionIgnoresCreditsAndOtherCurrencies() {
        let threshold = Money(amountMinor: 100_000, currency: .omr)
        XCTAssertNil(engine.largeTransaction(for: credit(500_000), threshold: threshold))
        let usd = Currency(code: "USD")
        XCTAssertNil(engine.largeTransaction(for: debit(500_000, currency: usd), threshold: threshold))
    }

    func testLargeTransactionThresholdIsPerCurrencyScale() {
        // OMR 0.100 (100 minor) must NOT be treated like USD 1.00 — distinct currencies, no FX.
        let omrThreshold = Money(amountMinor: 100, currency: .omr)        // 0.100 OMR
        XCTAssertNotNil(engine.largeTransaction(for: debit(150, currency: .omr), threshold: omrThreshold))
    }

    // MARK: - 55 Unusual-spend

    func testUnusualSpendNeedsMinimumHistory() {
        let history = (0..<3).map { _ in debit(1_000) }
        XCTAssertNil(engine.unusualSpend(for: debit(50_000), history: history, minimumHistory: 5))
    }

    func testUnusualSpendFiresAboveMultipleOfMean() {
        let history = (0..<5).map { _ in debit(1_000) }   // mean 1.000
        XCTAssertNotNil(engine.unusualSpend(for: debit(4_000), history: history, multiplier: 3))   // 4 > 3×
        XCTAssertNil(engine.unusualSpend(for: debit(3_000), history: history, multiplier: 3))      // 3 == 3×, not >
    }

    func testUnusualSpendOnlyComparesSameCurrency() {
        let usd = Currency(code: "USD")
        let history = (0..<5).map { _ in debit(1_000, currency: .omr) }   // OMR history only
        // A big USD debit has no USD baseline → suppressed (no cross-currency comparison).
        XCTAssertNil(engine.unusualSpend(for: debit(999_999, currency: usd), history: history))
    }

    // MARK: - 56 Spend digest

    func testDigestOffYieldsNothing() {
        XCTAssertTrue(engine.spendDigest(debits: [debit(1_000)], cadence: .off, periodToken: "2026-06-20").isEmpty)
    }

    func testDigestSumsPerCurrencyLargestFirst() {
        let usd = Currency(code: "USD")
        let txns = [debit(10_000, currency: .omr), debit(5_000, currency: .omr), debit(2_000, currency: usd)]
        let out = engine.spendDigest(debits: txns, cadence: .daily, periodToken: "2026-06-20")
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out.first?.bodyArguments.first, Money(amountMinor: 15_000, currency: .omr).displayString(showCode: true))
        XCTAssertEqual(out.first?.bodyArguments.last, "2")   // count
    }

    func testDigestIdsAreStablePerPeriodAndCurrency() {
        let a = engine.spendDigest(debits: [debit(1_000)], cadence: .weekly, periodToken: "2026-W25")
        let b = engine.spendDigest(debits: [debit(2_000)], cadence: .weekly, periodToken: "2026-W25")
        XCTAssertEqual(a.first?.id, b.first?.id)   // same period+currency → same id (no double-fire)
    }

    // MARK: - 57 Salary-received

    func testSalaryWithinToleranceConfirms() {
        let expected = Money(amountMinor: 1_000_000, currency: .omr)   // OMR 1000.000
        XCTAssertNotNil(engine.salaryReceived(for: credit(1_000_000), expected: expected, tolerance: 0.10))
        XCTAssertNotNil(engine.salaryReceived(for: credit(950_000), expected: expected, tolerance: 0.10))
        XCTAssertNil(engine.salaryReceived(for: credit(500_000), expected: expected, tolerance: 0.10))
    }

    func testSalaryFallsBackToFloorWhenNoExpectation() {
        let floor = Money(amountMinor: 300_000, currency: .omr)
        XCTAssertNotNil(engine.salaryReceived(for: credit(500_000), expected: nil, minimumSalary: floor))
        XCTAssertNil(engine.salaryReceived(for: credit(100_000), expected: nil, minimumSalary: floor))
        // No expectation and no floor → never confirms (not enough deterministic signal).
        XCTAssertNil(engine.salaryReceived(for: credit(500_000), expected: nil, minimumSalary: nil))
    }

    func testSalaryIgnoresDebits() {
        let expected = Money(amountMinor: 1_000_000, currency: .omr)
        XCTAssertNil(engine.salaryReceived(for: debit(1_000_000), expected: expected))
    }

    // MARK: - 58 Planned-payment reminders

    func testPlannedRemindersWithinLeadWindow() {
        let now = date(2026, 6, 20)
        let payments = [
            NotificationDecisionEngine.PlannedPayment(id: "rent", dueDate: date(2026, 6, 21),
                                                      amount: Money(amountMinor: 300_000, currency: .omr), name: "Rent"),
            NotificationDecisionEngine.PlannedPayment(id: "gym", dueDate: date(2026, 6, 28),
                                                      amount: Money(amountMinor: 20_000, currency: .omr), name: "Gym"),
            NotificationDecisionEngine.PlannedPayment(id: "past", dueDate: date(2026, 6, 10),
                                                      amount: Money(amountMinor: 5_000, currency: .omr), name: "Old"),
        ]
        let out = engine.plannedPaymentReminders(payments: payments, now: now, leadDays: 2)
        XCTAssertEqual(out.count, 1)                 // only Rent (within 2 days, not past, not the far gym)
        XCTAssertEqual(out.first?.id, "planned.rent")
    }

    // MARK: - 59 Review-queue nudge

    func testReviewNudgeThreshold() {
        XCTAssertNil(engine.reviewQueueNudge(pendingCount: 2, threshold: 3))
        XCTAssertNotNil(engine.reviewQueueNudge(pendingCount: 3, threshold: 3))
    }

    // MARK: - 60 Duplicate-detected

    func testDuplicateDecisionCarriesAmountAndMerchant() {
        let tx = debit(12_500, merchant: "Lulu")
        let decision = engine.duplicateDetected(skipped: tx)
        XCTAssertEqual(decision.kind, .duplicateDetected)
        XCTAssertEqual(decision.bodyArguments.last, "Lulu")
    }
}
