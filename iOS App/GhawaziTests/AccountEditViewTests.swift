// Last-4 assist (feature request, 2026-07-31) — "Last 4 Digits" account-creation/edit field: validation
// (exactly 4 digits, numeric only, optional), Arabic-Indic digit normalization on input, and the
// `AccountDraft` <-> `Account.maskedReference` round-trip. Pure model-layer tests, no SwiftUI rendering.
import XCTest
@testable import Ghawazi

final class AccountEditViewTests: XCTestCase {

    private func draft(last4: String) -> AccountDraft {
        var d = AccountDraft(name: "Bank Muscat Current", bankName: "Bank Muscat", type: .debit, currency: .omr, isArchived: false)
        d.last4Input = last4
        return d
    }

    // MARK: - Validation: exactly 4 digits, optional

    func testEmptyLast4IsValidAndClearsMaskedReference() throws {
        guard case .success(let account) = draft(last4: "").makeAccount() else { return XCTFail("expected success") }
        XCTAssertNil(account.maskedReference)
    }

    func testExactlyFourDigitsIsValidAndStoresConventionalMask() throws {
        guard case .success(let account) = draft(last4: "1234").makeAccount() else { return XCTFail("expected success") }
        XCTAssertEqual(account.maskedReference, "****1234")
    }

    func testThreeDigitsIsRejected() {
        guard case .failure(let error) = draft(last4: "123").makeAccount() else { return XCTFail("expected failure") }
        XCTAssertEqual(error, .invalidLast4)
    }

    func testFiveDigitsIsRejected() {
        guard case .failure(let error) = draft(last4: "12345").makeAccount() else { return XCTFail("expected failure") }
        XCTAssertEqual(error, .invalidLast4)
    }

    func testNonDigitCharactersAreStrippedNotRejectedOutright() {
        // "12-34" strips to "1234" (4 digits) — a clear inline message only fires for a WRONG digit
        // count, never for stray punctuation a numeric keyboard wouldn't normally produce anyway.
        guard case .success(let account) = draft(last4: "12-34").makeAccount() else { return XCTFail("expected success") }
        XCTAssertEqual(account.maskedReference, "****1234")
    }

    func testLettersOnlyNormalizeToEmptyAndAreValid() {
        // Digits-only filtering removes every letter, leaving an empty (= optional/unset) field rather
        // than a spurious rejection — matches a numeric keyboard's real-world input space.
        guard case .success(let account) = draft(last4: "abcd").makeAccount() else { return XCTFail("expected success") }
        XCTAssertNil(account.maskedReference)
    }

    func testInvalidLast4HasAClearInlineMessage() {
        // CAPTURE requirement: "Clear inline validation message, not a silent rejection."
        XCTAssertFalse(AccountDraftError.invalidLast4.userMessage.isEmpty)
    }

    // MARK: - Arabic-Indic digit normalization (٠١٢٣٤٥٦٧٨٩ → 0-9)

    func testArabicIndicDigitsNormalizeToLatin() {
        guard case .success(let account) = draft(last4: "١٢٣٤").makeAccount() else { return XCTFail("expected success") }
        XCTAssertEqual(account.maskedReference, "****1234")
    }

    func testMixedArabicIndicAndLatinDigitsNormalize() {
        guard case .success(let account) = draft(last4: "١٢34").makeAccount() else { return XCTFail("expected success") }
        XCTAssertEqual(account.maskedReference, "****1234")
    }

    func testArabicIndicWrongCountIsStillRejected() {
        guard case .failure(let error) = draft(last4: "١٢٣").makeAccount() else { return XCTFail("expected failure") }
        XCTAssertEqual(error, .invalidLast4)
    }

    // MARK: - Live inline-validation rule mirrors the save-time gate

    func testNormalizedLast4DigitsHelperIsWhatValidationUses() {
        XCTAssertEqual(AccountDraft.normalizedLast4Digits("١٢٣٤"), "1234")
        XCTAssertEqual(AccountDraft.normalizedLast4Digits("12-34"), "1234")
        XCTAssertEqual(AccountDraft.normalizedLast4Digits(""), "")
    }

    // MARK: - Edit round-trip (seeding `last4Input` from an existing account)

    func testEditingSeedsLast4FromExistingMaskedReference() {
        let account = Account(name: "Bank Muscat", bankName: "Bank Muscat", type: .debit, currency: .omr, maskedReference: "****1017")
        let seeded = AccountDraft(account: account)
        XCTAssertEqual(seeded.last4Input, "1017")
    }

    func testEditingSeedsEmptyLast4WhenAccountHasNoMaskedReference() {
        let account = Account(name: "Cash", type: .cash, currency: .omr)
        let seeded = AccountDraft(account: account)
        XCTAssertEqual(seeded.last4Input, "")
    }

    func testEditRoundTripPreservesLast4WhenUnchanged() throws {
        let original = Account(name: "Bank Muscat", bankName: "Bank Muscat", type: .debit, currency: .omr, maskedReference: "****1017")
        let seeded = AccountDraft(account: original)
        guard case .success(let saved) = seeded.makeAccount(existingId: original.id) else { return XCTFail("expected success") }
        XCTAssertEqual(saved.maskedReference, "****1017")
        XCTAssertEqual(saved.id, original.id)
    }
}
