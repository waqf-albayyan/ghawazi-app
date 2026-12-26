// Verify the isolated host denies external effects before any real fixture is copied.
import XCTest
@testable import Ghawazi

final class LocalAcceptancePolicyTests: XCTestCase {
    func testAcceptanceHostDisablesBackendAndHTTPForSharedAndEphemeralSessions() async throws {
        guard LocalAcceptancePolicy.isEnabled else { throw XCTSkip("Requires isolated acceptance host arguments") }
        LocalAcceptancePolicy.enforceBeforeComposition()
        XCTAssertNil(SupabaseConfig.live())
        XCTAssertFalse(UserDefaults.standard.bool(forKey: Telemetry.enabledKey))
        let sessions = [URLSession.shared, EdgeFunctionSession.make()]
        for session in sessions {
            do {
                _ = try await session.data(from: URL(string: "https://acceptance.invalid/synthetic")!)
                XCTFail("Acceptance HTTP must be denied locally")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
            }
        }
    }

    func testLiveCalendarPermissionAndWriteAreDeniedInAcceptanceHost() async throws {
        guard LocalAcceptancePolicy.isEnabled else { throw XCTSkip("Requires isolated acceptance host arguments") }
        let writer = EventKitCalendarWriter()
        let granted = await writer.requestAccess()
        XCTAssertFalse(granted)
        let plan = CalendarEventPlan(externalIdentifier: "synthetic-acceptance", title: "Synthetic bill", notes: "Synthetic", date: Date())
        XCTAssertThrowsError(try writer.upsert(plan)) {
            XCTAssertEqual($0 as? CalendarSyncError, .accessDenied)
        }
    }
}
