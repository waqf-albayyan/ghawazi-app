// A6 — the consented telemetry uploader + AppEnvironment's throttle/consent gate.
// Verifies the endpoint URL, the no-token short-circuit (no network, no upload), and that
// `uploadTelemetryIfNeeded` only uploads when opted-in, advances its throttle only on success, and
// retries after a failure.
import XCTest
@testable import Ghawazi

/// Records calls and returns a fixed result. `@unchecked Sendable`: the only state is an Int touched
/// serially by the test on the main actor.
private final class FakeUploader: TelemetryUploading, @unchecked Sendable {
    private(set) var calls = 0
    var result: Bool
    init(result: Bool) { self.result = result }
    func upload(_ snapshot: TelemetrySnapshot) async -> Bool {
        calls += 1
        return result
    }
}

@MainActor
final class TelemetryUploaderTests: XCTestCase {

    private func freshDefaults() -> UserDefaults {
        let suite = "test.telemetry.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeEnv(telemetryEnabled: Bool, uploader: TelemetryUploading?, defaults: UserDefaults) -> AppEnvironment {
        let container = PersistenceController.preview.container
        let telemetry = Telemetry(defaults: defaults)
        telemetry.setEnabled(telemetryEnabled)
        return AppEnvironment(
            repository: TransactionStore(modelContainer: container),
            accountRepository: AccountStore(modelContainer: container),
            telemetry: telemetry,
            telemetryUploader: uploader
        )
    }

    func testEndpointURL() {
        let config = SupabaseConfig(url: URL(string: "https://abcdef.supabase.example.invalid")!, anonKey: "k")
        XCTAssertEqual(HTTPTelemetryUploader.endpoint(config).absoluteString,
                       "https://abcdef.supabase.example.invalid/functions/v1/telemetry-ingest")
    }

    func testUploadWithoutTokenReturnsFalse() async {
        let config = SupabaseConfig(url: URL(string: "https://abcdef.supabase.example.invalid")!, anonKey: "k")
        let uploader = HTTPTelemetryUploader(config: config, accessToken: { nil })
        let ok = await uploader.upload(TelemetrySnapshot())
        XCTAssertFalse(ok) // no token → no request, no upload
    }

    func testNoUploadWhenOptedOut() async {
        let defaults = freshDefaults()
        let fake = FakeUploader(result: true)
        let env = makeEnv(telemetryEnabled: false, uploader: fake, defaults: defaults)
        await env.uploadTelemetryIfNeeded(defaults: defaults)
        XCTAssertEqual(fake.calls, 0)
    }

    func testThrottleAdvancesOnlyOnSuccess() async {
        let defaults = freshDefaults()
        let fake = FakeUploader(result: true)
        let env = makeEnv(telemetryEnabled: true, uploader: fake, defaults: defaults)

        let t0 = Date(timeIntervalSince1970: 1_000_000)
        await env.uploadTelemetryIfNeeded(now: t0, defaults: defaults)
        XCTAssertEqual(fake.calls, 1) // first upload happens

        // Within the throttle window → skipped.
        await env.uploadTelemetryIfNeeded(now: t0.addingTimeInterval(3600), defaults: defaults)
        XCTAssertEqual(fake.calls, 1)

        // After the window → uploads again.
        await env.uploadTelemetryIfNeeded(now: t0.addingTimeInterval(13 * 3600), defaults: defaults)
        XCTAssertEqual(fake.calls, 2)
    }

    func testFailureDoesNotAdvanceThrottle() async {
        let defaults = freshDefaults()
        let fake = FakeUploader(result: false) // server/network failure
        let env = makeEnv(telemetryEnabled: true, uploader: fake, defaults: defaults)

        let t0 = Date(timeIntervalSince1970: 2_000_000)
        await env.uploadTelemetryIfNeeded(now: t0, defaults: defaults)
        XCTAssertEqual(fake.calls, 1)

        // Failure didn't set the timestamp → the very next launch retries (no throttle skip).
        await env.uploadTelemetryIfNeeded(now: t0.addingTimeInterval(60), defaults: defaults)
        XCTAssertEqual(fake.calls, 2)
    }
}
