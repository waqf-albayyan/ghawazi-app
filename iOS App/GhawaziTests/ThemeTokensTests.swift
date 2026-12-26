import XCTest
@testable import Ghawazi

final class ThemeTokensTests: XCTestCase {

    // Tier raw values are persisted in UserDefaults; changing them is a breaking change.
    func testTierRawValues() {
        XCTAssertEqual(Tier.free.rawValue,     "free")
        XCTAssertEqual(Tier.premium.rawValue,  "premium")
        XCTAssertEqual(Tier(rawValue: "lifetime"), .free)
    }

    func testTierRoundTrip() {
        for tier in Tier.allCases {
            XCTAssertEqual(Tier(rawValue: tier.rawValue), tier)
        }
    }

    func testTierUnknownRawValue() {
        XCTAssertNil(Tier(rawValue: "unknown"))
    }

    func testTierCaseCount() {
        // Catch accidental additions that break the persisted raw-value contract.
        XCTAssertEqual(Tier.allCases, [.free, .premium])
    }

    // Spacing grid — verify 4-pt base and monotone order.
    func testSpacingScale() {
        let scale: [CGFloat] = [
            ThemeTokens.spaceXS,
            ThemeTokens.spaceSM,
            ThemeTokens.spaceMD,
            ThemeTokens.spaceLG,
            ThemeTokens.spaceXL,
            ThemeTokens.spaceXXL,
        ]
        XCTAssertEqual(scale.first, 4)
        for i in 1..<scale.count {
            XCTAssertGreaterThan(scale[i], scale[i - 1], "Spacing scale is not monotonically increasing at index \(i)")
        }
    }

    func testCornerRadiiOrder() {
        XCTAssertLessThan(ThemeTokens.cornerSM, ThemeTokens.cornerMD)
        XCTAssertLessThan(ThemeTokens.cornerMD, ThemeTokens.cornerLG)
    }
}
