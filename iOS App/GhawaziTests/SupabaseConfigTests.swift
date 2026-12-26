// Explicit compatibility configurations are independent of the local app composition.
import XCTest
@testable import Ghawazi

final class SupabaseConfigTests: XCTestCase {

    func testPlaceholdersYieldNil() {
        XCTAssertNil(SupabaseConfig.from(host: "PLACEHOLDER.supabase.example.invalid", anonKey: "PLACEHOLDER_ANON_KEY"))
        XCTAssertNil(SupabaseConfig.from(host: "api.fork.example.invalid", anonKey: "PLACEHOLDER_ANON_KEY"))
        XCTAssertNil(SupabaseConfig.from(host: "PLACEHOLDER.supabase.example.invalid", anonKey: "real-key"))
    }

    func testEmptyOrMissingYieldNil() {
        XCTAssertNil(SupabaseConfig.from(host: nil, anonKey: "k"))
        XCTAssertNil(SupabaseConfig.from(host: "api.fork.example.invalid", anonKey: nil))
        XCTAssertNil(SupabaseConfig.from(host: "", anonKey: "k"))
        XCTAssertNil(SupabaseConfig.from(host: "api.fork.example.invalid", anonKey: ""))
    }

    func testUnexpandedSettingsYieldNil() {
        XCTAssertNil(SupabaseConfig.from(host: "$(SUPABASE_HOST)", anonKey: "synthetic-key"))
        XCTAssertNil(SupabaseConfig.from(host: "api.fork.example.invalid", anonKey: "$(SUPABASE_ANON_KEY)"))
    }

    func testRejectsHostValuesContainingURLSyntax() {
        for host in [
            "http://api.fork.example.invalid", "api.fork.example.invalid@other.example.invalid",
            "api.fork.example.invalid/path", "api.fork.example.invalid?key=value",
            "api.fork.example.invalid#tag", "api.fork.example.invalid:443", "api..example.invalid"
        ] {
            XCTAssertNil(SupabaseConfig.from(host: host, anonKey: "synthetic-key"), host)
        }
    }

    func testConfiguredValuesYieldHTTPSOrigin() {
        let config = SupabaseConfig.from(host: "api.fork.example.invalid", anonKey: "synthetic-publishable-key")
        XCTAssertNotNil(config)
        XCTAssertEqual(config?.url.absoluteString, "https://api.fork.example.invalid")
        XCTAssertEqual(config?.anonKey, "synthetic-publishable-key")
    }

    func testAuthSessionStorageScopesByAppAndBackendOrigin() {
        let bundle = "org.example.finance"
        let firstHost = URL(string: "https://one.example.invalid")!
        let secondHost = URL(string: "https://two.example.invalid")!
        let first = ForkConfiguration.authSessionService(bundleIdentifier: bundle, backendURL: firstHost)
        let second = ForkConfiguration.authSessionService(bundleIdentifier: bundle, backendURL: secondHost)
        let offline = ForkConfiguration.authSessionService(bundleIdentifier: bundle, backendURL: nil)
        XCTAssertEqual(Set([first, second, offline]).count, 3)
        XCTAssertNotEqual(first, ForkConfiguration.authSessionService(
            bundleIdentifier: "org.example.other", backendURL: firstHost))
        XCTAssertEqual(first, ForkConfiguration.authSessionService(
            bundleIdentifier: bundle, backendURL: URL(string: "https://ONE.example.invalid:443/path")))
    }

}
