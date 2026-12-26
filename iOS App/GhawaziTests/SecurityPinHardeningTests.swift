// SH-054 / SH-062 — pin-set construction (issuer-primary) and
// TLS-failure-vs-offline classification + counts-only opt-in pin-failure telemetry. All pure / local;
// no network is touched.
import XCTest
@testable import Ghawazi

final class SecurityPinHardeningTests: XCTestCase {

    // MARK: SH-054 — issuer-primary pin set, leaf optional, blanks dropped

    func testPinSetMergesIssuerAndLeafAndDropsBlanks() {
        let set = PinnedSessionDelegate.pinSet(
            issuerSPKIHashes: ["ISSUER_CA_HASH", "  ", "ROOT_HASH"],
            leafSPKIHashes: ["LEAF_HASH", ""]
        )
        XCTAssertEqual(set, ["ISSUER_CA_HASH", "ROOT_HASH", "LEAF_HASH"])
    }

    func testPinSetIssuerOnlyIsValid() {
        let set = PinnedSessionDelegate.pinSet(issuerSPKIHashes: ["ISSUER_CA_HASH"])
        XCTAssertEqual(set, ["ISSUER_CA_HASH"])
    }

    // MARK: SH-062 — classify trust failure vs offline vs other

    func testClassifyTLSTrustFailures() {
        let untrusted = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        XCTAssertEqual(TLSFailureClassifier.classify(untrusted), .tlsTrustFailure)
        let secureFail = NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed)
        XCTAssertEqual(TLSFailureClassifier.classify(secureFail), .tlsTrustFailure)
        let pinMiss = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        XCTAssertEqual(TLSFailureClassifier.classify(pinMiss), .tlsTrustFailure)
    }

    func testClassifyOfflineErrors() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(TLSFailureClassifier.classify(offline), .offline)
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertEqual(TLSFailureClassifier.classify(timeout), .offline)
    }

    func testClassifyOtherAndNil() {
        XCTAssertEqual(TLSFailureClassifier.classify(nil), .other)
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 1)
        XCTAssertEqual(TLSFailureClassifier.classify(posix), .other)
    }

    // MARK: SH-062 — counts-only, opt-in telemetry + one-time warn

    private func freshTelemetry() -> PinFailureTelemetry {
        let suite = "ghawazi.test.pinfail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return PinFailureTelemetry(defaults: defaults)
    }

    func testNoRecordingWhileNotConsented() {
        let t = freshTelemetry()
        XCTAssertFalse(t.isConsented)
        XCTAssertFalse(t.recordTLSFailureAndShouldWarn())
        XCTAssertEqual(t.failureCount, 0)
    }

    func testWarnsOnceThenCounts() {
        let t = freshTelemetry()
        t.setConsented(true)
        XCTAssertTrue(t.recordTLSFailureAndShouldWarn())   // first → warn
        XCTAssertFalse(t.recordTLSFailureAndShouldWarn())  // second → no warn
        XCTAssertFalse(t.recordTLSFailureAndShouldWarn())
        XCTAssertEqual(t.failureCount, 3)                  // still counts every failure
    }

    func testNoteErrorOnlyRecordsTrustFailures() {
        let t = freshTelemetry()
        t.setConsented(true)
        // Offline error is NOT recorded (offline-first: indistinguishable noise must stay silent).
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertFalse(t.noteError(offline))
        XCTAssertEqual(t.failureCount, 0)
        // A trust failure IS recorded and warns once.
        let untrusted = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        XCTAssertTrue(t.noteError(untrusted))
        XCTAssertEqual(t.failureCount, 1)
    }

    func testResetClearsCountAndWarnFlagButKeepsConsent() {
        let t = freshTelemetry()
        t.setConsented(true)
        _ = t.recordTLSFailureAndShouldWarn()
        t.reset()
        XCTAssertEqual(t.failureCount, 0)
        XCTAssertTrue(t.isConsented)                       // consent preference untouched
        XCTAssertTrue(t.recordTLSFailureAndShouldWarn())   // warns again after reset
    }
}
