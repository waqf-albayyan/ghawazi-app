// On-device persistence for Category 15 sharing. Focused coverage of settleAll(contactKey:currency:),
// which must settle a person only on the clicked currency's bills — never across all currencies.
import XCTest
@testable import Ghawazi

@MainActor
final class SharingStoreTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let suite = "test.sharing.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func person(_ name: String, isMe: Bool = false, cid: String? = nil) -> SplitParticipant {
        SplitParticipant(name: name, contactIdentifier: cid, isMe: isMe)
    }

    func testSettleAllOnlySettlesMatchingCurrency() {
        let store = SharingStore(defaults: makeDefaults())
        let me = person("Me", isMe: true)
        let ali = person("Ali", cid: "c1")
        // Same person (same contact id) owes the user in two currencies.
        let omrSplit = BillSplit(title: "Dinner", currency: .omr, totalMinor: 2000, method: .equal,
                                 participants: [me, ali])
        let usdSplit = BillSplit(title: "Trip", currency: .usd, totalMinor: 2000, method: .equal,
                                 participants: [me, ali])
        store.upsertSplit(omrSplit)
        store.upsertSplit(usdSplit)

        let aliKey = SplitEngine.contactKey(for: ali)
        store.settleAll(contactKey: aliKey, currency: .omr)

        // The OMR bill's Ali is settled; the USD bill's Ali is NOT (different currency line).
        let omr = store.splits.first { $0.currency == .omr }!
        let usd = store.splits.first { $0.currency == .usd }!
        XCTAssertTrue(omr.participants.first { !$0.isMe }!.isSettled,
                      "Settling the OMR line must mark Ali settled on the OMR bill.")
        XCTAssertFalse(usd.participants.first { !$0.isMe }!.isSettled,
                       "Settling the OMR line must NOT touch the USD bill — no cross-currency settle.")
    }

    func testSettleAllPersists() {
        let defaults = makeDefaults()
        let store = SharingStore(defaults: defaults)
        let me = person("Me", isMe: true)
        let ali = person("Ali", cid: "c1")
        store.upsertSplit(BillSplit(title: "Dinner", currency: .omr, totalMinor: 2000,
                                    method: .equal, participants: [me, ali]))
        store.settleAll(contactKey: SplitEngine.contactKey(for: ali), currency: .omr)

        let reloaded = SharingStore(defaults: defaults)
        XCTAssertTrue(reloaded.splits.first!.participants.first { !$0.isMe }!.isSettled,
                      "A settle must persist across reloads.")
    }
}
