// D-09 / SEC-282 — the two trust surfaces the privacy dashboard is built on:
//
//  1. The "what leaves my phone" egress ledger must be recorded by EVERY network service, at the choke
//     point where the request actually SUCCEEDED (a failed/unsent request must not appear as egress).
//     These tests cover the three services that were previously unwired: the telemetry uploader, the
//     referral service, and the server export-request service.
//  2. The consent ledger must expose template/pattern sharing as its OWN, separately revocable consent —
//     previously `.trainingShare` pointed at the raw-message-RETENTION key, so the dashboard governed a
//     different setting than its label implied and the share flag itself was invisible and unledgered.
//
// Everything here is offline: the HTTP services are driven through a stub `URLProtocol`, so no test makes
// a real request and the suite stays runnable with no network.
import XCTest
@testable import Ghawazi

// MARK: - Offline HTTP stub

/// Returns a canned status/body for every request, and records how many it saw. Registered per-test on a
/// dedicated ephemeral `URLSessionConfiguration` so it never touches shared state.
private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var statusCode = 200
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.invalid")!,
            statusCode: Self.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// A session whose ONLY transport is this stub.
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }
}

final class EgressLedgerWiringTests: XCTestCase {

    private var suiteName = ""

    private func freshLedger() -> DataEgressLedger {
        suiteName = "test.egress.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return DataEgressLedger(defaults: defaults)
    }

    private var config: SupabaseConfig {
        SupabaseConfig(url: URL(string: "https://abcdef.supabase.example.invalid")!, anonKey: "anon")
    }

    override func tearDown() {
        StubURLProtocol.statusCode = 200
        StubURLProtocol.body = Data()
        if !suiteName.isEmpty { UserDefaults().removePersistentDomain(forName: suiteName) }
        super.tearDown()
    }

    // MARK: Telemetry uploader

    func testTelemetryUploadRecordsEgressOnSuccess() async {
        let ledger = freshLedger()
        StubURLProtocol.statusCode = 200
        let uploader = HTTPTelemetryUploader(
            config: config,
            accessToken: { "token" },
            session: StubURLProtocol.session(),
            egressLedger: ledger
        )

        let result = await uploader.uploadResult(TelemetrySnapshot())

        XCTAssertEqual(result, .success)
        let events = ledger.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .telemetryUpload)
        // PII-free by construction: the descriptor names the SHAPE of what left, never a value.
        XCTAssertEqual(events.first?.detail, "counts-only diagnostics snapshot")
    }

    func testTelemetryUploadRecordsNothingOnServerRejection() async {
        let ledger = freshLedger()
        StubURLProtocol.statusCode = 500
        let uploader = HTTPTelemetryUploader(
            config: config,
            accessToken: { "token" },
            session: StubURLProtocol.session(),
            egressLedger: ledger
        )

        _ = await uploader.uploadResult(TelemetrySnapshot())

        XCTAssertTrue(ledger.isEmpty, "a rejected upload must not be reported to the user as egress")
    }

    func testTelemetryUploadRecordsNothingWithoutConsent() async {
        let ledger = freshLedger()
        let uploader = HTTPTelemetryUploader(
            config: config,
            accessToken: { "token" },
            consentGranted: { false },
            session: StubURLProtocol.session(),
            egressLedger: ledger
        )

        let result = await uploader.uploadResult(TelemetrySnapshot())

        XCTAssertEqual(result, .nonRetryable)
        XCTAssertTrue(ledger.isEmpty)
    }

    // MARK: Referral service

    func testReferralRoundTripRecordsEgress() async throws {
        let ledger = freshLedger()
        StubURLProtocol.statusCode = 200
        StubURLProtocol.body = #"{"code":"GH-7F3K","redeemed_count":2,"cap":10}"#.data(using: .utf8)!
        let service = LiveReferralService(
            config: config,
            accessToken: { "token" },
            session: StubURLProtocol.session(),
            backendReady: true,
            egressLedger: ledger
        )

        _ = try await service.myCode()

        let events = ledger.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .profileUpdate)
        XCTAssertEqual(events.first?.destination, "Ghawazi server")
    }

    func testReferralRecordsNothingWhenBackendNotReady() async {
        let ledger = freshLedger()
        let service = LiveReferralService(
            config: config,
            accessToken: { "token" },
            session: StubURLProtocol.session(),
            backendReady: false,
            egressLedger: ledger
        )

        _ = try? await service.myCode()

        XCTAssertTrue(ledger.isEmpty, "an inert service never sends, so it must never record egress")
    }

    // MARK: Server export request

    func testServerExportRequestRecordsEgressOnAcceptance() async throws {
        let ledger = freshLedger()
        let service = LiveServerExportRequestService(
            submit: { _ in ExportRequestReceipt(id: "req-1", submittedAt: Date()) },
            egressLedger: ledger
        )

        _ = try await service.requestExport(ExportRequestOptions(deliveryEmail: "a@b.co"))

        let events = ledger.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .userExport)
        XCTAssertEqual(events.first?.destination, "Ghawazi server")
    }

    func testServerExportRequestRecordsNothingWhenUnconfigured() async {
        let ledger = freshLedger()
        let service = LiveServerExportRequestService(egressLedger: ledger)

        _ = try? await service.requestExport(ExportRequestOptions(deliveryEmail: "a@b.co"))

        XCTAssertTrue(ledger.isEmpty)
    }
}

