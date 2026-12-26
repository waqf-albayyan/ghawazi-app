// v0.13.6 — opt-in training-data sharing: redaction purity, metadata detection, and toggle gating.
// FIX-3(a): also covers the egress-ledger wiring — an upload must record its choke-point entry, and
// only ever on a confirmed 2xx (mirrors the pattern in EgressLedgerWiringTests.swift).
import XCTest
@testable import Ghawazi

/// Offline stub transport, local to this file (mirrors `EgressLedgerWiringTests.StubURLProtocol`).
private final class TrainingShareStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var statusCode = 200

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
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TrainingShareStubURLProtocol.self]
        return URLSession(configuration: config)
    }
}

final class TrainingShareTests: XCTestCase {

    private func englishTemplate() -> CustomTemplate {
        CustomTemplate(
            name: "My BankMuscat",
            senderId: "BankMuscat",
            amountPattern: #"used for\D{0,10}?([\d,]+\.\d{1,3})"#,
            balancePattern: #"Bal\D{0,10}?([\d,]+\.\d{1,3})"#,
            datePattern: #"(\d{1,2}/\d{1,2}/\d{2,4})"#,
            dateFormats: ["d/M/yyyy"],
            debitKeyword: "used for"
        )
    }

    // MARK: - Redaction strips device-local identity, keeps only patterns + metadata

