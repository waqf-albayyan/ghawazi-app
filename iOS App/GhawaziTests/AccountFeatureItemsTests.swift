// NF-036 / NF-037 / NF-038 / NF-051 — account opening anchor, credit utilization, masked
// reference matching, and joint-ownership net-worth share. All deterministic, free-tier-safe.
import XCTest
@testable import Ghawazi

final class AccountFeatureItemsTests: XCTestCase {

    private let omr = Currency.omr
    private func money(_ minor: Int64, _ currency: Currency = .omr) -> Money {
        Money(amountMinor: minor, currency: currency)
    }

    // MARK: - NF-036 Opening balance anchor

    func testOpeningAnchorProducesSnapshotAtAsOfDate() {
        let asOf = Date(timeIntervalSince1970: 1_000_000)
        let account = Account(
            name: "Cash Wallet", type: .cash, currency: omr,
            openingBalance: money(150_000), openingBalanceAsOf: asOf
        )
        XCTAssertTrue(account.hasOpeningAnchor)
        let anchor = account.openingAnchor()
        XCTAssertNotNil(anchor)
        XCTAssertEqual(anchor?.balance, money(150_000))
        XCTAssertEqual(anchor?.capturedAt, asOf)
        XCTAssertEqual(anchor?.accountId, account.id)
    }

    func testNoOpeningAnchorWhenUnset() {
        let account = Account(name: "Bank Muscat", type: .debit, currency: omr)
        XCTAssertFalse(account.hasOpeningAnchor)
        XCTAssertNil(account.openingAnchor())
    }

    // MARK: - NF-037 Credit limit + utilization

    func testUtilizationFractionAndPercent() {
        let card = Account(
            name: "Alizz Credit", type: .credit, currency: omr,
            creditLimit: money(1_000_000)   // 1000.000 OMR limit
        )
        let outstanding = money(300_000)    // 300.000 OMR owed
        XCTAssertEqual(card.utilizationPercent(outstanding: outstanding), 30)
        XCTAssertEqual(card.availableCredit(outstanding: outstanding), money(700_000))

        let util = CreditUtilizationService.utilization(for: card, outstanding: outstanding)
        XCTAssertEqual(util?.percent, 30)
        XCTAssertEqual(util?.band, .healthy)
        XCTAssertEqual(util?.available, money(700_000))
    }

    func testUtilizationNilForNonCreditOrMissingLimit() {
        let debit = Account(name: "Debit", type: .debit, currency: omr, creditLimit: money(500_000))
        XCTAssertNil(debit.utilizationFraction(outstanding: money(100_000)))

        let noLimit = Account(name: "Card", type: .credit, currency: omr)
        XCTAssertNil(noLimit.utilizationPercent(outstanding: money(100_000)))
    }

    func testUtilizationNilOnCurrencyMismatch() {
        let card = Account(name: "Card", type: .credit, currency: omr, creditLimit: money(1_000_000))
        let usd = Currency(code: "USD", minorUnitScale: 2)
        XCTAssertNil(card.utilizationFraction(outstanding: money(50_000, usd)))
    }

    func testAggregateUtilizationAcrossCards() {
        let a = Account(name: "A", type: .credit, currency: omr, creditLimit: money(1_000_000))
        let b = Account(name: "B", type: .credit, currency: omr, creditLimit: money(1_000_000))
        let fraction = CreditUtilizationService.aggregateFraction(
            accounts: [a, b],
            outstandingByAccount: [a.id: money(500_000), b.id: money(100_000)],
            currency: omr
        )
        // (500 + 100) / (1000 + 1000) = 0.30
        XCTAssertNotNil(fraction)
        XCTAssertEqual(fraction ?? 0, 0.30, accuracy: 0.0001)
    }

    // MARK: - NF-038 Masked reference / last-4

    func testDisambiguationReferenceAndDisplayName() {
        let masked = Account(name: "Bank Muscat", type: .debit, currency: omr, maskedReference: "****1017")
        XCTAssertEqual(masked.disambiguationReference, "****1017")
        XCTAssertEqual(masked.displayNameWithReference, "Bank Muscat ****1017")

        let ibanOnly = Account(name: "Nizwa", type: .debit, currency: omr, ibanTail: "4408")
        XCTAssertEqual(ibanOnly.disambiguationReference, "…4408")

        let plain = Account(name: "Cash", type: .cash, currency: omr)
        XCTAssertNil(plain.disambiguationReference)
        XCTAssertEqual(plain.displayNameWithReference, "Cash")
    }

    func testReferenceMatchingByTrailingDigits() {
        let card = Account(name: "Card", type: .credit, currency: omr, maskedReference: "****1017")
        XCTAssertTrue(card.referenceMatches("1017"))
        XCTAssertTrue(card.referenceMatches("XXXX1017"))
        XCTAssertTrue(card.referenceMatches("****1017"))
        XCTAssertFalse(card.referenceMatches("2222"))
        XCTAssertFalse(card.referenceMatches(nil))
        XCTAssertFalse(card.referenceMatches("17"))   // < 3 shared digits
    }

    /// Last-4 assist (feature request, 2026-07-31) — every masked shape Omani bank SMS actually send must
    /// match a stored `****1234` reference. `Account.trailingDigits` only cares about the TRAILING digit
    /// run, so the mask characters/spacing in front of it are irrelevant — this locks that in across every
    /// shape the founder called out.
    func testReferenceMatchingAcrossEveryMaskedShape() {
        let card = Account(name: "Card", type: .credit, currency: omr, maskedReference: "****1234")
        let shapes = ["****1234", "xxxx1234", "XXXX1234", "...1234", "**1234", "1234", "•••• 1234", "•••1234"]
        for shape in shapes {
            XCTAssertTrue(card.referenceMatches(shape), "expected \"\(shape)\" to match ****1234")
        }
    }

