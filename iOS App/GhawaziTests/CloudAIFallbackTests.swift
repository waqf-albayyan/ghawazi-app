// makeAIClient's cloud fallback — that it reaches buyers below iOS 26, and that no gate leaks.
import XCTest
@testable import Ghawazi

/// On-device AI needs Apple Intelligence support while the deployment target is 17.0, so for most launch
/// devices the on-device client reports `.deviceUnsupported`. Before the fallback existed, those premium
/// buyers got nothing from a paywall row that sells "AI categorization & extraction". These tests pin the
/// resulting selection rules — especially the ones that must NOT send data off-device.
final class CloudAIFallbackTests: XCTestCase {

    /// Stands in for a constructed-and-usable CloudAIClient. Only `availability` is implemented — the
    /// protocol defaults the rest to "no useful answer", and these tests only exercise SELECTION, never
    /// inference.
    private struct StubCloud: AIClient {
        var availability: AIAvailability = .available
    }

    func testWithoutVerifiedCloudGrantOnlyLocalAIIsAvailable() {
        let capable = EntitlementService.makeAIClient(deviceCapable: .available)
        XCTAssertTrue(capable.isAvailable)
        let unsupported = EntitlementService.makeAIClient(deviceCapable: .unsupported)
        XCTAssertFalse(unsupported.isAvailable)
        XCTAssertEqual(unsupported.availability.unavailableReason, .deviceUnsupported)
    }

    // MARK: - The fallback itself

    func testVerifiedCloudAvailableOnUnsupportedDevice() {
        let client = EntitlementService.makeAIClient(
            userEnabled: true, deviceCapable: .unsupported, cloudFallback: StubCloud()
        )
        XCTAssertTrue(client.isAvailable, "a premium buyer below iOS 26 must still get the AI they paid for")
    }

    func testCapableDevicePrefersLocalModel() {
        let client = EntitlementService.makeAIClient(
            userEnabled: true, deviceCapable: .available, cloudFallback: StubCloud()
        )
        XCTAssertTrue(client.isAvailable)
        XCTAssertFalse(client is StubCloud, "on-device is free, private and offline — it must win when it can serve")
    }

    func testRetiredFlagCannotEnableCloudFallbackAfterExpiry() {
        let user = UUID()
        let grant = VerifiedCloudAIGrant(userID: user, lifetime: true, premiumExpiresAt: .distantPast, cloudAI: true)
        let client = EntitlementService.makeAIClient(
            userEnabled: true, deviceCapable: .unsupported,
            cloudFallback: grant.allows(sessionUserID: user, consent: true, now: Date()) ? StubCloud() : nil
        )
        XCTAssertFalse(client.isAvailable)
    }

    // MARK: - Gates that must not leak

    /// A cloud client whose OWN consent gate said no — what `CloudAIClient.availability` reports when
    /// `ghawazi.aiCloudConsent` is off (the default). Nothing may reach it.
    private static let unconsentedCloud = StubCloud(availability: .unavailable(.disabledByUser))

    /// The important one. `userEnabled` is the ON-DEVICE toggle; the cloud tier has its own separate
    /// opt-in. With both off, nothing may run and nothing may leave the device.
    func testBothTogglesOffSilencesEveryTier() {
        let client = EntitlementService.makeAIClient(
            userEnabled: false, deviceCapable: .available,
            cloudFallback: Self.unconsentedCloud
        )
        XCTAssertFalse(client.isAvailable, "user said no to both tiers — neither may answer")
        XCTAssertEqual(client.availability.unavailableReason, .disabledByUser)
    }

    func testBothTogglesOffOnAnIncapableDeviceAlsoStaysOff() {
        let client = EntitlementService.makeAIClient(
            userEnabled: false, deviceCapable: .unsupported,
            cloudFallback: Self.unconsentedCloud
        )
        XCTAssertFalse(client.isAvailable)
    }

    /// The regression this file previously pinned backwards. The two Settings switches are independent:
    /// turning "On-device AI" off used to short-circuit `makeAIClient` and drop the cloud client entirely,
    /// so a user who turned on-device off and "Cloud AI fallback" ON got a silently inert toggle. Cloud's
    /// own consent gate (checked in its `availability`, stubbed `.available` here) is what authorises
    /// off-device transmission — not the on-device switch.
    func testOnDeviceOffStillReachesAnExplicitlyConsentedCloud() {
        let client = EntitlementService.makeAIClient(
            userEnabled: false, deviceCapable: .available, cloudFallback: StubCloud()
        )
        XCTAssertTrue(client.isAvailable, "cloud AI was explicitly enabled — the on-device switch must not veto it")
    }

