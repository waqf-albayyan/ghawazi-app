// Verifies v0.5.0 account persistence: an Account saves to SwiftData and re-fetches identically,
// and accounts across multiple banks coexist (the microstage done-when).
// All tests use an in-memory container — no disk I/O, no isolation issues.
import XCTest
import SwiftData
@testable import Ghawazi

final class AccountStoreTests: XCTestCase {

    // MARK: - Fixture

    private func makeStore() throws -> AccountStore {
        let schema = Schema([AccountDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return AccountStore(modelContainer: container)
    }

    private func account(
        name: String = "Bank Muscat Current",
        bankName: String? = "Bank Muscat",
        type: AccountType = .debit,
        currency: Currency = .omr,
        isArchived: Bool = false
    ) -> Account {
        Account(name: name, bankName: bankName, type: type, currency: currency, isArchived: isArchived)
    }

    // MARK: - Round-trip

    func testInsertAndFetchByIdReturnsIdenticalAccount() async throws {
        let store = try makeStore()
        let acct = account()
        try await store.insert(acct)
        let fetched = try await store.fetch(id: acct.id)
        XCTAssertEqual(fetched, acct)
    }

    func testInsertPreservesAllFields() async throws {
        let store = try makeStore()
        let acct = account(
            name: "Alizz Credit Card",
            bankName: "Alizz Islamic Bank",
            type: .credit,
            currency: .omr,
            isArchived: false
        )
        try await store.insert(acct)
        let fetched = try await store.fetch(id: acct.id)
        XCTAssertEqual(fetched?.name, "Alizz Credit Card")
        XCTAssertEqual(fetched?.bankName, "Alizz Islamic Bank")
        XCTAssertEqual(fetched?.type, .credit)
        XCTAssertEqual(fetched?.currency.code, "OMR")
        XCTAssertEqual(fetched?.currency.minorUnitScale, 3, "OMR's 3-decimal scale must survive the DTO round-trip")
        XCTAssertEqual(fetched?.isArchived, false)
    }

    func testFetchByIdReturnsNilForUnknownId() async throws {
        let store = try makeStore()
        let result = try await store.fetch(id: UUID())
        XCTAssertNil(result)
    }

    // MARK: - The done-when: accounts across multiple banks coexist

    func testCreateAccountsAcrossMultipleBanks() async throws {
        let store = try makeStore()
        try await store.insert(account(name: "Muscat Current", bankName: "Bank Muscat", type: .debit))
        try await store.insert(account(name: "Alizz Card", bankName: "Alizz Islamic Bank", type: .credit))
        try await store.insert(account(name: "Nizwa Savings", bankName: "Bank Nizwa", type: .savings))
        try await store.insert(account(name: "Wallet", bankName: nil, type: .cash))

        let all = try await store.fetchAll(includeArchived: false)
        XCTAssertEqual(all.count, 4)
        XCTAssertEqual(Set(all.compactMap(\.bankName)).count, 3, "three distinct banks plus a bankless cash account")
        XCTAssertTrue(all.contains { $0.type == .cash && $0.bankName == nil })
    }

    // MARK: - Archive filtering

    func testFetchAllExcludesArchivedByDefaultButIncludesOnRequest() async throws {
        let store = try makeStore()
        try await store.insert(account(name: "Active"))
        try await store.insert(account(name: "Closed", isArchived: true))

        let active = try await store.fetchAll(includeArchived: false)
        XCTAssertEqual(active.map(\.name), ["Active"])

        let all = try await store.fetchAll(includeArchived: true)
        XCTAssertEqual(all.count, 2)
    }

    func testConvenienceFetchAllExcludesArchived() async throws {
        let store = try makeStore()
        try await store.insert(account(name: "Active"))
        try await store.insert(account(name: "Closed", isArchived: true))
        let active = try await store.fetchAll()   // default-argument extension
        XCTAssertEqual(active.map(\.name), ["Active"])
    }

    // MARK: - CRUD

    func testUpdateMutatesStoredAccount() async throws {
        let store = try makeStore()
        let acct = account(name: "Old Name")
        try await store.insert(acct)

        var edited = acct
        edited.name = "New Name"
        edited.isArchived = true
        try await store.update(edited)

        let fetched = try await store.fetch(id: acct.id)
        XCTAssertEqual(fetched?.name, "New Name")
        XCTAssertEqual(fetched?.isArchived, true)
    }

    func testUpdateNonExistentThrows() async throws {
        let store = try makeStore()
        let acct = account()
        do {
            try await store.update(acct)
            XCTFail("Expected AccountStoreError.notFound")
        } catch AccountStoreError.notFound(let id) {
            XCTAssertEqual(id, acct.id)
        }
    }

    func testDeleteRemovesAccount() async throws {
        let store = try makeStore()
        let acct = account()
        try await store.insert(acct)
        try await store.delete(id: acct.id)
        let fetched = try await store.fetch(id: acct.id)
        XCTAssertNil(fetched)
    }

    func testDeleteNonExistentThrows() async throws {
        let store = try makeStore()
        do {
            try await store.delete(id: UUID())
            XCTFail("Expected AccountStoreError.notFound")
        } catch is AccountStoreError {
            // expected
        }
    }

    // MARK: - Sample seeding (preview/dev path)

    func testSeedAccountsInsertsAllSampleAccounts() async throws {
        let store = try makeStore()
        try await SampleData.seedAccounts(into: store)
        let all = try await store.fetchAll(includeArchived: true)
        XCTAssertEqual(all.count, SampleData.accounts.count)
        XCTAssertGreaterThanOrEqual(Set(all.compactMap(\.bankName)).count, 2, "sample set spans multiple banks")
    }

    // MARK: - Currency scale fidelity

    func testCustomCurrencyScaleRoundTrips() async throws {
        let store = try makeStore()
        // A currency whose scale differs from the known-table default must survive verbatim.
        let acct = account(currency: Currency(code: "XTS", minorUnitScale: 4))
        try await store.insert(acct)
        let fetched = try await store.fetch(id: acct.id)
        XCTAssertEqual(fetched?.currency.code, "XTS")
        XCTAssertEqual(fetched?.currency.minorUnitScale, 4)
    }
}
