import XCTest
@testable import Ghawazi

final class CustomerAccessTests: XCTestCase {
    func testRetiredStoreCannotOfferOrSellAnyLegacyProduct() async throws {
        let gateway = LiveStoreKitGateway()
        let products = try await gateway.loadProducts(ids: ProductCatalog.allProductIDs)
        XCTAssertTrue(products.isEmpty)
        for id in ProductCatalog.allProductIDs {
            XCTAssertNotNil(ProductCatalog.tier(for: id))
            do {
                _ = try await gateway.purchase(productID: id)
                XCTFail("Sales are retired")
            } catch PurchaseError.productNotFound {
                // Expected, without contacting StoreKit.
            }
        }
    }

    func testLocalEditionStringsReplaceHostedAccessPrompts() {
        for key in ["local.notice.title", "local.notice.everyone", "local.notice.processing",
                    "local.notice.backup", "local.notice.returning", "local.previous.help",
                    "local.clear.explanation"] {
            let copy = LocalizedTestString.string(key)
            XCTAssertFalse(copy.isEmpty, key)
            XCTAssertNotEqual(copy, key)
        }
        for key in ["local.notice.paid", "local.notice.expired", "settings.hub.account.title",
                    "legacy.purchase.explanation", "legacy.cloud.consent", "legacy.sync.consent"] {
            XCTAssertEqual(LocalizedTestString.string(key), key, "Retired service copy is still bundled")
        }
    }

    func testPreviousAccountAndLegalDestinations() {
        XCTAssertEqual(CustomerLinks.previousAccountURL.absoluteString, "https://ghawazi.net/account-deletion")
        XCTAssertEqual(CustomerLinks.privacyURL.absoluteString, "https://ghawazi.net/privacy")
        XCTAssertEqual(CustomerLinks.termsURL.absoluteString, "https://ghawazi.net/terms")
    }
}
