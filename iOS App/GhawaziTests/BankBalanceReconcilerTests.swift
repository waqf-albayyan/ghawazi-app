// Bank-balance-supersedes-ledger (founder requirement, 2026-07-31): pure tests for
// `BankBalanceReconciler.evaluate`/`isEligible`. Synthetic messages only — no fixture reuse.
import XCTest
@testable import Ghawazi

final class BankBalanceReconcilerTests: XCTestCase {

    private func at(_ t: TimeInterval) -> Date { Date(timeIntervalSince1970: t) }
    private func account(type: AccountType = .debit, currency: Currency = .omr) -> Account {
        Account(name: "Test", type: type, currency: currency)
    }

    // MARK: - Agree / disagree

    func testAgreeingBalanceProducesNoAlert() {
        let acct = account()
        // Prior 100.000 OMR, a 5.000 debit ⇒ expected 95.000. The bank agrees.
        let result = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(1000)),
            amount: Money(amountMinor: 5_000, currency: .omr),
            direction: .debit,
            bankBalance: Money(amountMinor: 95_000, currency: .omr),
            messageDate: at(2000)
        )
        XCTAssertNil(result, "matching balances must produce no adjustment")
    }

    func testDisagreeingBalanceProducesAlertWithCorrectSignedDelta() {
        let acct = account()
        // Expected 95.000, bank says 80.000 ⇒ an extra 15.000 left the account the app never tracked.
        let alert = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(1000)),
            amount: Money(amountMinor: 5_000, currency: .omr),
            direction: .debit,
            bankBalance: Money(amountMinor: 80_000, currency: .omr),
            messageDate: at(2000)
        )
        guard let alert else { return XCTFail("expected an adjustment alert") }
        XCTAssertEqual(alert.deltaMinor, -15_000)
        XCTAssertFalse(alert.moneyArrived)
        XCTAssertEqual(alert.delta.amountMinor, 15_000, "delta magnitude is always non-negative")
        XCTAssertEqual(alert.newBalanceMinor, 80_000, "the bank's number wins")
        XCTAssertEqual(alert.currencyCode, "OMR")
        XCTAssertEqual(alert.messageDate, at(2000))
    }

    func testMoneyArrivedDirection() {
        let acct = account()
        // Expected 105.000 (a 5.000 credit on top of 100.000), bank says 130.000 ⇒ +25.000 arrived untracked.
        let alert = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(1000)),
            amount: Money(amountMinor: 5_000, currency: .omr),
            direction: .credit,
            bankBalance: Money(amountMinor: 130_000, currency: .omr),
            messageDate: at(2000)
        )
        guard let alert else { return XCTFail("expected an adjustment alert") }
        XCTAssertTrue(alert.moneyArrived)
        XCTAssertEqual(alert.deltaMinor, 25_000)
    }

    // MARK: - No prior anchor (first message ever)

    func testNoPriorAnchorProducesNoAlert() {
        let acct = account()
        let result = BankBalanceReconciler.evaluate(
            account: acct, priorAnchor: nil,
            amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
            bankBalance: Money(amountMinor: 999_000, currency: .omr), messageDate: at(1000)
        )
        XCTAssertNil(result, "nothing to compare a first-ever balance reading against")
    }

    // MARK: - Out-of-order messages never re-litigate a newer anchor

    func testOlderMessageNeverProducesAnAlert() {
        let acct = account()
        // The anchor is already at t=2000; a message dated t=1000 must be ignored outright.
        let result = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(2000)),
            amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
            bankBalance: Money(amountMinor: 1, currency: .omr),   // wildly different — must still be ignored
            messageDate: at(1000)
        )
        XCTAssertNil(result)
    }

    func testSameInstantMessageIsNotStrictlyNewerAndIsIgnored() {
        let acct = account()
        let result = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(2000)),
            amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
            bankBalance: Money(amountMinor: 1, currency: .omr),
            messageDate: at(2000)
        )
        XCTAssertNil(result)
    }

    // MARK: - OMR 3-decimal scaling (never assume 2 decimals)

    func testOMRSubBaisaDisagreementIsDetectedExactly() {
        let acct = account()
        // Expected 95.000 OMR; bank states 94.999 — a 1-baisa (0.001 OMR) gap, NOT rounding noise given
        // the default zero tolerance. Confirms minor-unit math never collapses to a 2-decimal comparison.
        let alert = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(1000)),
            amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
            bankBalance: Money(amountMinor: 94_999, currency: .omr),
            messageDate: at(2000)
        )
        guard let alert else { return XCTFail("expected a sub-baisa gap to be detected") }
        XCTAssertEqual(alert.deltaMinor, -1)
    }

    func testToleranceSuppressesGapsWithinIt() {
        let acct = account()
        let result = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(1000)),
            amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
            bankBalance: Money(amountMinor: 94_999, currency: .omr),
            messageDate: at(2000),
            toleranceMinor: 1
        )
        XCTAssertNil(result, "a 1-minor-unit gap within an explicit tolerance of 1 must not alert")
    }

    // MARK: - Currency mismatch never compares across currencies

    func testCurrencyMismatchProducesNoAlert() {
        let acct = account(currency: .omr)
        let usd = Currency(code: "USD")
        let result = BankBalanceReconciler.evaluate(
            account: acct,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(1000)),
            amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
            bankBalance: Money(amountMinor: 80_00, currency: usd),   // different currency entirely
            messageDate: at(2000)
        )
        XCTAssertNil(result)
    }

    // MARK: - Credit-card (liability) accounts are excluded

    func testCreditCardAccountIsIneligible() {
        XCTAssertFalse(BankBalanceReconciler.isEligible(account(type: .credit)))
        XCTAssertTrue(BankBalanceReconciler.isEligible(account(type: .debit)))
        XCTAssertTrue(BankBalanceReconciler.isEligible(account(type: .savings)))
        XCTAssertTrue(BankBalanceReconciler.isEligible(account(type: .cash)))
    }

    func testCreditCardNeverProducesAnAlertEvenWithAGenuineGap() {
        let card = account(type: .credit)
        let result = BankBalanceReconciler.evaluate(
            account: card,
            priorAnchor: (Money(amountMinor: 100_000, currency: .omr), at(1000)),
            amount: Money(amountMinor: 5_000, currency: .omr), direction: .debit,
            bankBalance: Money(amountMinor: 1, currency: .omr),
            messageDate: at(2000)
        )
        XCTAssertNil(result)
    }
}
