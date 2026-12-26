// Last-4 assist (feature request, 2026-07-31) — "assist the parser in parsing and sorting". Pure,
// deterministic tests of `AccountReferenceAttributor`: cross-bank disambiguation (trap 1), same-bank
// ambiguity (trap 2 — must NEVER guess), masked-shape coverage, and the institution/archived guards.
// Synthetic data only — no fixture reuse.
import XCTest
@testable import Ghawazi

final class AccountReferenceAttributorTests: XCTestCase {

    private let omr = Currency.omr

    private func account(_ name: String, bank: String, last4: String, archived: Bool = false) -> Account {
        Account(name: name, bankName: bank, type: .debit, currency: omr, isArchived: archived, maskedReference: "****" + last4)
    }

    // MARK: - Trap 1: same last-4 at DIFFERENT banks — disambiguate by Institution

    func testSameLastFourDifferentBanksResolveToEachBanksOwnAccount() {
        let muscat = account("Muscat Current", bank: "Bank Muscat", last4: "1234")
        let alizz = account("Alizz Current", bank: "Alizz Islamic Bank", last4: "1234")
        let accounts = [muscat, alizz]

        let matchedMuscat = AccountReferenceAttributor.attribute(
            institution: .bankMuscat, accountRef: "1234", accounts: accounts
        )
        XCTAssertEqual(matchedMuscat?.id, muscat.id)

        let matchedAlizz = AccountReferenceAttributor.attribute(
            institution: .alizz, accountRef: "1234", accounts: accounts
        )
        XCTAssertEqual(matchedAlizz?.id, alizz.id)
    }

    // MARK: - Trap 2: same last-4 at the SAME bank — must NEVER guess

    func testSameLastFourSameBankNeverAttributes() {
        let card1 = account("Card A", bank: "Bank Muscat", last4: "1234")
        let card2 = account("Card B", bank: "Bank Muscat", last4: "1234")
        let matched = AccountReferenceAttributor.attribute(
            institution: .bankMuscat, accountRef: "1234", accounts: [card1, card2]
        )
        XCTAssertNil(matched, "ambiguous same-bank/same-last-4 must never be guessed")
    }

    // MARK: - Unresolved institution can't safely scope a match

    func testUnknownInstitutionNeverAttributes() {
        let muscat = account("Muscat Current", bank: "Bank Muscat", last4: "1234")
        XCTAssertNil(AccountReferenceAttributor.attribute(institution: .unknown, accountRef: "1234", accounts: [muscat]))
        XCTAssertNil(AccountReferenceAttributor.attribute(institution: .other, accountRef: "1234", accounts: [muscat]))
    }

    // MARK: - No/blank reference never attributes

    func testNilOrBlankAccountRefNeverAttributes() {
        let muscat = account("Muscat Current", bank: "Bank Muscat", last4: "1234")
        XCTAssertNil(AccountReferenceAttributor.attribute(institution: .bankMuscat, accountRef: nil, accounts: [muscat]))
        XCTAssertNil(AccountReferenceAttributor.attribute(institution: .bankMuscat, accountRef: "   ", accounts: [muscat]))
    }

    // MARK: - Archived accounts are never matched

    func testArchivedAccountIsExcluded() {
        let archived = account("Old Muscat", bank: "Bank Muscat", last4: "1234", archived: true)
        XCTAssertNil(AccountReferenceAttributor.attribute(institution: .bankMuscat, accountRef: "1234", accounts: [archived]))
    }

    // MARK: - No candidate at all

    func testNoMatchingAccountReturnsNil() {
        let muscat = account("Muscat Current", bank: "Bank Muscat", last4: "1234")
        XCTAssertNil(AccountReferenceAttributor.attribute(institution: .bankMuscat, accountRef: "9999", accounts: [muscat]))
    }

    // MARK: - Every masked shape Omani banks actually send, end-to-end through the attributor

    func testMatchesEveryMaskedShapeEndToEnd() {
        let muscat = account("Muscat Current", bank: "Bank Muscat", last4: "1234")
        let shapes = ["****1234", "xxxx1234", "XXXX1234", "...1234", "**1234", "1234", "•••• 1234", "•••1234"]
        for shape in shapes {
            let matched = AccountReferenceAttributor.attribute(institution: .bankMuscat, accountRef: shape, accounts: [muscat])
            XCTAssertEqual(matched?.id, muscat.id, "expected \"\(shape)\" to attribute to the Bank Muscat account")
        }
    }