// MARK: - SEC-282 consent split

final class TemplateShareConsentTests: XCTestCase {

    private var suiteName = ""

    private func freshDefaults() -> UserDefaults {
        suiteName = "test.consent.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suiteName)!
        d.removePersistentDomain(forName: suiteName)
        return d
    }

    override func tearDown() {
        if !suiteName.isEmpty { UserDefaults().removePersistentDomain(forName: suiteName) }
        super.tearDown()
    }

    /// The whole point of SEC-282: template sharing and raw-message retention are two different things and
    /// must not collapse onto one key. Revoking one must leave the other untouched.
    func testTemplateShareIsDistinctFromRawMessageRetention() {
        XCTAssertNotEqual(ConsentKind.templateShare.defaultsKey, ConsentKind.trainingShare.defaultsKey)
        XCTAssertEqual(ConsentKind.templateShare.defaultsKey, FeatureFlags.shareTrainingDataKey)

        let defaults = freshDefaults()
        let ledger = ConsentLedger(defaults: defaults)
        ledger.revoke(.templateShare)

        XCTAssertFalse(ledger.isGranted(.templateShare))
        XCTAssertTrue(ledger.isGranted(.trainingShare), "revoking the share must not disable local retention")
    }

    /// The dashboard's default must match the flag the subsystem actually reads, or it shows a lie.
    func testTemplateShareDefaultMatchesFeatureFlag() {
        let defaults = freshDefaults()
        XCTAssertEqual(ConsentKind.templateShare.defaultGranted,
                       FeatureFlags.persistedShareTrainingData(defaults: defaults))
    }

    /// Revoking through the ledger writes the canonical key the uploader gate reads, so the revocation is
    /// real (not a parallel state the subsystem ignores).
    func testRevokingTemplateShareDisablesTheUploaderGate() {
        let defaults = freshDefaults()
        let ledger = ConsentLedger(defaults: defaults)

        ledger.revoke(.templateShare)

        XCTAssertFalse(FeatureFlags.persistedShareTrainingData(defaults: defaults))
    }

    /// The "Help improve Ghawazi" toggle writes the key itself via `@AppStorage`, so by the time its
    /// `onChange` fires the state has already flipped. `recordExternalChange` must still record it.
    func testRecordExternalChangeLedgersAnAlreadyWrittenFlip() {
        let defaults = freshDefaults()
        let ledger = ConsentLedger(defaults: defaults)

        // Simulate the @AppStorage write that happens before onChange runs.
        defaults.set(false, forKey: ConsentKind.templateShare.defaultsKey)
        // `setGranted` would see no transition here — that was the bug.
        ledger.setGranted(.templateShare, false)
        XCTAssertTrue(ledger.events(for: .templateShare).isEmpty)

        ledger.recordExternalChange(.templateShare, false)

        let events = ledger.events(for: .templateShare)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.granted, false)
    }

    /// A re-tap that lands on the same value must not add a duplicate audit entry.
    func testRecordExternalChangeIsIdempotentForTheSameValue() {
        let defaults = freshDefaults()
        let ledger = ConsentLedger(defaults: defaults)

        ledger.recordExternalChange(.templateShare, false)
        ledger.recordExternalChange(.templateShare, false)
        XCTAssertEqual(ledger.events(for: .templateShare).count, 1)

        ledger.recordExternalChange(.templateShare, true)
        XCTAssertEqual(ledger.events(for: .templateShare).count, 2)
        XCTAssertEqual(ledger.lastEvent(for: .templateShare)?.granted, true)
    }

    /// Every consent kind must map to a distinct governing key — two kinds sharing one key is exactly the
    /// failure SEC-282 fixed, and this guards against it reappearing when a case is added.
    func testEveryConsentKindHasItsOwnGoverningKey() {
        let keys = ConsentKind.allCases.map(\.defaultsKey)
        XCTAssertEqual(Set(keys).count, keys.count)
    }
}
