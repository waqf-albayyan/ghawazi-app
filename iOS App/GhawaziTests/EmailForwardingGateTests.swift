import XCTest
@testable import Ghawazi

final class EmailForwardingGateTests: XCTestCase {
    func testSettingsCannotReactivateRetiredEmailForwarding() throws {
        let url = try TestResources.url(forResource: "SettingsHubView.swift", in: "SourceChecks")
        let settings = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(settings.contains("EmailForwardingView("))
        XCTAssertFalse(settings.contains("if featureFlags.emailForwardingEnabled"))
        XCTAssertFalse(settings.contains("featureFlags.emailForwardingEnabled = true"))
    }
}