    /// Last-4 assist — privacy (trap 4): the notification path (`ForwardMessageIntent.evaluateAlerts`)
    /// was fixed to source its `accountName` from plain `.name`, never `.displayNameWithReference`, so a
    /// system notification (lock-screen visible) can never carry the last-4 digits. This locks in the
    /// underlying semantic difference the fix depends on: `.name` alone never contains the mask/last-4,
    /// while `.displayNameWithReference` (used only by in-app, authenticated surfaces — account lists/
    /// pickers, transaction detail, `UntrackedBalanceAlertBanner`) does.
    func testPlainNameNeverCarriesLast4WhileDisplayNameWithReferenceDoes() {
        let account = Account(name: "Bank Muscat", type: .debit, currency: omr, maskedReference: "****1017")
        XCTAssertEqual(account.name, "Bank Muscat")
        XCTAssertFalse(account.name.contains("1017"))
        XCTAssertFalse(account.name.contains("*"))
        XCTAssertTrue(account.displayNameWithReference.contains("1017"))
    }

    // MARK: - NF-051 Joint ownership share

    func testOwnedPortionScalesByShare() {
        let joint = Account(
            name: "Joint", type: .debit, currency: omr,
            ownershipShareBasisPoints: 5_000   // 50%
        )
        XCTAssertTrue(joint.isJoint)
        XCTAssertEqual(joint.ownedPortion(of: money(100_000)), money(50_000))

        let sole = Account(name: "Sole", type: .debit, currency: omr)
        XCTAssertFalse(sole.isJoint)
        XCTAssertEqual(sole.ownedPortion(of: money(100_000)), money(100_000))
    }

    func testOwnershipShareClampedToValidRange() {
        let over = Account(name: "Over", type: .debit, currency: omr, ownershipShareBasisPoints: 20_000)
        XCTAssertEqual(over.ownershipShareBasisPoints, Account.fullOwnershipBasisPoints)
        let under = Account(name: "Under", type: .debit, currency: omr, ownershipShareBasisPoints: -5)
        XCTAssertEqual(under.ownershipShareBasisPoints, 0)
    }

    func testNetWorthAppliesJointShare() {
        let joint = Account(name: "Joint Savings", type: .savings, currency: omr,
                            ownershipShareBasisPoints: 5_000)
        let sole = Account(name: "My Debit", type: .debit, currency: omr)
        let snapshot = NetWorthService.snapshot(
            accounts: [joint, sole],
            balancesByAccount: [joint.id: money(200_000), sole.id: money(100_000)],
            currency: omr
        )
        // 50% of 200.000 = 100.000 assets + 100.000 from sole = 200.000 total assets.
        XCTAssertEqual(snapshot.assets, money(200_000))
        XCTAssertEqual(snapshot.liabilities, money(0))
        XCTAssertEqual(snapshot.netWorth, money(200_000))
    }

    func testNetWorthCountsNegativeBalanceAsLiability() {
        let card = Account(name: "Credit", type: .credit, currency: omr)
        let snapshot = NetWorthService.snapshot(
            accounts: [card],
            balancesByAccount: [card.id: money(-50_000)],
            currency: omr
        )
        XCTAssertEqual(snapshot.assets, money(0))
        XCTAssertEqual(snapshot.liabilities, money(50_000))
        XCTAssertEqual(snapshot.netWorth, money(-50_000))
    }

    // MARK: - Codable round-trip (back-compat)

    func testCodableRoundTripPreservesNewFields() throws {
        let account = Account(
            name: "Full", bankName: "Bank Muscat", type: .credit, currency: omr,
            openingBalance: money(10_000), openingBalanceAsOf: Date(timeIntervalSince1970: 5),
            creditLimit: money(2_000_000), maskedReference: "****1017", ibanTail: "4408",
            ownershipShareBasisPoints: 7_500
        )
        let data = try JSONEncoder().encode(account)
        let decoded = try JSONDecoder().decode(Account.self, from: data)
        XCTAssertEqual(decoded, account)
    }

    func testDecodesLegacyJSONWithoutNewFields() throws {
        // A row persisted before the additive fields existed must still decode with defaults.
        let json = """
        {"id":"\(UUID().uuidString)","name":"Old","type":"debit",
         "currency":{"code":"OMR","minorUnitScale":3},"isArchived":false}
        """
        let decoded = try JSONDecoder().decode(Account.self, from: Data(json.utf8))
        XCTAssertNil(decoded.openingBalance)
        XCTAssertNil(decoded.creditLimit)
        XCTAssertEqual(decoded.ownershipShareBasisPoints, Account.fullOwnershipBasisPoints)
    }
}

extension AccountFeatureItemsTests {
    func testOnlyReservedInboxGetsLocalizedAfterLanguageChange() {
        let account = Account(id: IngestionComposition.unassignedAccountId, name: "Inbox", type: .cash, currency: .omr)
        XCTAssertEqual(account.displayNameWithReference, String(localized: "account.inbox.name"))
        var renamed = account
        renamed.name = "Local wallet"
        XCTAssertEqual(renamed.displayNameWithReference, renamed.name)
        let personal = Account(name: "Inbox", type: .cash, currency: .omr)
        XCTAssertEqual(personal.displayNameWithReference, "Inbox")
    }
}
