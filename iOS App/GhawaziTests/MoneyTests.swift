// Verifies 3-decimal OMR arithmetic and multi-currency correctness in the Money type.
import XCTest
@testable import Ghawazi

final class MoneyTests: XCTestCase {

    // MARK: - Parsing into minor units

    func testOMRParsesToThreeDecimalMinorUnits() throws {
        XCTAssertEqual(try Money(decimalString: "1.250", currency: .omr).amountMinor, 1250)
        XCTAssertEqual(try Money(decimalString: "0.001", currency: .omr).amountMinor, 1)
        XCTAssertEqual(try Money(decimalString: "1", currency: .omr).amountMinor, 1000)
        XCTAssertEqual(try Money(decimalString: "1.2", currency: .omr).amountMinor, 1200)
    }

    func testUSDParsesToTwoDecimalMinorUnits() throws {
        XCTAssertEqual(try Money(decimalString: "12.34", currency: .usd).amountMinor, 1234)
        XCTAssertEqual(try Money(decimalString: "12", currency: .usd).amountMinor, 1200)
    }

    func testNegativeParsing() throws {
        XCTAssertEqual(try Money(decimalString: "-1.250", currency: .omr).amountMinor, -1250)
    }

    func testTooManyFractionalDigitsThrows() {
        XCTAssertThrowsError(try Money(decimalString: "1.2345", currency: .omr)) // OMR allows 3
        XCTAssertThrowsError(try Money(decimalString: "12.345", currency: .usd)) // USD allows 2
    }

    func testInvalidStringsThrow() {
        XCTAssertThrowsError(try Money(decimalString: "abc", currency: .omr))
        XCTAssertThrowsError(try Money(decimalString: "1.2.3", currency: .omr))
        XCTAssertThrowsError(try Money(decimalString: "", currency: .omr))
    }

    // MARK: - Arithmetic

    func testAddingSameCurrency() throws {
        let a = Money(amountMinor: 1250, currency: .omr)
        let b = Money(amountMinor: 750, currency: .omr)
        XCTAssertEqual(try a.adding(b).amountMinor, 2000)
    }

    func testSubtractingSameCurrency() throws {
        let a = Money(amountMinor: 1250, currency: .omr)
        let b = Money(amountMinor: 250, currency: .omr)
        XCTAssertEqual(try a.subtracting(b).amountMinor, 1000)
    }

    func testCrossCurrencyArithmeticThrows() {
        let omr = Money(amountMinor: 1000, currency: .omr)
        let usd = Money(amountMinor: 1000, currency: .usd)
        XCTAssertThrowsError(try omr.adding(usd)) { error in
            XCTAssertEqual(error as? MoneyError, .currencyMismatch(expected: "OMR", found: "USD"))
        }
        XCTAssertThrowsError(try omr.subtracting(usd))
    }

    // MARK: - Formatting

    func testOMRFormatsWithThreeDecimals() {
        XCTAssertEqual(Money(amountMinor: 1250, currency: .omr).decimalString, "1.250")
        XCTAssertEqual(Money(amountMinor: 1, currency: .omr).decimalString, "0.001")
        XCTAssertEqual(Money(amountMinor: 1250, currency: .omr).formatted(), "OMR 1.250")
    }

    func testUSDFormatsWithTwoDecimals() {
        XCTAssertEqual(Money(amountMinor: 1234, currency: .usd).decimalString, "12.34")
        XCTAssertEqual(Money(amountMinor: 1234, currency: .usd).formatted(), "USD 12.34")
    }

    func testNegativeFormatting() {
        XCTAssertEqual(Money(amountMinor: -1250, currency: .omr).decimalString, "-1.250")
    }

    // MARK: - Equality & comparison

    func testEqualityRequiresSameCurrency() {
        XCTAssertNotEqual(Money(amountMinor: 1000, currency: .omr),
                          Money(amountMinor: 1000, currency: .usd))
        XCTAssertEqual(Money(amountMinor: 1000, currency: .omr),
                       Money(amountMinor: 1000, currency: .omr))
    }

    func testComparisonSameCurrency() {
        XCTAssertTrue(Money(amountMinor: 500, currency: .omr) < Money(amountMinor: 750, currency: .omr))
    }

    // MARK: - Round-trip

    func testParseFormatRoundTrip() throws {
        for s in ["0.000", "1.250", "999.999"] {
            XCTAssertEqual(try Money(decimalString: s, currency: .omr).decimalString, s)
        }
    }

    // MARK: - M-02: Int64.min must not trap (a saturated balance can carry it — ACC-20)

    func testInt64MinDecimalStringDoesNotTrap() {
        let m = Money(amountMinor: Int64.min, currency: .omr)
        // Swift.abs(Int64.min) traps; .magnitude does not. Int64.min baisa → exact major/minor split.
        XCTAssertEqual(m.decimalString, "-9223372036854775.808")
        XCTAssertEqual(Money(amountMinor: Int64.min, currency: .usd).decimalString, "-92233720368547758.08")
    }

    func testInt64MinNegatedDoesNotTrap() {
        let m = Money(amountMinor: Int64.min, currency: .omr)
        // -Int64.min has no Int64 representation; saturate at Int64.max instead of trapping.
        XCTAssertEqual(m.negated.amountMinor, Int64.max)
        // Ordinary values still negate exactly.
        XCTAssertEqual(Money(amountMinor: 1_250, currency: .omr).negated.amountMinor, -1_250)
        XCTAssertEqual(Money(amountMinor: -1_250, currency: .omr).negated.amountMinor, 1_250)
    }
}
