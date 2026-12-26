// v0.13.7 — Maps place-type → category enrichment: offline mapping + opt-in gating.
import XCTest
@testable import Ghawazi

final class MapsCategoryTests: XCTestCase {

    private let mapper = MapsCategoryMapper(categories: SampleData.categories)

    func testOfflineTypeToCategoryMapping() {
        XCTAssertEqual(mapper.category(primaryType: "restaurant"), SampleData.catFoodId)
        XCTAssertEqual(mapper.category(primaryType: "supermarket"), SampleData.catGroceryId)
        XCTAssertEqual(mapper.category(primaryType: "gas_station"), SampleData.catTransportId)
        XCTAssertEqual(mapper.category(primaryType: "pharmacy"), SampleData.catMedicalId)
        XCTAssertEqual(mapper.category(primaryType: "movie_theater"), SampleData.catEntertainmentId)
        XCTAssertEqual(mapper.category(primaryType: "atm"), SampleData.catATMId)
    }

    func testUnmappedTypeReturnsNil() {
        XCTAssertNil(mapper.category(primaryType: "point_of_interest"))
        XCTAssertNil(mapper.category(primaryType: nil))
    }

    func testFallsBackToTypesListWhenPrimaryIsGeneric() {
        XCTAssertEqual(
            mapper.category(primaryType: "establishment", types: ["point_of_interest", "gym"]),
            SampleData.catFitnessId
        )
    }

    func testCaseInsensitiveTypeMatch() {
        XCTAssertEqual(mapper.category(primaryType: "RESTAURANT"), SampleData.catFoodId)
    }

    func testEnricherReturnsNilWhenDisabled() async {
        let client = CloudMapsClient(
            config: SupabaseConfig(url: URL(string: "https://demo.supabase.example.invalid")!, anonKey: "anon"),
            accessToken: { "token" }
        )
        let enricher = MapsCategoryEnricher(client: client, mapper: mapper)
        // Disabled → no network call, no category.
        let result = await enricher.category(forMerchant: "Lulu Hypermarket", enabled: false)
        XCTAssertNil(result)
    }
}
