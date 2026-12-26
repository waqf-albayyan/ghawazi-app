// DefaultsJSON — the guarantee that a failed encode never destroys an existing store.
import XCTest
@testable import Ghawazi

final class DefaultsJSONTests: XCTestCase {

    private var defaults: UserDefaults!
    private let suiteName = "net.binjamshid.ghawazi.tests.defaultsjson"

    override func setUp() {
        super.setUp()
        // An isolated suite, never UserDefaults.standard — a test that writes standard defaults leaks
        // into every other suite in the process.
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    /// A value carrying a non-finite Double — the realistic encode failure (any ratio over a zero
    /// denominator). JSONEncoder throws `invalidValue` on NaN/±Infinity by default.
    private struct Unencodable: Encodable {
        let ratio: Double
    }

    private struct Item: Codable, Equatable {
        let id: Int
        let name: String
    }

    func testPersistRoundTrips() {
        let items = [Item(id: 1, name: "Groceries"), Item(id: 2, name: "Rent")]
        XCTAssertTrue(DefaultsJSON.persist(items, forKey: "k", in: defaults))
        XCTAssertEqual(DefaultsJSON.load([Item].self, forKey: "k", in: defaults), items)
    }

    /// The whole point of the helper. The old `(try? encode) ?? Data()` wrote zero bytes here, which then
    /// failed to decode and yielded the empty default — silently destroying the user's entire store.
    func testFailedEncodeKeepsThePreviousValueInsteadOfWipingIt() {
        let good = [Item(id: 1, name: "Groceries")]
        XCTAssertTrue(DefaultsJSON.persist(good, forKey: "k", in: defaults))

        XCTAssertFalse(
            DefaultsJSON.persist(Unencodable(ratio: .nan), forKey: "k", in: defaults),
            "a non-finite Double must fail to encode — otherwise this test proves nothing"
        )

        XCTAssertEqual(
            DefaultsJSON.load([Item].self, forKey: "k", in: defaults), good,
            "a failed encode must leave the last good value intact"
        )
    }

    func testFailedEncodeOnAnEmptyKeyStillStoresNothing() {
        XCTAssertFalse(DefaultsJSON.persist(Unencodable(ratio: .infinity), forKey: "fresh", in: defaults))
        XCTAssertNil(defaults.data(forKey: "fresh"), "a failed encode must not create the key at all")
    }

    func testLoadReturnsNilForAbsentOrUndecodableData() {
        XCTAssertNil(DefaultsJSON.load([Item].self, forKey: "absent", in: defaults))
        // The exact shape the old pattern left behind: a present-but-empty blob.
        defaults.set(Data(), forKey: "empty")
        XCTAssertNil(DefaultsJSON.load([Item].self, forKey: "empty", in: defaults))
    }
}
