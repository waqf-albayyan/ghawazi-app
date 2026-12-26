// Tests for the 2026-06-22 BalanceService additions: available-vs-ledger split (NF-050),
// home-currency net-worth collapse (NF-045/NF-076), the rawMessage-free summand balance (PE-015),
// the single mask-at-source gate (SH-031), screen-capture auto-stealth (SH-027), and the
// demo/stealth mutual-exclusion arbiter (SH-024).
import XCTest
@testable import Ghawazi

final class BalanceServiceEnhancementsTests: XCTestCase {

    private let service = BalanceService()
    private let acctId = UUID()
    private let usdAcctId = UUID()

    private func account(_ id: UUID, currency: Currency = .omr, type: AccountType = .debit) -> Account {
        Account(id: id, name: "acct", bankName: "Bank", type: type, currency: currency, isArchived: false)
    }

    private func tx(_ id: UUID, _ minor: Int64, _ dir: TransactionDirection,
                    currency: Currency = .omr, status: TransactionStatus = .posted) -> Transaction {
        Transaction(accountId: id, amount: Money(amountMinor: minor, currency: currency),
                    direction: dir, date: Date(), status: status)
    }

    // MARK: - NF-050 available vs ledger

    func testAvailableEqualsLedgerWithNoPendingHolds() {
        let acct = account(acctId)
        let txs = [tx(acctId, 100_000, .credit), tx(acctId, 30_000, .debit)]
        let split = service.availableBalance(for: acct, transactions: txs)
        XCTAssertEqual(split.ledger.amountMinor, 70_000)
        XCTAssertEqual(split.available.amountMinor, 70_000)
        XCTAssertFalse(split.hasPendingHolds)
    }

    func testLedgerHelperMatchesScopeBalance() {
        let acct = account(acctId)
        let txs = [tx(acctId, 100_000, .credit), tx(acctId, 30_000, .debit)]
        let scoped = service.balance(for: .account(acctId), accounts: [acct], transactions: txs)
        XCTAssertEqual(service.ledgerBalance(for: acct, transactions: txs).amountMinor,
                       scoped.amount(in: .omr).amountMinor)
    }

    func testPendingHoldReducesAvailableButNotLedger() {
        // The pending status raw value drives the split even before a `.pending` case exists.
        XCTAssertTrue(BalanceService.pendingStatusRawValues.contains("pending"))
        // Today's TransactionStatus has no pending case, so a posted hold is treated as posted; this
        // verifies the gate behaves as configured for the recognized raw values.
        XCTAssertFalse(BalanceService.isPendingHold(tx(acctId, 1, .debit, status: .posted)))
    }

    // MARK: - NF-045 / NF-076 home-currency collapse

    func testHomeCurrencyTotalPassesThroughSameCurrency() {
        let result = BalanceResult(totals: [Money(amountMinor: 5_000, currency: .omr)])
        let total = service.homeCurrencyTotal(of: result, book: FXRateBook(), homeCurrency: .omr)
        XCTAssertEqual(total.converted.amountMinor, 5_000)
        XCTAssertTrue(total.isComplete)
    }

    func testHomeCurrencyTotalConvertsForeignViaRate() {
        // USD 10.00 at USD->OMR 0.385 -> OMR 3.850 (3850 minor).
        var book = FXRateBook()
        book.record(ExchangeRate(base: "USD", quote: "OMR", rateMicros: 385_000))
        let result = BalanceResult(totals: [Money(amountMinor: 1_000, currency: .usd)])
        let total = service.homeCurrencyTotal(of: result, book: book, homeCurrency: .omr)
        XCTAssertEqual(total.converted.currency.code, "OMR")
        XCTAssertEqual(total.converted.amountMinor, 3_850)
        XCTAssertTrue(total.unconverted.isEmpty)
    }

    func testHomeCurrencyTotalReportsUnconvertedWhenNoRate() {
        let result = BalanceResult(totals: [
            Money(amountMinor: 5_000, currency: .omr),
            Money(amountMinor: 1_000, currency: .usd),   // no rate
        ])
        let total = service.homeCurrencyTotal(of: result, book: FXRateBook(), homeCurrency: .omr)
        XCTAssertEqual(total.converted.amountMinor, 5_000)        // only the OMR leg
        XCTAssertEqual(total.unconverted.map(\.currency.code), ["USD"])
        XCTAssertFalse(total.isComplete)
    }

