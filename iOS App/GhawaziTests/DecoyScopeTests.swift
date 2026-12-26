// SH-013/SH-014/SH-021 — the duress decoy scope and PIN-pad routing.
//
// The SwiftUI lock-screen wiring (the pad view, the overlay) can't be asserted headlessly, so — mirroring
// AppLockGracePolicyTests — these pin the pure pieces the UI delegates to:
//  • the isolated, SampleData-seeded decoy repositories (SH-014): they surface sample data, never the
//    live store, and their in-memory writes never escape;
//  • the PIN-pad's routing contract (SH-013/SH-021): a real PIN → real-unlock callback, a duress PIN →
//    the decoy callback, and the two valid outcomes are reached by the SAME evaluation with no extra
//    branch that could leak a tell.
import XCTest
@testable import Ghawazi

final class DecoyScopeTests: XCTestCase {

    // MARK: - SH-014: decoy repositories are isolated + SampleData-seeded

    func testDecoyTransactionRepositorySeedsFromSampleData() async throws {
        let repo = DecoyTransactionRepository()
        let all = try await repo.fetchAll()
        XCTAssertEqual(all.count, SampleData.transactions.count)
        XCTAssertFalse(all.isEmpty, "decoy must show plausible sample data under coercion")
    }

    func testDecoyAccountRepositorySeedsFromSampleData() async throws {
        let repo = DecoyAccountRepository()
        let all = try await repo.fetchAll()
        XCTAssertEqual(all.count, SampleData.accounts.filter { !$0.isArchived }.count)
    }

    func testDecoyMakeBuildsFreshIsolatedScopes() async throws {
        // Two scopes must not share storage — a write in one can never bleed into another session.
        let a = DecoyScope.make()
        let b = DecoyScope.make()
        let extra = SampleData.transactions[0]
        try await a.transactionRepository.delete(id: extra.id)
        let aCount = try await a.transactionRepository.fetchAll().count
        let bCount = try await b.transactionRepository.fetchAll().count
        XCTAssertEqual(bCount, SampleData.transactions.count)
        XCTAssertEqual(aCount, SampleData.transactions.count - 1)
    }

    func testDecoyWritesStayInMemoryOnly() async throws {
        // A write to the decoy must not touch any persistent store. We can only assert the decoy repo's
        // own isolation here; a fresh decoy is always pristine SampleData regardless of prior edits.
        let scope = DecoyScope.make()
        let first = SampleData.transactions[0]
        try await scope.transactionRepository.delete(id: first.id)
        let afterDelete = try await scope.transactionRepository.fetchAll().count
        XCTAssertEqual(afterDelete, SampleData.transactions.count - 1)
        // A brand-new scope is unaffected — proves nothing persisted.
        let pristine = DecoyScope.make()
        let pristineCount = try await pristine.transactionRepository.fetchAll().count
        XCTAssertEqual(pristineCount, SampleData.transactions.count)
    }

    func testDecoyQueryHonorsAccountFilter() async throws {
        let repo = DecoyTransactionRepository()
        let targetAccount = SampleData.transactions[0].accountId
        let expected = SampleData.transactions.filter { $0.accountId == targetAccount }.count
        let result = try await repo.fetch(query: TransactionQuery(accountId: targetAccount))
        XCTAssertEqual(result.count, expected)
        XCTAssertTrue(result.allSatisfy { $0.accountId == targetAccount })
    }

    func testDecoyQueryHonorsLimit() async throws {
        let repo = DecoyTransactionRepository()
        let result = try await repo.fetch(query: TransactionQuery(limit: 1))
        XCTAssertEqual(result.count, 1)
    }

    func testDecoyAccountFetchExcludesArchivedByDefault() async throws {
        let archived = Account(name: "Old", type: .debit, currency: .omr, isArchived: true)
        let repo = DecoyAccountRepository(SampleData.accounts + [archived])
        let active = try await repo.fetchAll(includeArchived: false)
        XCTAssertFalse(active.contains { $0.id == archived.id })
        let withArchived = try await repo.fetchAll(includeArchived: true)
        XCTAssertTrue(withArchived.contains { $0.id == archived.id })
    }

    // MARK: - SH-013/SH-021: PIN-pad routing contract

    /// Build a service whose store already holds a real + duress PIN, using the fast test hasher so this
    /// stays quick (production uses PBKDF2). Mirrors DuressPINServiceTests' setup.
    private func makeService(real: String, duress: String) throws -> DuressPINService {
        let svc = DuressPINService(store: InMemoryPINStore(), hasher: SHA256PINHasher())
        try svc.setRealPIN(real)
        try svc.setDuressPIN(duress)
        return svc
    }

    func testRealPINRoutesToRealUnlock() throws {
        let svc = try makeService(real: "246810", duress: "135799")
        // This is the exact decision the pad's `evaluate()` switches on.
        XCTAssertEqual(svc.evaluate("246810"), .real)
    }

    func testDuressPINRoutesToDecoy() throws {
        let svc = try makeService(real: "246810", duress: "135799")
        XCTAssertEqual(svc.evaluate("135799"), .duress)
    }

    func testWrongPINIsIncorrect() throws {
        let svc = try makeService(real: "246810", duress: "135799")
        XCTAssertEqual(svc.evaluate("999111"), .incorrect)
    }

    func testNoPINConfiguredMeansPadHidden() {
        // With no real PIN, `isPINSet` is false → the lock screen shows the biometric fallback, not a pad.
        let svc = DuressPINService(store: InMemoryPINStore(), hasher: SHA256PINHasher())
        XCTAssertFalse(svc.isPINSet)
    }

    func testRealAndDuressBothClearViaSameEvaluation() throws {
        // SH-021: the pad reaches both valid outcomes through ONE `evaluate(_:)` call with no separate
        // pre-check that could differ in timing/behavior. Assert both valid PINs are accepted by the same
        // entry point (the UI then takes an identical clear-and-callback path for each).
        let svc = try makeService(real: "246810", duress: "135799")
        let realResult = svc.evaluate("246810")
        let duressResult = svc.evaluate("135799")
        XCTAssertTrue(realResult == .real && duressResult == .duress)
        XCTAssertNotEqual(realResult, .incorrect)
        XCTAssertNotEqual(duressResult, .incorrect)
    }
}
