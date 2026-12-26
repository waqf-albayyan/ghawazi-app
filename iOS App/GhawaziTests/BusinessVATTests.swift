// 121 / 122 / 124 — pure-logic tests for the FB2 business set:
//   • 121 personal/business scope filtering (TransactionScope / ScopeFilter over the isBusiness flag),
//   • 122 exact integer VAT math + per-period VAT summary (VATCalculator / VATSummary),
//   • 124 deterministic CSV expense-report export (ExpenseReportBuilder).
// All offline, no I/O, no Doubles for money.
import XCTest
@testable import Ghawazi

final class BusinessVATTests: XCTestCase {

    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }

    private func tx(_ minor: Int64, _ dir: TransactionDirection, _ date: Date,
                    business: Bool = true, merchant: String? = nil,
                    category: UUID? = nil, note: String? = nil, excluded: Bool = false) -> Transaction {
        Transaction(accountId: UUID(), amount: Money(amountMinor: minor, currency: .omr),
                    direction: dir, date: date, merchantName: merchant, categoryId: category,
                    note: note, excludedFromReports: excluded, isBusiness: business)
    }

    // MARK: - 121 scope

    func testUntaggedReadsAsPersonal() {
        let t = tx(1_000, .debit, date(2026, 1, 1), business: false)
        XCTAssertEqual(t.effectiveScope, .personal)
        XCTAssertFalse(t.isBusiness)
    }

    func testBusinessFlagReadsAsBusinessScope() {
        let t = tx(1_000, .debit, date(2026, 1, 1), business: true)
        XCTAssertEqual(t.effectiveScope, .business)
        XCTAssertTrue(t.effectiveScope.isBusiness)
    }

    func testScopeFilterBusinessAndPersonal() {
        let txns = [
            tx(1_000, .debit, date(2026, 1, 1), business: true),
            tx(2_000, .debit, date(2026, 1, 2), business: false),
            tx(3_000, .debit, date(2026, 1, 3), business: false),
        ]
        let business = ScopeFilter().business(txns)
        XCTAssertEqual(business.count, 1)
        XCTAssertEqual(business.first?.amount.amountMinor, 1_000)
        XCTAssertEqual(ScopeFilter().personal(txns).count, 2)
        XCTAssertEqual(ScopeFilter().filter(txns, scope: .business).count, 1)
    }

    func testScopeLocalizedNamesBilingual() {
        XCTAssertEqual(TransactionScope.business.localizedName(locale: Locale(identifier: "en")), "Business")
        XCTAssertEqual(TransactionScope.personal.localizedName(locale: Locale(identifier: "en")), "Personal")
        let arB = TransactionScope.business.localizedName(locale: Locale(identifier: "ar"))
        let arP = TransactionScope.personal.localizedName(locale: Locale(identifier: "ar"))
        XCTAssertFalse(arB.isEmpty)
        XCTAssertNotEqual(arB, arP)
    }

    // MARK: - 122 VAT exactness

    func testExtractInclusiveSplitIsExact() {
        let vat = VATCalculator()
        let b = vat.extractingVAT(fromGross: Money(amountMinor: 105_000, currency: .omr))   // 5%
        XCTAssertEqual(b.net.amountMinor, 100_000)
        XCTAssertEqual(b.vat.amountMinor, 5_000)
        XCTAssertEqual(b.net.amountMinor + b.vat.amountMinor, b.gross.amountMinor)
    }

    func testExtractInclusiveRoundsAndStaysExact() {
        let vat = VATCalculator()
        // 1.000 OMR gross inclusive: net = round(1000*10000/10500) = round(952.38) = 952, vat = 48.
        let b = vat.extractingVAT(fromGross: Money(amountMinor: 1_000, currency: .omr))
        XCTAssertEqual(b.net.amountMinor, 952)
        XCTAssertEqual(b.vat.amountMinor, 48)
        XCTAssertEqual(b.net.amountMinor + b.vat.amountMinor, 1_000)   // never loses a baisa
    }

    func testAddExclusiveHalfUp() {
        let vat = VATCalculator()
        let b = vat.addingVAT(toNet: Money(amountMinor: 100_000, currency: .omr))
        XCTAssertEqual(b.vat.amountMinor, 5_000)
        XCTAssertEqual(b.gross.amountMinor, 105_000)
        // net 1.250 → vat = round(1250*500/10000) = round(62.5) = 63 (half up).
        let b2 = vat.addingVAT(toNet: Money(amountMinor: 1_250, currency: .omr))
        XCTAssertEqual(b2.vat.amountMinor, 63)
    }

    func testZeroRateHasNoVAT() {
        let vat = VATCalculator()
        let b = vat.extractingVAT(fromGross: Money(amountMinor: 7_777, currency: .omr), rate: .zero)
        XCTAssertEqual(b.vat.amountMinor, 0)
        XCTAssertEqual(b.net.amountMinor, 7_777)
        XCTAssertEqual(b.gross.amountMinor, 7_777)
    }

    func testVATRatePercentConversion() {
        XCTAssertEqual(VATRate(percent: 5).basisPoints, 500)
        XCTAssertEqual(VATRate(percent: 2.5).basisPoints, 250)
        XCTAssertEqual(VATRate.omanStandard.percent, 5.0, accuracy: 0.0001)
    }

    // MARK: - M-08: extreme amounts must not trap, and the split invariant must survive

    func testExtractVATFromInt64MaxGrossDoesNotTrapAndStaysExact() {
        let vat = VATCalculator()
        // `gross × 10_000` overflows Int64 — the FX-12 path recomputes it in 128 bits.
        let b = vat.extractingVAT(fromGross: Money(amountMinor: Int64.max, currency: .omr))
        XCTAssertEqual(b.net.amountMinor + b.vat.amountMinor, b.gross.amountMinor,
                       "net + vat == gross must hold even through the 128-bit path")
        XCTAssertEqual(b.gross.amountMinor, Int64.max)
        XCTAssertGreaterThan(b.net.amountMinor, 0)
        XCTAssertGreaterThan(b.vat.amountMinor, 0)
        // Exact expectation: round(Int64.max × 10000 / 10500) — remainder 7000 > 5250 rounds up.
        XCTAssertEqual(b.net.amountMinor, 8_784_163_844_623_596_007)
    }

    func testAddVATToHugeNetDoesNotTrap() {
        let vat = VATCalculator()
        // `net × 500` overflows for net > Int64.max/500; the vat itself fits, the gross saturates.
        let b = vat.addingVAT(toNet: Money(amountMinor: Int64.max, currency: .omr))
        XCTAssertEqual(b.vat.amountMinor, 461_168_601_842_738_790, "round(Int64.max × 500 / 10000)")
        XCTAssertEqual(b.gross.amountMinor, Int64.max, "gross saturates instead of trapping")
    }

    func testVATDividerHandlesInt64MinWithoutTrap() {
        // Swift.abs(Int64.min) used to trap inside divideRoundingHalfUp.
        XCTAssertEqual(VATCalculator.divideRoundingHalfUp(Int64.min, 10_000), -922_337_203_685_478,
                       "round(-Int64.min / 10000), half-up on magnitude")
    }

    func testVATInvariantsPreservedAcrossOrdinaryRange() {
        let vat = VATCalculator()
        // The refactored math must be bit-identical to the old behavior over normal values.
        for gross in [1 as Int64, 7, 952, 1_000, 10_500, 105_000, 999_999_999] {
            let b = vat.extractingVAT(fromGross: Money(amountMinor: gross, currency: .omr))
            XCTAssertEqual(b.net.amountMinor + b.vat.amountMinor, gross)
            let legacyNet = (gross * 10_000 + 10_500 / 2) / 10_500   // the old unguarded formula
            XCTAssertEqual(b.net.amountMinor, legacyNet, "gross \(gross): rounding must be unchanged")
        }
    }

    func testVATSummaryOverBusinessTransactions() {
        let vat = VATCalculator()
        let txns = [
            tx(105_000, .credit, date(2026, 3, 1), business: true),   // sale, output VAT 5.000
            tx(52_500,  .debit,  date(2026, 3, 2), business: true),   // purchase, input VAT 2.500
            tx(99_999,  .debit,  date(2026, 3, 3), business: false),  // excluded (personal)
        ]
        let s = vat.summary(currency: .omr, transactions: txns)
        XCTAssertEqual(s.outputVAT.amountMinor, 5_000)
        XCTAssertEqual(s.inputVAT.amountMinor, 2_500)
        XCTAssertEqual(s.netVAT.amountMinor, 2_500)
        XCTAssertEqual(s.transactionCount, 2)
        XCTAssertFalse(s.isEmpty)
    }

    func testVATSummaryExcludesExcludedFromReports() {
        let vat = VATCalculator()
        let txns = [
            tx(105_000, .credit, date(2026, 3, 1), business: true),                 // counted
            tx(52_500,  .debit,  date(2026, 3, 2), business: true, excluded: true),  // excluded → dropped
        ]
        let s = vat.summary(currency: .omr, transactions: txns)
        XCTAssertEqual(s.outputVAT.amountMinor, 5_000)
        XCTAssertEqual(s.inputVAT.amountMinor, 0, "An excluded business purchase must not feed input VAT.")
        XCTAssertEqual(s.transactionCount, 1)
    }

    func testVATSummaryRefundPosition() {
        let vat = VATCalculator()
        let txns = [
            tx(10_500,  .credit, date(2026, 3, 1), business: true),   // output VAT 500
            tx(210_000, .debit,  date(2026, 3, 2), business: true),   // input VAT 10_000
        ]
        let s = vat.summary(currency: .omr, transactions: txns)
        XCTAssertEqual(s.netVAT.amountMinor, 500 - 10_000)            // refundable (negative)
    }

    func testVATSummaryRespectsDateRangeAndCurrency() {
        let vat = VATCalculator()
        let usdTx = Transaction(accountId: UUID(), amount: Money(amountMinor: 105_000, currency: .usd),
                                direction: .credit, date: date(2026, 3, 1), isBusiness: true)
        let txns = [
            tx(105_000, .credit, date(2026, 3, 1), business: true),   // in range, OMR
            tx(105_000, .credit, date(2026, 1, 1), business: true),   // out of range
            usdTx,                                                    // wrong currency
        ]
        let range = date(2026, 2, 1)...date(2026, 4, 1)
        let s = vat.summary(currency: .omr, transactions: txns, in: range)
        XCTAssertEqual(s.transactionCount, 1)
        XCTAssertEqual(s.outputVAT.amountMinor, 5_000)
    }

    // MARK: - 124 expense-report export

    func testExpenseReportBuildsBusinessDebitsOnly() {
        let builder = ExpenseReportBuilder()
        let txns = [
            tx(105_000, .debit, date(2026, 5, 2), business: true, merchant: "Tools"),
            tx(52_500,  .debit, date(2026, 5, 1), business: true, merchant: "Fuel"),
            tx(10_000,  .debit, date(2026, 5, 3), business: false, merchant: "Lunch"),  // excluded
            tx(50_000,  .credit, date(2026, 5, 4), business: true, merchant: "Sale"),   // income, not a line
        ]
        let range = date(2026, 5, 1)...date(2026, 5, 31)
        let report = builder.build(currency: .omr, transactions: txns, in: range)
        XCTAssertEqual(report.lines.count, 2)
        // Sorted oldest first: Fuel (May 1) before Tools (May 2).
        XCTAssertEqual(report.lines.first?.payee, "Fuel")
        XCTAssertEqual(report.lines.last?.payee, "Tools")
        // Totals: gross 157.500, vat = 2.500 (Fuel) + 5.000 (Tools) = 7.500.
        XCTAssertEqual(report.totalGrossMinor, 157_500)
        XCTAssertEqual(report.totalVATMinor, 7_500)
        XCTAssertEqual(report.totalIncomeMinor, 50_000)
    }

    func testExpenseReportExcludesExcludedFromReports() {
        let builder = ExpenseReportBuilder()
        let txns = [
            tx(105_000, .debit, date(2026, 5, 2), business: true, merchant: "Tools"),
            tx(52_500,  .debit, date(2026, 5, 1), business: true, merchant: "Fuel", excluded: true), // dropped
            tx(50_000,  .credit, date(2026, 5, 4), business: true, merchant: "Sale", excluded: true), // dropped income
        ]
        let range = date(2026, 5, 1)...date(2026, 5, 31)
        let report = builder.build(currency: .omr, transactions: txns, in: range)
        XCTAssertEqual(report.lines.count, 1, "An excluded expense must not appear as a line.")
        XCTAssertEqual(report.lines.first?.payee, "Tools")
        XCTAssertEqual(report.totalGrossMinor, 105_000)
        XCTAssertEqual(report.totalIncomeMinor, 0, "An excluded credit must not feed business income.")
    }

    func testFreelanceIncomeExcludesExcludedFromReports() {
        let svc = FreelanceIncomeService()
        let txns = [
            tx(100_000, .credit, date(2026, 5, 1), business: true, merchant: "Client A"),
            tx(40_000,  .credit, date(2026, 5, 2), business: true, merchant: "Client B", excluded: true),
        ]
        let summary = svc.summary(currency: .omr, transactions: txns)
        XCTAssertEqual(summary.total.amountMinor, 100_000,
                       "An excluded business credit must not count toward freelance income.")
        XCTAssertEqual(summary.count, 1)
    }

    func testExpenseReportCSVIsDeterministic() {
        let builder = ExpenseReportBuilder()
        let catId = UUID()
        let txns = [
            tx(105_000, .debit, date(2026, 5, 2), business: true, merchant: "Acme, Inc", category: catId),
        ]
        let range = date(2026, 5, 1)...date(2026, 5, 31)
        let report = builder.build(currency: .omr, transactions: txns, in: range,
                                   categoryName: { $0 == catId ? "Supplies" : nil })
        let csv = builder.csv(report)
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        XCTAssertEqual(lines.first, "date,type,payee,category,net,vat,gross,currency")
        XCTAssertTrue(csv.contains("\"Acme, Inc\""))   // comma-bearing payee is quoted
        XCTAssertTrue(csv.contains("Supplies"))
        XCTAssertTrue(csv.contains("expense"))
        // Footer TOTAL row with the gross 105.000.
        XCTAssertTrue(lines.last!.hasPrefix("TOTAL"))
        XCTAssertTrue(lines.last!.contains("105.000"))
    }

    func testEmptyExpenseReport() {
        let builder = ExpenseReportBuilder()
        let range = date(2026, 5, 1)...date(2026, 5, 31)
        let report = builder.build(currency: .omr, transactions: [], in: range)
        XCTAssertTrue(report.isEmpty)
        // CSV still has a header + a (zeroed) TOTAL footer.
        let lines = builder.csv(report).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "date,type,payee,category,net,vat,gross,currency")
        XCTAssertTrue(lines.last!.hasPrefix("TOTAL"))
    }

    // MARK: - FEAT-157 — quarterly VAT filing (5-box)

    // Pin the calendar so quarter boundaries line up with the `date(...)` helper (mid-day, mid-quarter
    // dates keep small tz offsets from crossing a boundary).
    private var filingTZ: TimeZone { ReportingService.reportCalendar.timeZone }

    func testFilingPeriodsAreFourLabeledQuarters() {
        let reports = VATCalculator().filingPeriodReports(year: 2026, currency: .omr, transactions: [], timeZone: filingTZ)
        XCTAssertEqual(reports.map { $0.period.label }, ["Q1 2026", "Q2 2026", "Q3 2026", "Q4 2026"])
    }

    func testFiveBoxReturnEmbeddedStandardRate() {
        // Gross 105.000 sale → net 100.000 + output 5.000; gross 52.500 purchase → net 50.000 + input 2.500.
        let txns = [
            tx(105_000, .credit, date(2026, 5, 15)),
            tx(52_500, .debit, date(2026, 5, 20)),
        ]
        let q2 = VATFilingPeriod.quarters(of: 2026, timeZone: filingTZ)[1]
        let ret = VATCalculator().makeReturn(for: q2, currency: .omr, transactions: txns)
        XCTAssertEqual(ret.netSales.amountMinor, 100_000)
        XCTAssertEqual(ret.outputVAT.amountMinor, 5_000)
        XCTAssertEqual(ret.netPurchases.amountMinor, 50_000)
        XCTAssertEqual(ret.inputVAT.amountMinor, 2_500)
        XCTAssertEqual(ret.netPayable.amountMinor, 2_500, "output 5.000 − input 2.500")
    }

    func testQuarterBoundaryIsolatesTransactions() {
        let txns = [tx(105_000, .credit, date(2026, 2, 10))]   // Q1
        let vat = VATCalculator()
        let q1 = VATFilingPeriod.quarters(of: 2026, timeZone: filingTZ)[0]
        let q2 = VATFilingPeriod.quarters(of: 2026, timeZone: filingTZ)[1]
        XCTAssertEqual(vat.makeReturn(for: q1, currency: .omr, transactions: txns).outputVAT.amountMinor, 5_000)
        XCTAssertEqual(vat.makeReturn(for: q2, currency: .omr, transactions: txns).outputVAT.amountMinor, 0)
    }

    func testFilingIgnoresPersonalAndExcludedTransactions() {
        let q2 = VATFilingPeriod.quarters(of: 2026, timeZone: filingTZ)[1]
        let txns = [
            tx(105_000, .credit, date(2026, 5, 15), business: false),   // personal
            tx(105_000, .credit, date(2026, 5, 15), excluded: true),    // excluded from reports
        ]
        let ret = VATCalculator().makeReturn(for: q2, currency: .omr, transactions: txns)
        XCTAssertEqual(ret.outputVAT.amountMinor, 0)
        XCTAssertEqual(ret.netSales.amountMinor, 0)
    }

    func testVATReturnCSVHasAllFiveBoxes() {
        let q1 = VATFilingPeriod.quarters(of: 2026, timeZone: filingTZ)[0]
        let ret = VATCalculator().makeReturn(for: q1, currency: .omr, transactions: [tx(105_000, .credit, date(2026, 1, 15))])
        let lines = ret.csvString.split(separator: "\n")
        XCTAssertEqual(lines.first, "Box,Description,Amount")
        XCTAssertEqual(lines.count, 6, "header + 5 statutory boxes")
        XCTAssertTrue(ret.csvString.contains("5.000"), "output VAT 5.000 appears")
    }

    func testDeclinedBusinessRowsNeverContributeToVAT() {
        let period = VATFilingPeriod.quarters(of: 2026, timeZone: TimeZone(identifier: "Asia/Muscat")!)[0]
        var declinedDebit = tx(105_000, .debit, date(2026, 3, 2))
        declinedDebit.status = .declined
        var declinedCredit = tx(210_000, .credit, date(2026, 3, 3))
        declinedCredit.status = .declined
        var reversedCredit = tx(21_000, .credit, date(2026, 3, 4))
        reversedCredit.status = .reversed
        let rows = [tx(52_500, .debit, date(2026, 3, 1)), reversedCredit,
                    declinedDebit, declinedCredit]
        let calculator = VATCalculator()
        let summary = calculator.summary(currency: .omr, transactions: rows)
        let treatment = calculator.treatmentSummary(currency: .omr, transactions: rows)
        let filing = calculator.makeReturn(for: period, currency: .omr, transactions: rows)
        let expense = ExpenseReportBuilder().build(currency: .omr, transactions: rows)
        XCTAssertEqual(summary.transactionCount, 2)
        XCTAssertEqual(summary.inputVAT.amountMinor, 2_500)
        XCTAssertEqual(summary.outputVAT.amountMinor, 1_000)
        XCTAssertEqual(treatment.inputVAT.amountMinor, summary.inputVAT.amountMinor)
        XCTAssertEqual(treatment.outputVAT.amountMinor, summary.outputVAT.amountMinor)
        XCTAssertEqual(filing.inputVAT.amountMinor, summary.inputVAT.amountMinor)
        XCTAssertEqual(filing.outputVAT.amountMinor, summary.outputVAT.amountMinor)
        XCTAssertEqual(expense.totalVATMinor, summary.inputVAT.amountMinor)
    }

}
