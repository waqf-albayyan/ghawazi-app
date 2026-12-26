// Task 103 — decoy/duress PIN state machine. Pure logic over an in-memory store + a deterministic
// hasher, so no Keychain is touched.
//
// PIN values here are 6+ digits and non-trivial to satisfy the SH-022 policy (minLength = 6, no
// all-same / sequential PINs).
import XCTest
@testable import Ghawazi

final class DuressPINServiceTests: XCTestCase {

    /// Deterministic hasher: hash = salt ‖ utf8(pin) (no real crypto, fully reproducible in tests).
    private struct FakeHasher: PINHasher {
        func hash(pin: String, salt: Data) -> Data { salt + Data(pin.utf8) }
    }

    private func service() -> DuressPINService {
        DuressPINService(store: InMemoryPINStore(), hasher: FakeHasher())
    }

    func testNoPINSetEvaluatesIncorrect() {
        XCTAssertEqual(service().evaluate("482190"), .incorrect)
    }

    func testSetRealPINThenRealUnlocks() throws {
        let s = service()
        try s.setRealPIN("482190")
        XCTAssertTrue(s.isPINSet)
        XCTAssertEqual(s.evaluate("482190"), .real)
        XCTAssertEqual(s.evaluate("903517"), .incorrect)
    }

    func testDuressPINResolvesToDuress() throws {
        let s = service()
        try s.setRealPIN("482190")
        try s.setDuressPIN("730462")
        XCTAssertTrue(s.isDuressSet)
        XCTAssertEqual(s.evaluate("482190"), .real)
        XCTAssertEqual(s.evaluate("730462"), .duress)
        XCTAssertEqual(s.evaluate("615238"), .incorrect)
    }

    func testDuressPINMustDifferFromReal() throws {
        let s = service()
        try s.setRealPIN("482190")
        XCTAssertThrowsError(try s.setDuressPIN("482190")) { error in
            XCTAssertEqual(error as? DuressPINError, .duplicatesRealPIN)
        }
    }

    func testReplacingRealPINThatCollidesWithDuressIsRefused() throws {
        let s = service()
        try s.setRealPIN("482190")
        try s.setDuressPIN("730462")
        XCTAssertThrowsError(try s.setRealPIN("730462")) { error in
            XCTAssertEqual(error as? DuressPINError, .duplicatesRealPIN)
        }
    }

    func testDuressRequiresRealPINFirst() {
        let s = service()
        XCTAssertThrowsError(try s.setDuressPIN("730462")) { error in
            XCTAssertEqual(error as? DuressPINError, .noRealPIN)
        }
    }

    func testShortPINRejected() {
        let s = service()
        // SH-022: 5 digits is below the 6-digit floor.
        XCTAssertThrowsError(try s.setRealPIN("48219")) { error in
            XCTAssertEqual(error as? DuressPINError, .tooShort)
        }
    }

    // MARK: - SH-022: weak-PIN screening

    func testAllSamePINRejectedAsWeak() {
        let s = service()
        XCTAssertThrowsError(try s.setRealPIN("000000")) { error in
            XCTAssertEqual(error as? DuressPINError, .tooWeak)
        }
    }

    func testAscendingSequentialPINRejectedAsWeak() {
        let s = service()
        XCTAssertThrowsError(try s.setRealPIN("123456")) { error in
            XCTAssertEqual(error as? DuressPINError, .tooWeak)
        }
    }

    func testDescendingSequentialPINRejectedAsWeak() {
        let s = service()
        XCTAssertThrowsError(try s.setRealPIN("654321")) { error in
            XCTAssertEqual(error as? DuressPINError, .tooWeak)
        }
    }

    func testWeakDuressPINRejected() throws {
        let s = service()
        try s.setRealPIN("482190")
        XCTAssertThrowsError(try s.setDuressPIN("111111")) { error in
            XCTAssertEqual(error as? DuressPINError, .tooWeak)
        }
    }

