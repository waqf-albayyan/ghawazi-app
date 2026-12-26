// v0.11.2-alpha — Privacy-respecting metrics.
// Done-when: parsing accuracy, crash rate, and confidence-quality ratio are observable. Covers the
// pure metric math (from a hand-built snapshot), the opt-in gate, ingestion-outcome recording, and
// the SDK-free crash detection.
import XCTest
@testable import Ghawazi

// MARK: - Pure metrics (no I/O)

final class TelemetryMetricsTests: XCTestCase {

    func testEmptySnapshotReportsNoMetrics() {
        let m = TelemetrySnapshot().metrics
        XCTAssertNil(m.recognitionRate)
        XCTAssertNil(m.correctionRate)
        XCTAssertNil(m.fieldAccuracyEstimate)
        XCTAssertNil(m.crashRate)
        XCTAssertNil(m.confidenceQuality, "no high-confidence parses yet ⇒ no ratio")
    }

    func testRatesComputeFromCounts() {
        var s = TelemetrySnapshot()
        s.messagesRecognized = 8
        s.messagesUnrecognized = 2          // recognition 8/10
        s.storedHigh = 10; s.storedMedium = 4; s.storedLow = 6   // stored 20
        s.correctedHigh = 2; s.correctedMedium = 1; s.correctedLow = 5  // corrected 8
        s.sessions = 50; s.crashes = 1
        let m = s.metrics

        XCTAssertEqual(m.recognitionRate!, 0.80, accuracy: 0.0001)
        XCTAssertEqual(m.correctionRate!, 8.0 / 20.0, accuracy: 0.0001)
        XCTAssertEqual(m.fieldAccuracyEstimate!, 1 - 8.0 / 20.0, accuracy: 0.0001)
        XCTAssertEqual(m.crashRate!, 1.0 / 50.0, accuracy: 0.0001)
        // confidence quality = (storedHigh - correctedHigh)/storedHigh = (10-2)/10
        XCTAssertEqual(m.confidenceQuality!, 0.80, accuracy: 0.0001)
    }

    func testReportIsCountsOnlyAndPiiFree() {
        var s = TelemetrySnapshot()
        s.messagesRecognized = 3
        let report = s.report()
        XCTAssertTrue(report.contains("recognition rate"))
        // The snapshot structurally cannot hold message text/amounts; the report shows only numbers.
        XCTAssertFalse(report.contains("OMR"))
    }
}

// MARK: - Recorder

