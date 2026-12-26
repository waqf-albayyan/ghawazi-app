// v0.10.0-alpha — App-switcher blur.
// Done-when: backgrounding blurs the snapshot. The SwiftUI cover can't be asserted headlessly, so
// these pin the pure rule that decides *when* the cover is shown — visible only while `.active`.
import XCTest
import SwiftUI
@testable import Ghawazi

final class PrivacyBlurTests: XCTestCase {

    func testActiveSceneIsNotObscured() {
        XCTAssertFalse(PrivacyBlur.shouldObscure(for: .active))
    }

    func testInactiveSceneIsObscured() {
        // The system snapshots during the `.inactive` transition, so this is the critical case.
        XCTAssertTrue(PrivacyBlur.shouldObscure(for: .inactive))
    }

    func testBackgroundSceneIsObscured() {
        XCTAssertTrue(PrivacyBlur.shouldObscure(for: .background))
    }
}
