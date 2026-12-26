// v0.13.7 — cloud AI client: endpoint construction + token gating (no network in unit tests).
// AI-2 (below): the `post` chokepoint's bounded 429/retry_after backoff, driven by an offline HTTP stub
// that replays a SEQUENCE of canned responses so a test can see "429 then 200" or "429 all the way
// through" without a real network. Mirrors `EgressLedgerWiringTests`' single-response `StubURLProtocol`.
import XCTest
@testable import Ghawazi

/// Replays one canned status/body/header set per request (repeating the last once exhausted) and counts
/// how many requests it saw, so AI-2 retry tests can assert both the eventual outcome and the exact
/// number of attempts the bounded backoff made.
private final class SequencedAIStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Step { let status: Int; let body: Data; let headers: [String: String]
        init(status: Int, body: Data, headers: [String: String] = [:]) {
            self.status = status; self.body = body; self.headers = headers
        }
    }
    nonisolated(unsafe) static var steps: [Step] = []
    nonisolated(unsafe) static var requestCount = 0
    /// AI-1: every request body this stub has seen, in order — lets a test assert exactly what
    /// `CloudAIClient.post` sent (e.g. that `known`/`missing` were actually encoded), without a real
    /// network. `httpBody` on the captured `URLRequest` (not `request` — the property below) is what
    /// `URLSession` hands the protocol for a small, non-streamed body like these JSON payloads.
    nonisolated(unsafe) static var capturedBodies: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let index = min(Self.requestCount, max(Self.steps.count - 1, 0))
        Self.requestCount += 1
        if let body = request.httpBody {
            Self.capturedBodies.append(body)
        } else if let stream = request.httpBodyStream {
            // URLSession sometimes hands the protocol a body stream instead of `httpBody` even for
            // small, non-chunked payloads (request-construction-path dependent) — drain it so capture
            // doesn't silently no-op while the real request/response cycle still completes normally.
            Self.capturedBodies.append(Self.drain(stream))
        }
        let step = Self.steps.isEmpty ? Step(status: 200, body: Data()) : Self.steps[index]
        var headers = step.headers
        headers["Content-Type"] = headers["Content-Type"] ?? "application/json"
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.invalid")!,
            statusCode: step.status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: step.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset() { steps = []; requestCount = 0; capturedBodies = [] }

    private static func drain(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }

    /// A session whose ONLY transport is this stub.
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SequencedAIStubURLProtocol.self]
        return URLSession(configuration: config)
    }
}

final class CloudAIClientEndpointTests: XCTestCase {

    private let config = SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon")

    func testFunctionURLBuildsUnderGateway() {
        XCTAssertEqual(CloudAIClient.functionURL(config, name: "ai-extract").absoluteString,
                       "https://demo.supabase.example.invalid/functions/v1/ai-extract")
        XCTAssertEqual(CloudAIClient.functionURL(config, name: "ai-suggest-regex").absoluteString,
                       "https://demo.supabase.example.invalid/functions/v1/ai-suggest-regex")
    }

    func testAvailabilityRequiresToken() {
        // SEC-12: availability now also requires the explicit cloud-AI opt-in (cloudConsent), so it is
        // passed { true } here to isolate the token check.
        XCTAssertFalse(CloudAIClient(config: config, accessToken: { nil }, cloudConsent: { true }).isAvailable)
        XCTAssertTrue(CloudAIClient(config: config, accessToken: { "token" }, cloudConsent: { true }).isAvailable)
        // Without consent, even a valid token is not enough (SEC-12).
        XCTAssertFalse(CloudAIClient(config: config, accessToken: { "token" }, cloudConsent: { false }).isAvailable)
    }

    func testCloudMethodsReturnNilWithoutToken() async {
        // No token → every call short-circuits to nil (never hits the network).
        let client = CloudAIClient(config: config, accessToken: { nil })
        let extraction = await client.extractTransaction(rawMessage: "Card debited 5.000", senderId: nil)
        XCTAssertNil(extraction)
        let canonical = await client.normalizeMerchant("LULU HYPERMARKET BARKA")
        XCTAssertNil(canonical)
        let regex = await client.suggestRegex(rawMessage: "x", amountText: "5.000", direction: .debit,
                                              balanceText: nil, language: .english, bankId: nil)
        XCTAssertNil(regex)
    }

    func testKnownAwareOverloadReturnsNilWithoutToken() async {
        let client = CloudAIClient(config: config, accessToken: { nil })
        let extraction = await client.extractTransaction(
            rawMessage: "Card debited 5.000", senderId: nil,
            known: AIContract.AIKnownFields(amount: "5.000"), missing: [.merchant]
        )
        XCTAssertNil(extraction)
    }

    // MARK: - AI-1: the wire request carries `known`/`missing`; the reply merges over `known`

