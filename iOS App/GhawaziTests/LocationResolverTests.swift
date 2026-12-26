// FB2-51 — transaction location: in-message parse + opt-in, currency-matched region fill.
import XCTest
@testable import Ghawazi

final class LocationResolverTests: XCTestCase {

    func testExtractsLabelledLocationOnly() {
        XCTAssertEqual(LocationResolver.extractFromMessage("Purchase at LULU. Branch: Qurum"), "Qurum")
        XCTAssertEqual(LocationResolver.extractFromMessage("فرع: روي"), "روي")
        XCTAssertNil(LocationResolver.extractFromMessage("Purchase at LULU Hypermarket"))   // no label → no guess
        XCTAssertNil(LocationResolver.extractFromMessage(nil))
    }

    func testRegionFillMatchesCurrencyCountry() {
        let r = LocationResolver.resolve(rawMessage: "no location here", currency: .omr,
                                         regionFillEnabled: true, deviceRegion: "OM",
                                         locale: Locale(identifier: "en_US"))
        XCTAssertEqual(r, "Oman")
    }

    func testRegionFillSkippedOnCurrencyMismatch() {
        // A USD charge while the device region is Oman → don't mislabel it "Oman".
        XCTAssertNil(LocationResolver.resolve(rawMessage: "x", currency: .usd,
                                              regionFillEnabled: true, deviceRegion: "OM"))
    }

    func testRegionFillRequiresOptIn() {
        XCTAssertNil(LocationResolver.resolve(rawMessage: "x", currency: .omr,
                                              regionFillEnabled: false, deviceRegion: "OM"))
    }

    func testInMessageWinsOverRegionFill() {
        let r = LocationResolver.resolve(rawMessage: "Branch: Sohar", currency: .omr,
                                         regionFillEnabled: true, deviceRegion: "OM",
                                         locale: Locale(identifier: "en_US"))
        XCTAssertEqual(r, "Sohar")
    }

    func testCurrencyCountryMap() {
        XCTAssertEqual(LocationResolver.countryCode(forCurrency: "OMR"), "OM")
        XCTAssertEqual(LocationResolver.countryCode(forCurrency: "aed"), "AE")
        XCTAssertNil(LocationResolver.countryCode(forCurrency: "EUR"))   // multi-country → no fill
    }

    func testLocationRoundTripsThroughDTO() {
        let tx = Transaction(accountId: UUID(), amount: Money(amountMinor: 1_000, currency: .omr),
                             direction: .debit, date: Date(), location: "Qurum")
        let dto = TransactionDTO(transaction: tx)
        XCTAssertEqual(dto.location, "Qurum")
        XCTAssertEqual(dto.domainModel.location, "Qurum")
    }
}