    // MARK: - Arabic-Indic digits in the parsed reference

    func testArabicIndicDigitsInParsedReferenceMatch() {
        let muscat = account("Muscat Current", bank: "Bank Muscat", last4: "1234")
        // "١٢٣٤" is the Arabic-Indic spelling of 1234 — a defensive fold happens inside the attributor
        // even though the production parser already normalizes this earlier (`TemplateRegex.normalize`).
        let matched = AccountReferenceAttributor.attribute(institution: .bankMuscat, accountRef: "****١٢٣٤", accounts: [muscat])
        XCTAssertEqual(matched?.id, muscat.id)
    }

    // MARK: - Institution.resolve(accountBankName:) — the account-side half of the cross-bank scoping

    func testInstitutionResolvesFreeTextBankNameCaseInsensitively() {
        XCTAssertEqual(Institution.resolve(accountBankName: "Bank Muscat"), .bankMuscat)
        XCTAssertEqual(Institution.resolve(accountBankName: "bank muscat"), .bankMuscat)
        XCTAssertEqual(Institution.resolve(accountBankName: "  Bank Muscat  "), .bankMuscat)
        XCTAssertEqual(Institution.resolve(accountBankName: "بنك مسقط"), .bankMuscat)
        XCTAssertEqual(Institution.resolve(accountBankName: "My Custom Bank"), .unknown)
        XCTAssertEqual(Institution.resolve(accountBankName: nil), .unknown)
    }
    func testMobilePaymentKeepsAccountAndReferenceRolesDistinct() throws {
        let raw = "Dear Customer, You have sent OMR 14.250 to SAMPLE RECIPIENT from your a/c 0301XXXXXXXX4455 on 02/12/2026 11:22:33 using Mobile Payment services. Txn Id BMCT0000007788. Avl Bal OMR 99.750."
        let muscat = BankMuscatTemplate()
        let matched = account("Muscat", bank: "Bank Muscat", last4: "4455")
        let other = account("Islamic banking", bank: "Bank Meethaq", last4: "4455")
        let parsed = try XCTUnwrap(muscat.extract(rawMessage: raw, senderId: muscat.senderIds.first, source: .shortcutsSMS))
        XCTAssertEqual(parsed.direction.value, .debit)
        XCTAssertEqual(parsed.amount.value?.amountMinor, 14_250)
        XCTAssertEqual(parsed.merchant.value, "SAMPLE RECIPIENT")
        XCTAssertEqual(parsed.accountRef.value, "4455")
        XCTAssertEqual(AccountReferenceAttributor.attribute(result: parsed, accounts: [matched, other])?.id, matched.id)
        let unknown = try XCTUnwrap(muscat.extract(rawMessage: raw, senderId: "Unlisted forwarder", source: .shortcutsSMS))
        XCTAssertNil(unknown.bankId)
        XCTAssertNil(AccountReferenceAttributor.attribute(result: unknown, accounts: [matched, other]))
        XCTAssertEqual(Institution.resolve(accountBankName: "Bank meethaq"), .meethaq)
    }

    func testNizwaDepositSpellingAndMaskedPrefix() throws {
        let raw = "تم ايداع ر.ع 55.125 في حسابك رقم 987######00220 الرقم المرجعي. 89891220 . الرصيد المتوفر هو 72.800 ر.ع ."
        let bank = BankNizwaTemplate()
        let parsed = try XCTUnwrap(bank.extract(rawMessage: raw, senderId: bank.senderIds.first, source: .shortcutsSMS))
        XCTAssertEqual(parsed.direction.value, .credit)
        XCTAssertEqual(parsed.amount.value?.amountMinor, 55_125)
        let sameAsPrefix = account("Nizwa", bank: "Bank Nizwa", last4: "0220")
        XCTAssertNil(AccountReferenceAttributor.attribute(result: parsed, accounts: [sameAsPrefix]))
    }
    func testDigitsBeforeMaskCannotCountAsAccountTail() {
        let matched = account("Muscat", bank: "Bank Muscat", last4: "1234")
        let parsed = ParseResult(
            rawMessage: "Transfer from your a/c 12XX34", bankId: "bank-muscat", importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 1_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(), confidence: .high),
            accountRef: ParsedField(value: "1234", confidence: .high)
        )
        XCTAssertNil(AccountReferenceAttributor.attribute(result: parsed, accounts: [matched]))
    }
}
