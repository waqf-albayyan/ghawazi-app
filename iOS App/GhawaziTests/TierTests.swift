// Tier raw-value stability (persisted in UserDefaults) and bilingual presentation. v0.9.0.
import XCTest
@testable import Ghawazi

final class TierTests: XCTestCase {

    // MARK: - Raw-value stability (persisted — never change silently)

    func testRawValues() {
        XCTAssertEqual(Tier.free.rawValue,     "free")
        XCTAssertEqual(Tier.premium.rawValue,  "premium")
        XCTAssertEqual(Tier(rawValue: "lifetime"), .free)
    }

    func testRoundTrip() throws {
        for tier in Tier.allCases {
            let encoded = try JSONEncoder().encode(tier)
            let decoded = try JSONDecoder().decode(Tier.self, from: encoded)
            XCTAssertEqual(decoded, tier)
        }
    }

    func testUnknownRawValueDecodesNil() {
        XCTAssertNil(Tier(rawValue: "platinum"))
    }

    // MARK: - Presentation

    func testIsPaid() {
        XCTAssertFalse(Tier.free.isPaid)
        XCTAssertTrue(Tier.premium.isPaid)
    }

    func testDisplayNameEnglish() {
        let en = Locale(identifier: "en")
        XCTAssertEqual(Tier.free.displayName(locale: en),     "Free")
        XCTAssertEqual(Tier.premium.displayName(locale: en),  "Premium")
    }

    func testDisplayNameArabic() {
        let ar = Locale(identifier: "ar")
        // Arabic is a first-class language — every tier must have a non-empty Arabic name.
        for tier in Tier.allCases {
            XCTAssertEqual(tier.displayName(locale: ar), tier.displayNameAr)
            XCTAssertFalse(tier.displayNameAr.isEmpty)
            XCTAssertFalse(tier.taglineAr.isEmpty)
        }
    }

    func testTaglinesDescribeLocalAccessAndRetainedServices() {
        XCTAssertTrue(Tier.free.taglineEn.contains("free"))
        XCTAssertTrue(Tier.free.taglineAr.contains("مجانية"))
        XCTAssertTrue(Tier.premium.taglineEn.contains("paid term"))
        XCTAssertTrue(Tier.premium.taglineAr.contains("المدفوعة"))
    }

    func testRetiredTierDecodesAsFreeAndCannotBeWrittenBackAsPaid() throws {
        let data = Data(#"{"tier":"lifetime","lastVerifiedAt":0}"#.utf8)
        let cached = try JSONDecoder().decode(CachedEntitlement.self, from: data)
        XCTAssertEqual(cached.tier, .free)
        XCTAssertFalse(cached.tier.isPaid)
        XCTAssertEqual(try JSONEncoder().encode(cached.tier), Data(#""free""#.utf8))
    }
}
