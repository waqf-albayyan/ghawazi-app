import XCTest
@testable import Ghawazi

final class LegacyServiceRightsTests: XCTestCase {
    private let user = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRightsAreBoundToTheAuthenticatedAccount() throws {
        let rights = LegacyServiceRights(userId: user, lifetime: true, premiumExpiresAt: nil,
                                        cloudAI: true, remoteDownload: true, remoteWrite: false)
        let data = try JSONEncoder().encode(rights)
        XCTAssertThrowsError(try LegacyServiceRights.validated(data, for: UUID()))
        let value = try LegacyServiceRights.validated(data, for: user)
        XCTAssertFalse(value.canUseAI(at: now))
        XCTAssertFalse(value.canUpload(at: now))
        XCTAssertTrue(value.remoteDownload)
    }

    func testOldAndCurrentPayloadsRequireActivePremiumForHostedWritesAndAI() throws {
        for flag in ["", #""lifetime":false,"#, #""lifetime":true,"#] {
            let data = Data("""
            {"userId":"\(user.uuidString)",\(flag)"premiumExpiresAt":"\(SyncDate.string(now))",
             "cloudAI":true,"remoteDownload":true,"remoteWrite":true}
            """.utf8)
            let rights = try LegacyServiceRights.validated(data, for: user)
            XCTAssertFalse(rights.lifetime)
            XCTAssertTrue(rights.canUseAI(at: now.addingTimeInterval(-1)))
            XCTAssertTrue(rights.canUpload(at: now.addingTimeInterval(-1)))
            XCTAssertFalse(rights.canUseAI(at: now))
            XCTAssertFalse(rights.canUpload(at: now))
            XCTAssertTrue(rights.remoteDownload)
        }
    }

    func testRetiredFlagCannotExtendSubscriptionAtExpiry() {
        let rights = LegacyServiceRights(userId: user, lifetime: true, premiumExpiresAt: SyncDate.string(now),
                                        cloudAI: true, remoteDownload: true, remoteWrite: true)
        XCTAssertTrue(rights.canUpload(at: now.addingTimeInterval(-1)))
        XCTAssertFalse(rights.canUpload(at: now))
        XCTAssertFalse(rights.canUseAI(at: now))
    }

    func testMissingOrExpiredTermCannotEnableHostedAccess() {
        for date in [nil, "invalid", SyncDate.string(now.addingTimeInterval(-10))] {
            let rights = LegacyServiceRights(userId: user, lifetime: false, premiumExpiresAt: date,
                                            cloudAI: true, remoteDownload: true, remoteWrite: true)
            XCTAssertFalse(rights.canUseAI(at: now))
            XCTAssertFalse(rights.canUpload(at: now))
        }
    }

    func testDownloadOnlyDoesNotImplyCloudAccess() {
        let rights = LegacyServiceRights(userId: user, lifetime: false,
                                        premiumExpiresAt: nil, cloudAI: false, remoteDownload: true, remoteWrite: false)
        XCTAssertFalse(rights.canUseAI(at: now))
        XCTAssertFalse(rights.canUpload(at: now))
    }
}
