// v0.4.2-alpha — Low-confidence badges.
// Done-when: low-confidence transactions show a badge; tapping it jumps to detail.
// The SwiftUI body can't be tested headlessly, so these cover the pure level → badge mapping
// (`ConfidenceBadge.descriptor(for:)`): high shows nothing, medium is quiet, low is prominent.
import XCTest
@testable import Ghawazi

final class ConfidenceBadgeTests: XCTestCase {

    func testHighConfidenceProducesNoBadge() {
        XCTAssertNil(
            ConfidenceBadge.descriptor(for: .high),
            "high = accept quietly, no UI indicator (behaviour contract)"
        )
    }

    func testMediumConfidenceIsAQuietBadge() throws {
        let descriptor = try XCTUnwrap(ConfidenceBadge.descriptor(for: .medium))
        XCTAssertEqual(descriptor.text, "Medium")
        XCTAssertFalse(descriptor.isProminent, "medium stays inspectable without nagging")
        XCTAssertFalse(descriptor.icon.isEmpty)
        XCTAssertFalse(descriptor.accessibilityLabel.isEmpty)
    }

    func testLowConfidenceIsAProminentBadge() throws {
        let descriptor = try XCTUnwrap(ConfidenceBadge.descriptor(for: .low))
        XCTAssertEqual(descriptor.text, "Low")
        XCTAssertTrue(descriptor.isProminent, "low is flagged for review and draws the eye")
        XCTAssertFalse(descriptor.icon.isEmpty)
        XCTAssertFalse(descriptor.accessibilityLabel.isEmpty)
    }

    func testEveryLevelMapsConsistently() {
        // Exactly the two non-high levels carry a badge; the mapping is total and stable.
        let badged = ConfidenceLevel.allCases.filter { ConfidenceBadge.descriptor(for: $0) != nil }
        XCTAssertEqual(Set(badged), [.low, .medium])
    }
}
