// Legacy/current per-row rejection responses must preserve dirty rows instead of failing decode.
import XCTest
@testable import Ghawazi

final class SyncPushResponseTests: XCTestCase {
    private let id = "7C91BA10-A3BF-4B90-943C-982AA7341F23"

    private func decode(_ rejectedJSON: String) throws -> SyncPushResponse {
        let json = """
        {"accounts":{"upserted":1},"transactions":{"upserted":0,"rejected":\(rejectedJSON),"failed":0},
         "serverTime":"2026-10-10T00:00:00Z","partial":true}
        """
        return try JSONDecoder().decode(SyncPushResponse.self, from: Data(json.utf8))
    }

    func testLegacyStringAndCurrentObjectRejectionsPreserveIDs() throws {
        let legacy = try decode("[\"\(id)\"]")
        let current = try decode("[{\"id\":\"\(id)\",\"reason\":\"account_not_owned\"}]")
        XCTAssertEqual(legacy.transactions.rejected, [id])
        XCTAssertEqual(current.transactions.rejected, legacy.transactions.rejected)
        XCTAssertFalse(current.transactions.hasUnidentifiedRejections)
        XCTAssertEqual(current.accounts.rejected, [])
        XCTAssertEqual(current.accounts.failed, 0)
    }

    func testMixedAndNullRejectionIDsRemainConservative() throws {
        let response = try decode("[\"\(id)\",{\"id\":null,\"reason\":\"invalid_shape\"}]")
        XCTAssertEqual(response.transactions.rejected.count, 2)
        XCTAssertEqual(response.transactions.rejected.first, id)
        XCTAssertTrue(response.transactions.hasUnidentifiedRejections)
        XCTAssertTrue(try decode("[{\"id\":\"bad-id\",\"reason\":\"invalid_shape\"}]")
            .transactions.hasUnidentifiedRejections)
    }

    func testMalformedRejectionPayloadFailsDecode() {
        XCTAssertThrowsError(try decode("[7]"))
    }

    func testExplicitAcknowledgementsCannotSubstituteAnotherID() throws {
        let other = UUID().uuidString
        let data = Data(#"{"upserted":1,"acceptedIds":["\#(other)"],"failedIds":[]}"#.utf8)
        let result = try JSONDecoder().decode(SyncPushResponse.Outcome.self, from: data)
        XCTAssertNil(result.acknowledgedRejectionIDs(for: [id]))
        XCTAssertEqual(result.acknowledgedRejectionIDs(for: [other]), [])
    }

    func testAcknowledgementRequiresCompleteCountsAndOnlySentRejections() {
        let other = "2C1D6244-6E7F-4926-AD36-E6A87C6C215F"
        let sent = [id, other]
        let valid = SyncPushResponse.Outcome(upserted: 1, rejected: [id.lowercased(), id])
        XCTAssertEqual(valid.acknowledgedRejectionIDs(for: sent), [UUID(uuidString: id)!])
        XCTAssertEqual(SyncPushResponse.Outcome(upserted: 2).acknowledgedRejectionIDs(for: sent), [])
        XCTAssertEqual(SyncPushResponse.Outcome(upserted: 0).acknowledgedRejectionIDs(for: []), [])
        let invalid: [SyncPushResponse.Outcome] = [
            .init(upserted: 0), .init(upserted: 1), .init(upserted: 3), .init(upserted: -1),
            .init(upserted: 2, failed: -1), .init(upserted: 2, failed: 1),
            .init(upserted: 1, rejected: [UUID().uuidString]),
            .init(upserted: 1, rejected: ["bad-id"]), .init(upserted: 2, rejected: [id])
        ]
        for response in invalid {
            XCTAssertNil(response.acknowledgedRejectionIDs(for: sent))
        }
        XCTAssertNil(valid.acknowledgedRejectionIDs(for: [id, id]))
    }
}