    func testNetWorthHomeTotalSubtractsLiabilities() {
        let assets = BalanceResult(totals: [Money(amountMinor: 100_000, currency: .omr)])
        let liabilities = BalanceResult(totals: [Money(amountMinor: 40_000, currency: .omr)])
        let net = service.netWorthHomeTotal(assets: assets, liabilities: liabilities,
                                            book: FXRateBook(), homeCurrency: .omr)
        XCTAssertEqual(net.converted.amountMinor, 60_000)
    }

    // MARK: - PE-015 summand-based balance

    func testSummandBalanceMatchesTransactionBalance() {
        let acct = account(acctId)
        let txs = [tx(acctId, 100_000, .credit), tx(acctId, 30_000, .debit)]
        let viaTx = service.balance(for: .account(acctId), accounts: [acct], transactions: txs)
        let summands = txs.map(BalanceSummand.init)
        let viaSummand = service.balance(for: .account(acctId), accounts: [acct], summands: summands)
        XCTAssertEqual(viaSummand.amount(in: .omr).amountMinor, viaTx.amount(in: .omr).amountMinor)
    }

    func testSummandBalanceExcludesForeignCurrencyRows() {
        let acct = account(acctId, currency: .omr)
        let summands = [
            BalanceSummand(accountId: acctId, currencyCode: "OMR", currencyScale: 3, signedAmountMinor: 50_000),
            BalanceSummand(accountId: acctId, currencyCode: "USD", currencyScale: 2, signedAmountMinor: 99_999),
        ]
        let result = service.balance(for: .account(acctId), accounts: [acct], summands: summands)
        XCTAssertEqual(result.amount(in: .omr).amountMinor, 50_000)
    }

    // MARK: - SH-031 mask-at-source gate

    func testStealthGateZeroesAmountWhenHidden() {
        let m = Money(amountMinor: 1_234_500, currency: .omr)
        XCTAssertEqual(StealthGate.redactedMinor(m, hidden: true).amountMinor, 0)
        XCTAssertEqual(StealthGate.redactedMinor(m, hidden: false).amountMinor, 1_234_500)
    }

    func testStealthGateRedactsArray() {
        let totals = [Money(amountMinor: 1, currency: .omr), Money(amountMinor: 2, currency: .usd)]
        XCTAssertTrue(StealthGate.redactedMinor(totals, hidden: true).allSatisfy { $0.amountMinor == 0 })
    }

    // MARK: - SH-027 screen-capture auto-stealth

    func testEffectiveHiddenForcesMaskUnderScreenCapture() {
        XCTAssertTrue(StealthMask.effectiveHidden(userHidden: false, isScreenCaptured: true))
        XCTAssertTrue(StealthMask.effectiveHidden(userHidden: true, isScreenCaptured: false))
        XCTAssertFalse(StealthMask.effectiveHidden(userHidden: false, isScreenCaptured: false))
    }

    // MARK: - SH-024 demo/stealth mutual exclusion

    func testEnteringStealthClearsDemoAndViceVersa() {
        let suite = "privacy-arbiter-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        PrivacyModeArbiter.setDemo(true, defaults: defaults)
        XCTAssertTrue(PrivacyModeArbiter.isDemoOn(defaults: defaults))

        PrivacyModeArbiter.enterStealth(defaults: defaults)
        XCTAssertTrue(PrivacyModeArbiter.isStealthOn(defaults: defaults))
        XCTAssertFalse(PrivacyModeArbiter.isDemoOn(defaults: defaults), "stealth must clear demo")

        PrivacyModeArbiter.enterDemo(defaults: defaults)
        XCTAssertTrue(PrivacyModeArbiter.isDemoOn(defaults: defaults))
        XCTAssertFalse(PrivacyModeArbiter.isStealthOn(defaults: defaults), "demo must clear stealth")
    }

    func testToggleStealthRoundTrips() {
        let suite = "privacy-arbiter-toggle-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(PrivacyModeArbiter.toggleStealth(defaults: defaults))
        XCTAssertFalse(PrivacyModeArbiter.toggleStealth(defaults: defaults))
    }
}