    // MARK: - AI-1: the additive known/missing overload never breaks a stub that only reports availability

    /// `StubCloud` overrides nothing but `availability` — proving the AI-1 four-argument
    /// `extractTransaction(rawMessage:senderId:known:missing:)` overload's default (delegate to the
    /// two-argument method, itself defaulted to `nil`) keeps a minimal conformer usable through the
    /// selection helper without any changes here.
    func testSelectedClientStillAnswersTheKnownAwareOverloadWithNoOpinion() async {
        let client = EntitlementService.makeAIClient(
            userEnabled: true, deviceCapable: .unsupported, cloudFallback: StubCloud()
        )
        let result = await client.extractTransaction(
            rawMessage: "x", senderId: nil,
            known: AIContract.AIKnownFields(amount: "5.000"), missing: [.merchant]
        )
        XCTAssertNil(result, "StubCloud has no opinion on any extraction, known-aware or not")
    }

    /// With no cloud path (local-only build, signed out, or consent withheld), the on-device reason must
    /// survive so callers keep showing the right explanation instead of a generic failure.
    func testNoCloudPathPreservesTheOnDeviceReason() {
        let client = EntitlementService.makeAIClient(
            userEnabled: true, deviceCapable: .unsupported,
            cloudFallback: UnavailableAIClient(reason: .requiresPremium)
        )
        XCTAssertFalse(client.isAvailable)
        XCTAssertEqual(
            client.availability.unavailableReason, .deviceUnsupported,
            "the surfaced reason must describe the on-device path the user can act on"
        )
    }
}

// MARK: - FIX-2: runtime (per-CALL) fallback, not a one-time construction-time choice
//
// Before FIX-2, `makeAIClient` picked on-device XOR cloud once, at construction — so an on-device
// extraction that ran but returned `nil` (a genuine miss, a thrown error swallowed to `nil` by `try?` at
// the extractor boundary, or the extractor's own bounded ~12s timeout racing to `nil`) got NOTHING; cloud
// was never retried. `CompositeAIClient` now makes that choice on every call instead.
final class CompositeAIClientRuntimeFallbackTests: XCTestCase {

    /// Tracks whether/how often it was actually called, and returns a fixed result. `@unchecked Sendable`
    /// + a lock, matching the pattern the app's own test-adjacent recorders use (e.g. `PinFailureTelemetry`).
    private final class TrackingAIClient: AIClient, @unchecked Sendable {
        let availability: AIAvailability
        private let resultToReturn: AIExtraction?
        private let lock = NSLock()
        private var _callCount = 0
        var callCount: Int { lock.lock(); defer { lock.unlock() }; return _callCount }

        init(availability: AIAvailability, result: AIExtraction? = nil) {
            self.availability = availability
            self.resultToReturn = result
        }

        func extractTransaction(
            rawMessage: String, senderId: String?, known: AIContract.AIKnownFields, missing: Set<ParsedFieldKind>
        ) async -> AIExtraction? {
            lock.lock(); _callCount += 1; lock.unlock()
            return resultToReturn
        }
    }

    private func sampleExtraction() -> AIExtraction {
        AIExtraction(amount: Money(amountMinor: 1_000, currency: .omr), direction: .debit,
                     date: Date(timeIntervalSince1970: 0), confidence: .high)
    }

    // MARK: - on-device unavailable → cloud used

    func testOnDeviceUnavailableUsesCloud() async {
        let onDevice = TrackingAIClient(availability: .unavailable(.deviceUnsupported))
        let cloud = TrackingAIClient(availability: .available, result: sampleExtraction())
        let client = CompositeAIClient(onDevice: onDevice, cloud: cloud)

        let result = await client.extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertNotNil(result)
        XCTAssertEqual(onDevice.callCount, 0, "an unavailable on-device tier must not be called at all")
        XCTAssertEqual(cloud.callCount, 1)
    }