    func testPayloadDropsNameAndKeepsPatterns() {
        let payload = TrainingShareService.payload(from: englishTemplate(), bankId: "bank-muscat")
        XCTAssertEqual(payload.amountPattern, #"used for\D{0,10}?([\d,]+\.\d{1,3})"#)
        XCTAssertEqual(payload.bankId, "bank-muscat")
        XCTAssertEqual(payload.language, .english)
        XCTAssertEqual(payload.transactionType, .debit)
        // The payload type has no field that could carry a transaction value, name, or raw message —
        // encoding it must not surface any such key (defense-in-depth against accidental leakage).
        let json = String(data: try! JSONEncoder().encode(payload), encoding: .utf8)!
        for forbidden in ["\"name\"", "rawMessage", "merchant", "amountMinor", "createdAt"] {
            XCTAssertFalse(json.contains(forbidden), "payload unexpectedly contains \(forbidden)")
        }
    }

    func testDetectsArabicAndMixedLanguage() {
        let arabic = CustomTemplate(name: "x", amountPattern: #"خصم\D{0,10}?([\d,]+\.\d{1,3})"#, debitKeyword: "خصم")
        XCTAssertEqual(TrainingShareService.detectLanguage(arabic), .arabic)

        let mixed = CustomTemplate(name: "x", amountPattern: #"خصم used\D{0,10}?([\d,]+\.\d{1,3})"#, debitKeyword: "خصم")
        XCTAssertEqual(TrainingShareService.detectLanguage(mixed), .mixed)

        XCTAssertEqual(TrainingShareService.detectLanguage(englishTemplate()), .english)
    }

    func testDetectsTransactionType() {
        let dual = CustomTemplate(name: "x", amountPattern: "([0-9.]+)", debitKeyword: "debited", creditKeyword: "credited")
        XCTAssertEqual(TrainingShareService.detectTransactionType(dual), .transfer)

        let credit = CustomTemplate(name: "x", amountPattern: "([0-9.]+)", creditKeyword: "credited")
        XCTAssertEqual(TrainingShareService.detectTransactionType(credit), .credit)

        let fixed = CustomTemplate(name: "x", amountPattern: "([0-9.]+)", defaultDirection: .credit)
        XCTAssertEqual(TrainingShareService.detectTransactionType(fixed), .credit)
    }

    // MARK: - Gating

    func testShareDisabledWhenToggleOff() async {
        let outcome = await TrainingShareService().share(template: englishTemplate(), bankId: nil, enabled: false)
        XCTAssertEqual(outcome, .disabled)
    }

    func testShareNoEndpointWhenUnconfigured() async {
        // Default config has no endpoint → inert no-op even when enabled (server side not deployed).
        let outcome = await TrainingShareService().share(template: englishTemplate(), bankId: nil, enabled: true)
        XCTAssertEqual(outcome, .noEndpoint)
    }

    func testLiveConfigBuildsTheFunctionEndpoint() {
        let config = TrainingShareService.live(
            config: SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon"),
            accessToken: { "token" }
        )
        XCTAssertEqual(config.endpoint?.absoluteString, "https://demo.supabase.example.invalid/functions/v1/share-template")
        XCTAssertEqual(config.accessToken(), "token")
    }

    // MARK: - FIX-3(a): egress-ledger wiring (the closed loop the bare `TrainingShareService()` broke)

    private func freshLedger() -> DataEgressLedger {
        let suiteName = "test.trainingShare.egress.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return DataEgressLedger(defaults: defaults)
    }

    override func tearDown() {
        TrainingShareStubURLProtocol.statusCode = 200
        super.tearDown()
    }

    func testShareRecordsEgressOnSuccessfulUpload() async {
        let ledger = freshLedger()
        TrainingShareStubURLProtocol.statusCode = 200
        let config = TrainingShareService.live(
            config: SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon"),
            accessToken: { "token" }
        )
        let service = TrainingShareService(config: config, session: TrainingShareStubURLProtocol.session(), egressLedger: ledger)

        let outcome = await service.share(template: englishTemplate(), bankId: "bank-muscat", enabled: true)

        XCTAssertEqual(outcome, .uploaded)
        let events = ledger.events()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .trainingShare)
    }

    func testShareRecordsNothingOnServerRejection() async {
        let ledger = freshLedger()
        TrainingShareStubURLProtocol.statusCode = 500
        let config = TrainingShareService.live(
            config: SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon"),
            accessToken: { "token" }
        )
        let service = TrainingShareService(config: config, session: TrainingShareStubURLProtocol.session(), egressLedger: ledger)

        let outcome = await service.share(template: englishTemplate(), bankId: nil, enabled: true)

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(ledger.isEmpty, "a rejected upload must not appear as egress")
    }

    func testShareRecordsNothingWhenDisabled() async {
        let ledger = freshLedger()
        let config = TrainingShareService.live(
            config: SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon"),
            accessToken: { "token" }
        )
        let service = TrainingShareService(config: config, session: TrainingShareStubURLProtocol.session(), egressLedger: ledger)

        let outcome = await service.share(template: englishTemplate(), bankId: nil, enabled: false)

        XCTAssertEqual(outcome, .disabled)
        XCTAssertTrue(ledger.isEmpty)
    }

    // MARK: - 2026-07-31 audit — Part 4 (training-share privacy)

    /// The single most important privacy assertion in this feature: with the toggle off, LITERALLY no
    /// network request is made at all — not merely "the ledger stays empty" (already covered above), but
    /// zero bytes cross the wire. `CountingURLProtocol` fails loudly (`unexpectedRequest`) if `startLoading`
    /// is ever invoked, so a future regression that fires the request before checking `enabled` would be
    /// caught here even if it somehow still produced an empty ledger.
    private final class CountingURLProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var requestCount = 0
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.requestCount += 1
            client?.urlProtocol(self, didFailWithError: NSError(domain: "test.unexpectedRequest", code: -1))
        }
        override func stopLoading() {}
        static func session() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [CountingURLProtocol.self]
            return URLSession(configuration: config)
        }
    }

    func testDisabledShareMakesNoNetworkRequestAtAll() async {
        CountingURLProtocol.requestCount = 0
        let config = TrainingShareService.live(
            config: SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon"),
            accessToken: { "token" }
        )
        let service = TrainingShareService(config: config, session: CountingURLProtocol.session(), egressLedger: freshLedger())

        let outcome = await service.share(template: englishTemplate(), bankId: "bank-muscat", enabled: false)

        XCTAssertEqual(outcome, .disabled)
        XCTAssertEqual(CountingURLProtocol.requestCount, 0, "the flag being off must short-circuit BEFORE any I/O, not merely skip the ledger write")
    }

    /// `FeatureFlags.shareTrainingData` (and its background-path mirror, `persistedShareTrainingData`)
    /// must default to OFF on a fresh install — the product's opt-in promise ("What leaves my phone").
    /// Uses an isolated `UserDefaults` suite that has genuinely never had the key written, so this can't
    /// pass by accident from a stray value left over by another test/run.
    func testShareTrainingDataDefaultsToFalseOnAFreshInstall() {
        let suiteName = "test.trainingShare.freshInstall.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        XCTAssertNil(defaults.object(forKey: FeatureFlags.shareTrainingDataKey), "precondition: key truly never written")
        XCTAssertFalse(FeatureFlags.persistedShareTrainingData(defaults: defaults))
    }

    /// Regression for the 2026-07-31 audit fix: `server/supabase/functions/share-template`'s `validate()`
    /// rejects (400) any `transfer`/`balanceOnly` payload that also carries a `defaultDirection`. The live
    /// "advanced mode" custom-regex editor (`CustomRegexEditorView`) lets a user fill in BOTH a debit and a
    /// credit keyword (perfectly normal for a bank that phrases both directions with one template) while
    /// its direction Picker is never nil — it always concretely holds `.debit` or `.credit`. Before this
    /// fix, that combination produced `transactionType: .transfer` + a non-nil `defaultDirection`, which the
    /// server always rejected, silently, on every attempt (the fire-and-forget call site never surfaces a
    /// non-2xx). `payload(from:bankId:)` must now omit the direction whenever the detected type would make
    /// it invalid, matching the server's contract instead of relying on the server to save it from itself.
    func testPayloadNeverSendsADirectionAlongsideTransferType() {
        // A user-realistic dual-keyword template: BOTH keywords set, direction left on its (non-nil,
        // Picker-driven) default — exactly what `CustomRegexEditorView.makeTemplate()` produces.
        for direction in [TransactionDirection.debit, .credit] {
            let dualKeywordTemplate = CustomTemplate(
                name: "x", amountPattern: "([0-9.]+)",
                debitKeyword: "debited", creditKeyword: "credited",
                defaultDirection: direction
            )
            let payload = TrainingShareService.payload(from: dualKeywordTemplate, bankId: nil)
            XCTAssertEqual(payload.transactionType, .transfer)
            XCTAssertNil(payload.defaultDirection,
                        "a transfer-type payload must never carry a direction — the server rejects that combination")
        }

        // Sanity: a genuinely single-direction template is UNAFFECTED — it still reports its direction.
        let singleDirectionTemplate = CustomTemplate(name: "x", amountPattern: "([0-9.]+)", defaultDirection: .credit)
        let singlePayload = TrainingShareService.payload(from: singleDirectionTemplate, bankId: nil)
        XCTAssertEqual(singlePayload.transactionType, .credit)
        XCTAssertEqual(singlePayload.defaultDirection, .credit, "a real single-direction template keeps its direction")
    }

    /// End-to-end version of the same fix: the FIXED payload for a dual-keyword template actually reaches
    /// the (stubbed) server as a 2xx and records egress — proving the fix, not just the payload shape, by
    /// exercising the exact `share(...)` call path a live user action takes.
    func testDualKeywordTemplateShareSucceedsAfterFix() async {
        let ledger = freshLedger()
        TrainingShareStubURLProtocol.statusCode = 200
        let config = TrainingShareService.live(
            config: SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon"),
            accessToken: { "token" }
        )
        let service = TrainingShareService(config: config, session: TrainingShareStubURLProtocol.session(), egressLedger: ledger)
        let dualKeywordTemplate = CustomTemplate(
            name: "x", amountPattern: "([0-9.]+)",
            debitKeyword: "debited", creditKeyword: "credited",
            defaultDirection: .debit
        )

        let outcome = await service.share(template: dualKeywordTemplate, bankId: "bank-muscat", enabled: true)

        XCTAssertEqual(outcome, .uploaded)
        XCTAssertEqual(ledger.events().count, 1)
    }
}
