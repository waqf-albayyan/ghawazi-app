// v0.10.2-alpha — Stealth balance mode.
// Done-when: balances hide on demand and persist the preference. Two layers: the pure `StealthMask`
// (how an amount is shown when hidden) and the `HomeViewModel` preference (that it toggles and persists).
import XCTest
@testable import Ghawazi

final class StealthMaskTests: XCTestCase {

    private let amount = Money(amountMinor: 1_234_500, currency: .omr)   // OMR 1234.500

    func testVisibleAmountFormatsNormally() {
        XCTAssertEqual(StealthMask.display(amount, hidden: false), "OMR 1234.500")
    }

    func testHiddenAmountMasksDigitsButKeepsCurrencyCode() {
        // Currency code stays so a multi-currency view remains legible while amounts are hidden.
        XCTAssertEqual(StealthMask.display(amount, hidden: true), "OMR ••••")
    }

    func testMaskWithoutCodeIsJustThePlaceholder() {
        XCTAssertEqual(StealthMask.mask(amount, showCode: false), "••••")
    }

    func testMaskNeverLeaksTheDigits() {
        XCTAssertFalse(StealthMask.mask(amount).contains("1234"))
        XCTAssertFalse(StealthMask.mask(amount).contains("500"))
    }
}

@MainActor
final class StealthPreferenceTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "stealth-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeViewModel(defaults: UserDefaults) -> HomeViewModel {
        HomeViewModel(fetchAccounts: { [] }, fetchTransactions: { [] }, defaults: defaults)
    }

    func testBalancesAreVisibleByDefault() {
        XCTAssertFalse(makeViewModel(defaults: defaults).isBalanceHidden)
    }

    func testToggleHidesBalancesOnDemand() {
        let vm = makeViewModel(defaults: defaults)
        vm.toggleBalanceHidden()
        XCTAssertTrue(vm.isBalanceHidden)
        vm.toggleBalanceHidden()
        XCTAssertFalse(vm.isBalanceHidden)
    }

    func testPreferencePersistsAcrossViewModels() {
        let first = makeViewModel(defaults: defaults)
        first.toggleBalanceHidden()                        // hide

        // A fresh view model (app relaunch) reading the same defaults starts hidden.
        let relaunched = makeViewModel(defaults: defaults)
        XCTAssertTrue(relaunched.isBalanceHidden)
    }
}
