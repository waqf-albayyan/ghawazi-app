// SEC-127 / SEC-215 — redaction must strip PAN/CVV/OTP but never amounts, dates, or short account tails.
import XCTest
@testable import Ghawazi

final class SensitiveTokenRedactorTests: XCTestCase {

    func testFullPANMaskedKeepingLast4() {
        let out = SensitiveTokenRedactor.redact("Purchase on card 4111 1111 1111 1111 at LULU")
        XCTAssertTrue(out.contains("1111"))
        XCTAssertFalse(out.contains("4111 1111 1111 1111"))
        XCTAssertTrue(out.contains("•"))
    }

    func testPAN16DigitsNoSeparators() {
        let out = SensitiveTokenRedactor.redact("card 5555444433332222 charged")
        XCTAssertFalse(out.contains("5555444433332222"))
        XCTAssertTrue(out.contains("2222"))
    }

    func testOTPMaskedByKeyword() {
        let out = SensitiveTokenRedactor.redact("Your OTP is 483920 for login")
        XCTAssertFalse(out.contains("483920"))
    }

    func testCVVMaskedByKeyword() {
        let out = SensitiveTokenRedactor.redact("CVV: 123")
        XCTAssertFalse(out.contains("123"))
    }

    func testAmountsNotRedacted() {
        // A 3-decimal OMR amount and a balance must survive untouched.
        let msg = "Debit of OMR 12.500 at CARREFOUR. Bal OMR 340.750"
        let out = SensitiveTokenRedactor.redact(msg)
        XCTAssertEqual(out, msg)
    }

    func testShortAccountTailNotRedacted() {
        let msg = "Card ending 4821 debited OMR 5.000"
        let out = SensitiveTokenRedactor.redact(msg)
        XCTAssertEqual(out, msg)
    }

    func testBareNumberNotMistakenForOTP() {
        let msg = "Reference 5567 posted"   // 4 digits, no keyword → keep
        XCTAssertEqual(SensitiveTokenRedactor.redact(msg), msg)
    }
}