    override func setUp() {
        super.setUp()
        SequencedAIStubURLProtocol.reset()
    }

    private static let onlyMerchantBody = #"{"merchant":"Lulu","confidence":"medium"}"#.data(using: .utf8)!

    func testExtractionRequestOmitsKnownAndMissingWhenCalledViaTheTwoArgumentMethod() async throws {
        SequencedAIStubURLProtocol.steps = [.init(status: 200, body: Self.successBody)]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })
        _ = await client.extractTransaction(rawMessage: "Card debited OMR 5.000", senderId: nil)

        let bodyData = try XCTUnwrap(SequencedAIStubURLProtocol.capturedBodies.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertNil(body["known"], "nothing known -> no `known` key on the wire (byte-identical to pre-AI-1)")
        XCTAssertNil(body["missing"], "everything missing -> no `missing` key either (server defaults to ALL)")
    }

    func testExtractionRequestIncludesKnownAndMissingWhenProvided() async throws {
        SequencedAIStubURLProtocol.steps = [.init(status: 200, body: Self.onlyMerchantBody)]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })
        let known = AIContract.AIKnownFields(amount: "5.000", currency: "OMR", direction: "debit", date: "2026-06-12")
        _ = await client.extractTransaction(
            rawMessage: "Card debited OMR 5.000", senderId: nil, known: known, missing: [.merchant]
        )

        let bodyData = try XCTUnwrap(SequencedAIStubURLProtocol.capturedBodies.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let wireKnown = try XCTUnwrap(body["known"] as? [String: Any])
        XCTAssertEqual(wireKnown["amount"] as? String, "5.000")
        XCTAssertEqual(wireKnown["currency"] as? String, "OMR")
        XCTAssertEqual(wireKnown["direction"] as? String, "debit")
        XCTAssertNil(wireKnown["merchant"], "merchant was NOT known, so it must not appear in `known`")
        XCTAssertEqual(body["missing"] as? [String], ["merchant"])
    }

    func testExtractionRequestNarrowsAMissingSetOutsideAiExtractable() async throws {
        // A caller-supplied `missing` that (harmlessly) includes an out-of-scope kind — e.g. straight from
        // `ParseResult.missingFields`, which can carry `.institution`/`.accountRef`/`.balance` — must be
        // narrowed before it ever reaches the wire.
        SequencedAIStubURLProtocol.steps = [.init(status: 200, body: Self.onlyMerchantBody)]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })
        _ = await client.extractTransaction(
            rawMessage: "x", senderId: nil, known: .none, missing: [.merchant, .institution, .accountRef]
        )
        let bodyData = try XCTUnwrap(SequencedAIStubURLProtocol.capturedBodies.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(body["missing"] as? [String], ["merchant"], "institution/accountRef are not ai-extract fields")
    }

    func testExtractionMergesKnownOverAPartialReply() async {
        // The server, told amount/direction/date were already known, replies with ONLY merchant (as the
        // AI-1-constrained schema guarantees). The final extraction must still carry the KNOWN amount,
        // even though the server never sent it back.
        SequencedAIStubURLProtocol.steps = [.init(status: 200, body: Self.onlyMerchantBody)]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })
        let known = AIContract.AIKnownFields(amount: "5.000", currency: "OMR", direction: "debit", date: "25/05/2026")
        let extraction = await client.extractTransaction(
            rawMessage: "Card debited OMR 5.000 at LULU on 25/05/2026", senderId: nil,
            known: known, missing: [.merchant]
        )
        XCTAssertEqual(extraction?.amount?.amountMinor, 5_000, "the known amount, never echoed by the server")
        XCTAssertEqual(extraction?.direction, .debit)
        XCTAssertEqual(extraction?.merchant, "Lulu", "merchant came from the (constrained) reply")
    }

    // MARK: - AI-2: honour retry_after + bounded backoff on a 429 from the `post` chokepoint

    override func tearDown() {
        SequencedAIStubURLProtocol.reset()
        super.tearDown()
    }

    private static let successBody =
        #"{"amount":"5.000","direction":"debit","date":"2026-01-15","merchant":"Lulu","confidence":"high"}"#
            .data(using: .utf8)!

    func testExtractRetriesOnceOnRateLimitedThenSucceeds() async {
        // First response: this endpoint's own rate_limited 429 WITH retry_after (AI-2's server-side half).
        // Second response: a normal success. The bounded backoff should retry exactly once and return the
        // decoded extraction, not give up on the first 429.
        SequencedAIStubURLProtocol.steps = [
            .init(status: 429, body: #"{"error":"rate_limited","retry_after":0}"#.data(using: .utf8)!),
            .init(status: 200, body: Self.successBody),
        ]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })

        let extraction = await client.extractTransaction(rawMessage: "Card debited OMR 5.000", senderId: nil)

        XCTAssertEqual(SequencedAIStubURLProtocol.requestCount, 2, "one retry after honouring retry_after")
        XCTAssertNotNil(extraction, "the retry must surface the eventual success, not the first 429")
        XCTAssertEqual(extraction?.direction, .debit)
    }

    func testExtractRetriesOnDailyCapExceededTooNotOnlyRateLimited() async {
        // AI-2 covers BOTH of this endpoint's own 429 error codes, not just rate_limited.
        SequencedAIStubURLProtocol.steps = [
            .init(status: 429, body: #"{"error":"daily_cap_exceeded","retry_after":0}"#.data(using: .utf8)!),
            .init(status: 200, body: Self.successBody),
        ]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })

        let extraction = await client.extractTransaction(rawMessage: "Card debited OMR 5.000", senderId: nil)

        XCTAssertEqual(SequencedAIStubURLProtocol.requestCount, 2)
        XCTAssertNotNil(extraction)
    }

    func testExtractGivesUpAfterBoundedAttemptsOnPersistentRateLimit() async {
        // A server that NEVER clears must not be retried forever — the backoff is bounded.
        SequencedAIStubURLProtocol.steps = [
            .init(status: 429, body: #"{"error":"rate_limited","retry_after":0}"#.data(using: .utf8)!),
        ]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })

        let extraction = await client.extractTransaction(rawMessage: "Card debited OMR 5.000", senderId: nil)

        XCTAssertNil(extraction, "exhausting the bounded retries must still degrade to nil, never hang")
        XCTAssertEqual(SequencedAIStubURLProtocol.requestCount, CloudAIClient.aiMaxAttempts,
                       "must stop at the bounded attempt count, not retry indefinitely")
    }

    func testExtractDoesNotRetryOnNon429Failure() async {
        // A hard 500 is NOT the transient case AI-2 targets — no retry, single request, straight to nil.
        SequencedAIStubURLProtocol.steps = [.init(status: 500, body: Data())]
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true })

        let extraction = await client.extractTransaction(rawMessage: "Card debited OMR 5.000", senderId: nil)

        XCTAssertNil(extraction)
        XCTAssertEqual(SequencedAIStubURLProtocol.requestCount, 1, "a non-429 failure must not be retried")
    }

    func testExtractInvokesOnRetryWaitBeforeRetrying() async {
        SequencedAIStubURLProtocol.steps = [
            .init(status: 429, body: #"{"error":"rate_limited","retry_after":0}"#.data(using: .utf8)!),
            .init(status: 200, body: Self.successBody),
        ]
        let retryFired = expectation(description: "onRetryWait fired before the retry")
        let client = CloudAIClient(config: config, accessToken: { "token" },
                                   session: SequencedAIStubURLProtocol.session(), cloudConsent: { true },
                                   onRetryWait: { retryFired.fulfill() })

        _ = await client.extractTransaction(rawMessage: "Card debited OMR 5.000", senderId: nil)

        await fulfillment(of: [retryFired], timeout: 1)
    }

    func testConsentRevokedDuringBackoffPreventsSecondRequest() async {
        SequencedAIStubURLProtocol.steps = [
            .init(status: 429, body: #"{"error":"rate_limited","retry_after":0}"#.data(using: .utf8)!),
            .init(status: 200, body: Self.successBody)
        ]
        let consent = InMemoryTokenStore(AuthSession(userId: "fixture", accessToken: "fixture",
                                                    refreshToken: "fixture", expiresAt: .distantFuture))
        let client = CloudAIClient(config: config, accessToken: { "fixture" },
                                   session: SequencedAIStubURLProtocol.session(),
                                   cloudConsent: { consent.load() != nil },
                                   onRetryWait: { consent.clear() })
        let result = await client.extractTransaction(rawMessage: "synthetic", senderId: nil)
        XCTAssertNil(result)
        XCTAssertEqual(SequencedAIStubURLProtocol.requestCount, 1)
    }

    func testExtractHonoursServerRetryAfterOverExponentialFallback() {
        // Pure-function coverage of the parse itself (no network): a well-formed retry_after body yields
        // exactly that value; a malformed/absent one falls back to the exponential shape.
        let withHint = #"{"error":"rate_limited","retry_after":3}"#.data(using: .utf8)!
        XCTAssertEqual(CloudAIClient.retryAfterSeconds(from: withHint), 3)

        let malformed = #"{"error":"rate_limited"}"#.data(using: .utf8)!
        XCTAssertNil(CloudAIClient.retryAfterSeconds(from: malformed))

        let negative = #"{"error":"rate_limited","retry_after":-5}"#.data(using: .utf8)!
        XCTAssertNil(CloudAIClient.retryAfterSeconds(from: negative), "a negative hint must be rejected, not honoured")
    }
}
