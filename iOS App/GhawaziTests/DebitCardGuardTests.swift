// A-4 — `\bcredit\b(?!\s+card)` already guarded against "credit card" (the *instrument* of a spend, not
// a direction verb) but the sibling `\bdebit\b` in `secondaryDebitPatterns` lacked the matching
// `(?!\s+card)` guard. A message naming a "debit card" therefore always tripped the debit signal even
// when a genuine credit verb ("deposit") was also present — the two clashed and the parse was dropped
// entirely (not merely mis-signed), silently losing a real credit. See
// docs/Reviews/2026-07-27-audit-execution-plan.md §2.3 Group B, finding A-4.
import XCTest
@testable import Ghawazi

final class DebitCardGuardTests: XCTestCase {

    /// The exact repro: bisecting the word "debit" out of "debit card" is what flips this from nil to a
    /// correct credit — proving "debit card" (the instrument), not "deposit", was the false signal.
    func testDebitCardWordingNoLongerBlocksADeposit() {
        let normalized = TemplateRegex.normalize("Cash deposit OMR 100.000 to your debit card a/c 1234 on 12/06/2026")
        XCTAssertEqual(HeuristicParser.direction(in: normalized), .credit,
                       "'debit card' names the instrument, not the direction — the deposit verb must win")
    }

    /// Control: the same message without "debit" already resolved correctly before this fix and must
    /// keep doing so.
    func testPlainCardWordingStillResolvesToCredit() {
        let normalized = TemplateRegex.normalize("Cash deposit OMR 100.000 to your card a/c 1234 on 12/06/2026")
        XCTAssertEqual(HeuristicParser.direction(in: normalized), .credit)
    }

    /// End-to-end: the fixed direction must flow through to a real, recovered transaction, not just the
    /// unit-level keyword check.
    func testDepositWithDebitCardWordingParsesEndToEnd() throws {
        let r = try XCTUnwrap(HeuristicParser().parse(
            rawMessage: "Cash deposit OMR 100.000 to your debit card a/c 1234 on 12/06/2026",
            senderId: nil, source: .shortcutsSMS))
        XCTAssertEqual(r.direction.value, .credit)
        XCTAssertEqual(r.amount.value?.amountMinor, 100_000)
    }

    /// Bare "debit" with no "card" following (a genuine alert label) must still signal debit — the guard
    /// only excludes the instrument phrase, not the direction word itself.
    func testBareDebitAlertStillResolvesToDebit() {
        XCTAssertEqual(HeuristicParser.direction(in: "Debit Alert. Amount 5.500 on account 1234"), .debit)
    }

    /// Symmetry check: the pre-existing `credit card` guard this fix mirrors must still hold.
    func testCreditCardWordingStillDoesNotBlockADebit() {
        XCTAssertEqual(HeuristicParser.direction(in: "Your credit card was charged OMR 5.000 at SHOP"), .debit)
    }
}