final class TelemetryRecorderTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var telemetry: Telemetry!

    override func setUp() {
        super.setUp()
        suiteName = "telemetry-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        telemetry = Telemetry(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil; telemetry = nil; suiteName = nil
        super.tearDown()
    }

    private func tx(_ level: ConfidenceLevel) -> Transaction {
        Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 1_250, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSinceReferenceDate: 0),
            confidence: Confidence(level: level, score: level == .high ? 1 : level == .medium ? 0.5 : 0)
        )
    }

    // MARK: Opt-in gate

    func testDisabledByDefaultRecordsNothing() {
        XCTAssertFalse(telemetry.isEnabled)
        telemetry.recordParse(recognized: true)
        telemetry.record(ingestion: .stored(tx(.high)))
        XCTAssertEqual(telemetry.snapshot(), TelemetrySnapshot(), "no counters move while disabled")
    }

    func testEnablingLetsItRecord() {
        telemetry.setEnabled(true)
        telemetry.recordParse(recognized: true)
        XCTAssertEqual(telemetry.snapshot().messagesRecognized, 1)
    }

    // MARK: Ingestion outcome mapping

    func testRecordIngestionOutcomes() {
        telemetry.setEnabled(true)
        telemetry.record(ingestion: .stored(tx(.high)))
        telemetry.record(ingestion: .stored(tx(.medium)))
        telemetry.record(ingestion: .duplicate)
        telemetry.record(ingestion: .unrecognized)

        let s = telemetry.snapshot()
        XCTAssertEqual(s.messagesRecognized, 2)
        XCTAssertEqual(s.messagesUnrecognized, 1)
        XCTAssertEqual(s.duplicatesSkipped, 1)
        XCTAssertEqual(s.storedHigh, 1)
        XCTAssertEqual(s.storedMedium, 1)
    }

    func testCorrectionsBucketByOriginalConfidence() {
        telemetry.setEnabled(true)
        telemetry.recordStored(confidence: .high)
        telemetry.recordStored(confidence: .high)
        telemetry.recordCorrection(originalConfidence: .high)
        let m = telemetry.snapshot().metrics
        XCTAssertEqual(m.confidenceQuality!, 0.5, accuracy: 0.0001, "1 of 2 high-confidence parses corrected")
    }

    // MARK: Crash detection

    func testCleanSessionsRecordNoCrash() {
        telemetry.setEnabled(true)
        telemetry.beginSession()
        telemetry.endSessionCleanly()
        telemetry.beginSession()           // a fresh, clean relaunch
        telemetry.endSessionCleanly()
        let s = telemetry.snapshot()
        XCTAssertEqual(s.sessions, 2)
        XCTAssertEqual(s.crashes, 0)
    }

    func testUncleanExitIsCountedAsACrashOnNextLaunch() {
        telemetry.setEnabled(true)
        telemetry.beginSession()           // session 1 — no clean exit (simulated crash)
        telemetry.beginSession()           // session 2 launch sees the dirty flag → crash
        let s = telemetry.snapshot()
        XCTAssertEqual(s.sessions, 2)
        XCTAssertEqual(s.crashes, 1)
        XCTAssertEqual(s.metrics.crashRate!, 0.5, accuracy: 0.0001)
    }

    func testBeginSessionDisabledDoesNotCount() {
        telemetry.beginSession()           // disabled → no session, no dirty flag
        telemetry.setEnabled(true)
        telemetry.beginSession()           // first real session must NOT see a phantom crash
        XCTAssertEqual(telemetry.snapshot().crashes, 0)
        XCTAssertEqual(telemetry.snapshot().sessions, 1)
    }

    // MARK: Reset & persistence

    func testResetClearsCountersButKeepsEnabled() {
        telemetry.setEnabled(true)
        telemetry.record(ingestion: .stored(tx(.high)))
        telemetry.reset()
        XCTAssertEqual(telemetry.snapshot(), TelemetrySnapshot())
        XCTAssertTrue(telemetry.isEnabled, "reset clears metrics, not the opt-in preference")
    }

    func testCountersPersistAcrossInstances() {
        telemetry.setEnabled(true)
        telemetry.recordParse(recognized: false)
        // A second recorder over the same store sees the same tally (UI + background share counts).
        let other = Telemetry(defaults: defaults)
        XCTAssertEqual(other.snapshot().messagesUnrecognized, 1)
    }

    // MARK: Consent withdrawal (SH-044 / SEC-145)

    /// Withdrawing consent (`setEnabled(false)`) must wipe every persisted counter AND the
    /// session/crash dirty flag immediately — no stale tally survives until the next clean exit.
    func testDisablingWipesAllCountersAndDirtyFlag() {
        telemetry.setEnabled(true)
        telemetry.record(ingestion: .stored(tx(.high)))
        telemetry.recordParse(recognized: false)
        telemetry.beginSession()           // sets the dirty flag + a session count
        // Sanity: state exists before withdrawal.
        XCTAssertNotEqual(telemetry.snapshot(), TelemetrySnapshot())

        telemetry.setEnabled(false)        // withdraw consent

        XCTAssertFalse(telemetry.isEnabled)
        XCTAssertEqual(telemetry.snapshot(), TelemetrySnapshot(), "all counters cleared on withdrawal")
        // The dirty flag is gone too, so re-enabling can't inherit it and fabricate a phantom crash.
        telemetry.setEnabled(true)
        telemetry.beginSession()
        XCTAssertEqual(telemetry.snapshot().crashes, 0, "no phantom crash after re-enabling")
    }

    /// Withdrawing consent also stops any in-flight upload: `snapshotForUpload()` returns nil while
    /// disabled, so the counts-only body can never be serialized for transport without live consent.
    func testDisablingBlocksInFlightUpload() {
        telemetry.setEnabled(true)
        telemetry.record(ingestion: .stored(tx(.high)))
        XCTAssertNotNil(telemetry.snapshotForUpload(), "upload permitted while consent is live")

        telemetry.setEnabled(false)

        XCTAssertFalse(telemetry.uploadConsentGranted)
        XCTAssertNil(telemetry.snapshotForUpload(), "no snapshot to upload once consent is withdrawn")
    }
}
