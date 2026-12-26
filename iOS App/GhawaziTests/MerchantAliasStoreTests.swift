// Trap 2 (Unknown-counterparty product signal) — "Unknown" must never be an alias-merge source or
// target in `MerchantAliasStore`. Merging a real merchant's spend INTO the reserved "Unknown" bucket
// (or merging "Unknown" itself OUT as a source) would be destructive and irreversible from the merge UI:
// it would either hide real spend inside the unattributed total, or fabricate a fake "Unknown" merchant
// entry. These tests exercise the actual `@MainActor` store (mirrors `DriftCaptureTests`'s isolated
// temp-file-URL + throwaway-`UserDefaults` pattern) rather than only the pure `MerchantAliasResolver`,
// since the guard lives in `MerchantAliasStore.merge(sources:into:)` itself.
import XCTest
@testable import Ghawazi

@MainActor
final class MerchantAliasStoreTests: XCTestCase {

    /// A unique, throwaway store file per test so cases don't share state (and never touch the real store).
    private func freshFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("merchant-alias-test-\(UUID().uuidString).json")
    }
    private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "test.\(UUID().uuidString)")! }

    private func freshStore() -> MerchantAliasStore {
        MerchantAliasStore(defaults: freshDefaults(), fileURL: freshFileURL())
    }

    // MARK: - Ordinary merge still works (sanity baseline)

    func testOrdinaryMergeStillWorks() {
        let store = freshStore()
        store.merge(sources: ["STARBUCKS #123", "Starbucks"], into: "Starbucks")
        XCTAssertEqual(store.aliases.count, 1)
        XCTAssertEqual(store.aliases.first?.canonical, "Starbucks")
    }

    // MARK: - Trap 2: refuse "Unknown" as the merge TARGET (canonical)

    func testRefusesMergingIntoEnglishUnknownLabel() {
        let store = freshStore()
        store.merge(sources: ["Lulu", "LULU HYPERMARKET"], into: "Unknown")
        XCTAssertTrue(store.aliases.isEmpty, "merging a real merchant INTO the reserved 'Unknown' label is refused")
    }

    func testRefusesMergingIntoArabicUnknownLabel() {
        let store = freshStore()
        store.merge(sources: ["Lulu", "LULU HYPERMARKET"], into: "غير معروف")
        XCTAssertTrue(store.aliases.isEmpty, "the Arabic sentinel is refused regardless of device locale")
    }

    func testRefusesMergingIntoUnknownMerchantListFallbackLabel() {
        let store = freshStore()
        // The exact string `TransactionListViewModel.unknownMerchant` substitutes for a blank merchant.
        store.merge(sources: ["Lulu", "LULU HYPERMARKET"], into: TransactionListViewModel.unknownMerchant)
        XCTAssertTrue(store.aliases.isEmpty)
    }

    func testRefusesMergingIntoUnknownLabelCaseAndWhitespaceInsensitively() {
        let store = freshStore()
        store.merge(sources: ["Lulu", "LULU HYPERMARKET"], into: "  unknown  ")
        XCTAssertTrue(store.aliases.isEmpty, "folded matching catches case/whitespace variants of the sentinel too")
    }

    // MARK: - Trap 2: refuse "Unknown" as a merge SOURCE

    func testRefusesUnknownAsASource() {
        let store = freshStore()
        store.merge(sources: ["Lulu", "Unknown merchant"], into: "Lulu")
        XCTAssertTrue(store.aliases.isEmpty,
                      "a merge that includes the reserved 'Unknown merchant' source is refused OUTRIGHT, not partially applied")
    }

    func testRefusesArabicUnknownAsASource() {
        let store = freshStore()
        store.merge(sources: ["Lulu", "تاجر غير معروف"], into: "Lulu")
        XCTAssertTrue(store.aliases.isEmpty)
    }

    // MARK: - A real merchant literally named "Unknown Co." (not the sentinel) still merges fine

    func testDoesNotOverMatchARealMerchantNameThatMerelyContainsUnknown() {
        let store = freshStore()
        // "Unknown Co" folds to "UNKNOWN CO", NOT to any reserved key ("UNKNOWN" alone / "UNKNOWN
        // MERCHANT" / the Arabic labels) — the guard must not over-match on substring, only on the exact
        // reserved sentinel strings.
        store.merge(sources: ["Unknown Co", "UNKNOWN CO LLC"], into: "Unknown Co")
        XCTAssertEqual(store.aliases.count, 1, "a real business that happens to be named similarly still merges")
    }
}
