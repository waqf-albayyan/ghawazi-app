// W0-B2 — locale-dependent test assertions must compare against the app's real localized copy, not a
// hard-coded English/system-formatted literal, so they stay valid under `-testLanguage ar -testRegion OM`.
// `String(localized:)` alone is unsafe here: the GhawaziTests bundle ships no .lproj/.xcstrings catalog
// of its own, so it silently returns the raw key and any assertion built on it passes vacuously.
// `Bundle(for:)`, anchored to a type the `Ghawazi` app target compiles, resolves to the app bundle
// instead — the one that actually ships Resources/{Base,ar}.lproj/Localizable.strings — mirroring how
// GhawaziTests is hosted inside Ghawazi.app (TEST_HOST) for these very tests.
import Foundation
@testable import Ghawazi

enum LocalizedTestString {
    /// The Ghawazi app bundle, reached via a type compiled into the app target (not the test target).
    private static let appBundle = Bundle(for: AppEnvironment.self)

    /// Looks up `key` in the app's `Localizable.strings` for the current test-run locale.
    static func string(_ key: String) -> String {
        appBundle.localizedString(forKey: key, value: nil, table: nil)
    }
}