    func testNonSequentialSixDigitPINAccepted() throws {
        let s = service()
        // A normal-looking, non-trivial 6-digit PIN passes the weak screen.
        try s.setRealPIN("486213")
        XCTAssertEqual(s.evaluate("486213"), .real)
    }

    func testIsWeakPINClassification() {
        XCTAssertTrue(DuressPINService.isWeakPIN("000000"))
        XCTAssertTrue(DuressPINService.isWeakPIN("123456"))
        XCTAssertTrue(DuressPINService.isWeakPIN("987654"))
        XCTAssertFalse(DuressPINService.isWeakPIN("486213"))
        XCTAssertFalse(DuressPINService.isWeakPIN("135790"))
    }

    func testReplacingRealPINPreservesDuress() throws {
        let s = service()
        try s.setRealPIN("482190")
        try s.setDuressPIN("730462")
        try s.setRealPIN("951736")
        XCTAssertEqual(s.evaluate("951736"), .real)
        XCTAssertEqual(s.evaluate("730462"), .duress)   // duress survived the real-PIN replacement
        XCTAssertEqual(s.evaluate("482190"), .incorrect) // old real PIN no longer valid
    }

    func testClearDuressKeepsReal() throws {
        let s = service()
        try s.setRealPIN("482190")
        try s.setDuressPIN("730462")
        s.clearDuressPIN()
        XCTAssertFalse(s.isDuressSet)
        XCTAssertEqual(s.evaluate("730462"), .incorrect)
        XCTAssertEqual(s.evaluate("482190"), .real)
    }

    func testClearAllRemovesEverything() throws {
        let s = service()
        try s.setRealPIN("482190")
        s.clearAll()
        XCTAssertFalse(s.isPINSet)
        XCTAssertEqual(s.evaluate("482190"), .incorrect)
    }

    func testConstantTimeEquals() {
        XCTAssertTrue(DuressPINService.constantTimeEquals(Data([1, 2, 3]), Data([1, 2, 3])))
        XCTAssertFalse(DuressPINService.constantTimeEquals(Data([1, 2, 3]), Data([1, 2, 4])))
        XCTAssertFalse(DuressPINService.constantTimeEquals(Data([1, 2]), Data([1, 2, 3])))
    }

    func testRealHasherSaltsDistinctly() throws {
        // With the REAL SHA-256 hasher, two PINs set in sequence get distinct salts → distinct hashes.
        let store = InMemoryPINStore()
        let s = DuressPINService(store: store, hasher: SHA256PINHasher())
        try s.setRealPIN("482190")
        try s.setDuressPIN("730462")
        let record = store.load()
        XCTAssertNotEqual(record?.realSalt, record?.duressSalt)
        XCTAssertEqual(s.evaluate("482190"), .real)
        XCTAssertEqual(s.evaluate("730462"), .duress)
    }

    // MARK: - SH-032: slow-KDF hasher

    func testPBKDF2HasherRoundTrips() throws {
        // The production default hasher (PBKDF2) must still resolve real/duress correctly and produce a
        // 256-bit digest distinct from the single-round SHA-256 output for the same input.
        let store = InMemoryPINStore()
        let s = DuressPINService(store: store, hasher: PBKDF2PINHasher(iterations: 1_000))
        try s.setRealPIN("482190")
        try s.setDuressPIN("730462")
        XCTAssertEqual(s.evaluate("482190"), .real)
        XCTAssertEqual(s.evaluate("730462"), .duress)
        XCTAssertEqual(s.evaluate("615238"), .incorrect)

        let salt = DuressPINService.randomSalt()
        let pbkdf2 = PBKDF2PINHasher(iterations: 1_000).hash(pin: "482190", salt: salt)
        let sha = SHA256PINHasher().hash(pin: "482190", salt: salt)
        XCTAssertEqual(pbkdf2.count, 32)
        XCTAssertNotEqual(pbkdf2, sha)
    }
}
