// S15 — the liability form's pure draft/validation logic (extracted so loan-save is testable without UI).
// Covers the real repro (grouping separators broke Money parsing), the blank-remaining default, and the
// inline validation reasons that explain a disabled Save.
import XCTest
@testable import Ghawazi

final class LiabilityDraftTests: XCTestCase {

    private func draft(name: String = "Car loan", type: LiabilityType = .loan, currency: Currency = .omr,
                       total: String = "5000", remaining: String = "",
                       statementDay: String = "", dueDay: String = "",
                       existing: Liability? = nil) -> LiabilityDraft {
        LiabilityDraft(existing: existing, name: name, type: type, currency: currency,
                       totalText: total, remainingText: remaining,
                       statementDayText: statementDay, dueDayText: dueDay)
    }

    func testCleanLoanIsValidAndBuilds() {
        let d = draft()
        XCTAssertTrue(d.isValid)
        guard case .success(let liability) = d.makeLiability() else { return XCTFail("expected success") }
        XCTAssertEqual(liability.totalAmount.amountMinor, 5_000_000)
        XCTAssertEqual(liability.remainingAmount.amountMinor, 5_000_000)   // blank → defaults to total
        XCTAssertEqual(liability.type, .loan)
    }

    func testGroupingSeparatorTotalParses() {
        // The actual S15 repro: a thousands separator used to make build() return nil → Save stayed off.
        for entered in ["5,000", "5 000", "5,000.000"] {
            let d = draft(total: entered)
            XCTAssertTrue(d.isValid, "‘\(entered)’ should parse")
            guard case .success(let liability) = d.makeLiability() else { return XCTFail("‘\(entered)’") }
            XCTAssertEqual(liability.totalAmount.amountMinor, 5_000_000, "‘\(entered)’")
        }
    }

    func testArabicIndicDigitsParse() {
        let d = draft(total: "٥٠٠٠")   // Eastern Arabic-Indic 5000
        XCTAssertTrue(d.isValid)
        guard case .success(let liability) = d.makeLiability() else { return XCTFail("arabic digits") }
        XCTAssertEqual(liability.totalAmount.amountMinor, 5_000_000)
    }

    func testBlankRemainingDefaultsToTotal() {
        guard case .success(let liability) = draft(total: "1200", remaining: "").makeLiability() else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(liability.remainingAmount.amountMinor, liability.totalAmount.amountMinor)
    }

    func testRemainingExceedingTotalIsInvalidWithReason() {
        let d = draft(total: "1000", remaining: "2000")
        XCTAssertFalse(d.isValid)
        XCTAssertEqual(d.validationError, .remainingExceedsTotal)
    }

    func testBlankNameIsInvalid() {
        XCTAssertEqual(draft(name: "   ").validationError, .missingName)
    }

    func testZeroOrBlankTotalIsInvalid() {
        XCTAssertEqual(draft(total: "0").validationError, .nonPositiveTotal)
        XCTAssertEqual(draft(total: "").validationError, .invalidTotal)
    }

    func testCreditCardDayClampingAndNonCardOmitsDays() {
        guard case .success(let card) = draft(type: .creditCard, statementDay: "40", dueDay: "15").makeLiability() else {
            return XCTFail("card")
        }
        XCTAssertEqual(card.statementDay, 28)   // clamped 1...28
        XCTAssertEqual(card.dueDay, 15)
        guard case .success(let loan) = draft(type: .loan, statementDay: "10", dueDay: "10").makeLiability() else {
            return XCTFail("loan")
        }
        XCTAssertNil(loan.statementDay, "non-card omits statement/due day")
        XCTAssertNil(loan.dueDay)
    }

    func testEditPreservesIdSettledCreatedAt() {
        let original = Liability(id: UUID(), accountId: nil, name: "Old", type: .loan,
                                 totalAmount: Money(amountMinor: 3_000_000, currency: .omr),
                                 remainingAmount: Money(amountMinor: 1_000_000, currency: .omr),
                                 dueDate: nil, isSettled: true,
                                 createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let d = draft(name: "New name", total: "3000", remaining: "500", existing: original)
        guard case .success(let edited) = d.makeLiability() else { return XCTFail("edit") }
        XCTAssertEqual(edited.id, original.id)
        XCTAssertTrue(edited.isSettled)
        XCTAssertEqual(edited.createdAt, original.createdAt)
        XCTAssertEqual(edited.name, "New name")
    }
}