    // MARK: - on-device throws / times out → cloud used
    //
    // `AIClient`'s methods are non-throwing (`async -> T?`) by design — every real conformer already
    // collapses a thrown error or a bounded timeout to `nil` before it ever reaches this protocol boundary
    // (see `OnDeviceTransactionExtractor.extract`'s `try?` and its 12s `withTaskGroup` race). So "on-device
    // ran, available, but produced nil" is the ONE observable shape both a throw and a timeout take here —
    // this test exercises exactly that shape for both.

    func testOnDeviceThrowingFallsThroughToCloud() async {
        // Stands in for "on-device attempted extraction and threw" — swallowed to `nil` by the on-device
        // extractor's own `try?` before `CompositeAIClient` ever sees it.
        let onDevice = TrackingAIClient(availability: .available, result: nil)
        let cloud = TrackingAIClient(availability: .available, result: sampleExtraction())
        let client = CompositeAIClient(onDevice: onDevice, cloud: cloud)

        let result = await client.extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertNotNil(result)
        XCTAssertEqual(onDevice.callCount, 1, "on-device is tried first")
        XCTAssertEqual(cloud.callCount, 1, "cloud is tried because on-device fell through")
    }

    func testOnDeviceTimingOutFallsThroughToCloud() async {
        // Stands in for "on-device attempted extraction and hit its own bounded timeout" — also resolved
        // to `nil` before reaching `CompositeAIClient`. Same observable shape as the throw case above;
        // pinned as its own test so the audit's three named scenarios each have a named regression guard.
        let onDevice = TrackingAIClient(availability: .available, result: nil)
        let cloud = TrackingAIClient(availability: .available, result: sampleExtraction())
        let client = CompositeAIClient(onDevice: onDevice, cloud: cloud)

        let result = await client.extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertNotNil(result)
        XCTAssertEqual(cloud.callCount, 1)
    }

    // MARK: - on-device returns a result → cloud NOT called

    func testOnDeviceReturningAResultSkipsCloud() async {
        let onDevice = TrackingAIClient(availability: .available, result: sampleExtraction())
        let cloud = TrackingAIClient(availability: .available, result: sampleExtraction())
        let client = CompositeAIClient(onDevice: onDevice, cloud: cloud)

        _ = await client.extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertEqual(onDevice.callCount, 1)
        XCTAssertEqual(cloud.callCount, 0, "on-device answered — cloud must not even be attempted")
    }

    // MARK: - both tiers disabled → neither called

    /// The real privacy guarantee, end-to-end through the real factory: with the on-device toggle off AND
    /// cloud's own consent gate reporting unavailable, no tier is reached and nothing leaves the device.
    /// A tracking double stands in for the cloud client that must never be called.
    func testMakeAIClientNeverCallsEitherTierWhenBothTogglesAreOff() async {
        let cloud = TrackingAIClient(availability: .unavailable(.disabledByUser), result: sampleExtraction())
        let client = EntitlementService.makeAIClient(
            userEnabled: false, deviceCapable: .available, cloudFallback: cloud
        )
        let result = await client.extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertNil(result)
        XCTAssertEqual(cloud.callCount, 0, "cloud consent withheld — cloud must never be reached")
    }

    /// The counterpart: on-device off but cloud explicitly consented → cloud IS reached and answers.
    func testMakeAIClientCallsConsentedCloudWhenOnDeviceIsOff() async {
        let cloud = TrackingAIClient(availability: .available, result: sampleExtraction())
        let client = EntitlementService.makeAIClient(
            userEnabled: false, deviceCapable: .available, cloudFallback: cloud
        )
        let result = await client.extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertNotNil(result, "cloud AI was enabled — it must answer when on-device is switched off")
        XCTAssertEqual(cloud.callCount, 1)
    }

    /// A `CompositeAIClient` built directly (bypassing `makeAIClient`'s own gate) still never calls a
    /// tier it reports unavailable for ANY reason, `.disabledByUser` included — defense in depth on top
    /// of the factory-level gate above.
    func testCompositeNeverCallsATierItReportsUnavailable() async {
        let onDevice = TrackingAIClient(availability: .unavailable(.disabledByUser))
        let cloud = TrackingAIClient(availability: .available, result: sampleExtraction())
        let client = CompositeAIClient(onDevice: onDevice, cloud: cloud)

        _ = await client.extractTransaction(rawMessage: "x", senderId: nil)
        XCTAssertEqual(onDevice.callCount, 0)
    }
}
