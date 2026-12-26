// v0.3.1-alpha — Manual entry.
// Done-when: a user can create a valid transaction by hand; it persists and appears in the store.
// The view body can't be unit-tested headlessly, so these exercise the pure `ManualEntryDraft`
// (validation + Transaction build) and the same repository write the view performs on Save.
import XCTest
import SwiftData
@testable import Ghawazi

final class ManualEntryTests: XCTestCase {

    // MARK: - Fixtures

    private func makeStore() throws -> TransactionStore {
        let schema = Schema([TransactionDTO.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        return TransactionStore(modelContainer: container)
    }

    private let accountId = UUID()

    private func draft(
        amountText: String,
        currency: Currency = .omr,
        direction: TransactionDirection = .debit,
        merchant: String = "Carrefour",
        note: String = "",
        accountId: UUID? = nil,
        date: Date = Date(timeIntervalSinceReferenceDate: 1_000_000)
    ) -> ManualEntryDraft {
        ManualEntryDraft(
            accountId: accountId ?? self.accountId,
            currency: currency,
            amountText: amountText,
            direction: direction,
            date: date,
            merchantName: merchant,
            note: note,
            categoryId: nil
        )
    }

    func testInlineAccountResumesDraftWithoutReinterpretingAmount() throws {
        var entry = draft(amountText: "٣٫١٢٥", note: "Fixture")
        entry.accountId = nil
        entry.bookedAmountText = "9.500"
        let account = Account(name: "Fixture", type: .cash, currency: .omr)
        entry.selectAccount(account)
        let transaction = try entry.makeTransaction(accountCurrency: account.currency).get()
        XCTAssertEqual(transaction.accountId, account.id)
        XCTAssertEqual(transaction.amount.amountMinor, 3125)
        XCTAssertEqual(entry.note, "Fixture")
        XCTAssertEqual(entry.bookedAmountText, "")
        entry.selectAccount(Account(name: "Other", type: .cash, currency: .usd))
        XCTAssertEqual(entry.currency, .omr)
        XCTAssertThrowsError(try entry.makeTransaction(accountCurrency: .usd).get())
        entry.amountText = ""
        entry.selectAccount(Account(name: "USD", type: .cash, currency: .usd))
        XCTAssertEqual(entry.currency, .usd)
    }

    // MARK: - Valid builds

    func testValidOMRDebitBuildsPositiveHighConfidenceTransaction() throws {
        let tx = try draft(amountText: "12.500").makeTransaction().get()
        XCTAssertEqual(tx.accountId, accountId)
        XCTAssertEqual(tx.amount.amountMinor, 12_500, "OMR 12.500 → 12500 baisa")
        XCTAssertEqual(tx.amount.currency.code, "OMR")
        XCTAssertEqual(tx.direction, .debit)
        XCTAssertEqual(tx.merchantName, "Carrefour")
        XCTAssertEqual(tx.confidence.level, .high, "hand-entered data is certain")
        XCTAssertTrue(tx.amount.amountMinor > 0, "amount is always stored positive; direction carries sign")
    }

    func testIncomeBuildsCreditTransaction() throws {
        let tx = try draft(amountText: "450.000", direction: .credit, merchant: "Employer").makeTransaction().get()
        XCTAssertEqual(tx.direction, .credit)
        XCTAssertEqual(tx.amount.amountMinor, 450_000)
    }

    func testCurrencyScaleDrivesParsing() throws {
        // Same text, different currency scale → different minor units.
        let usd = try draft(amountText: "12.34", currency: .usd).makeTransaction().get()
        XCTAssertEqual(usd.amount.amountMinor, 1_234)           // USD: 2 decimals
        let omr = try draft(amountText: "12.34", currency: .omr).makeTransaction().get()
        XCTAssertEqual(omr.amount.amountMinor, 12_340)          // OMR: 3 decimals (".34" → ".340")
    }

    func testWholeNumberAmountParses() throws {
        let tx = try draft(amountText: "5").makeTransaction().get()
        XCTAssertEqual(tx.amount.amountMinor, 5_000)            // OMR 5 → 5000 baisa
    }

    func testBlankMerchantAndNoteBecomeNil() throws {
        let tx = try draft(amountText: "1.000", merchant: "   ", note: "  ").makeTransaction().get()
        XCTAssertNil(tx.merchantName)
        XCTAssertNil(tx.note)
    }

    func testNoteIsTrimmedAndKept() throws {
        let tx = try draft(amountText: "1.000", note: "  cash back  ").makeTransaction().get()
        XCTAssertEqual(tx.note, "cash back")
    }

    // MARK: - Validation failures

    func testMissingAccountFails() {
        var noAccount = draft(amountText: "1.000")
        noAccount.accountId = nil
        XCTAssertEqual(noAccount.makeTransaction(), .failure(.missingAccount))
        XCTAssertFalse(noAccount.isValid)
    }

    func testEmptyAmountFails() {
        XCTAssertEqual(draft(amountText: "").makeTransaction(), .failure(.invalidAmount("")))
    }

    func testNonNumericAmountFails() {
        XCTAssertEqual(draft(amountText: "abc").makeTransaction(), .failure(.invalidAmount("abc")))
    }

    func testTooManyDecimalsForCurrencyFails() {
        // OMR allows 3 fractional digits; 4 is rejected rather than silently rounded.
        XCTAssertEqual(draft(amountText: "1.2345").makeTransaction(), .failure(.invalidAmount("1.2345")))
    }

    func testZeroAmountFails() {
        XCTAssertEqual(draft(amountText: "0").makeTransaction(), .failure(.nonPositiveAmount))
    }

    func testNegativeAmountFails() {
        XCTAssertEqual(draft(amountText: "-5.000").makeTransaction(), .failure(.nonPositiveAmount))
    }

    func testValidDraftIsValid() {
        XCTAssertTrue(draft(amountText: "1.000").isValid)
    }

    // MARK: - MA-08: comma-decimal locales must not 10x the typed amount

    func testCommaLocaleTypedCommaIsDecimalSeparator() throws {
        // On fr/de/tr/nl the .decimalPad's only separator is "," — "1,5" means one-and-a-half.
        // Money.parse strips ASCII commas as grouping, so without normalization this stored 15.000 OMR.
        for identifier in ["fr_FR", "de_DE", "tr_TR", "nl_NL"] {
            let locale = Locale(identifier: identifier)
            let tx = try draft(amountText: "1,5").makeTransaction(locale: locale).get()
            XCTAssertEqual(tx.amount.amountMinor, 1_500, "\(identifier): '1,5' must be 1.500 OMR, never 15.000")
        }
    }

    func testCommaLocaleThreeDecimalOMRAmount() throws {
        let tx = try draft(amountText: "12,500").makeTransaction(locale: Locale(identifier: "de_DE")).get()
        XCTAssertEqual(tx.amount.amountMinor, 12_500, "de_DE: '12,500' is 12.500 OMR (12500 baisa)")
    }

    func testCommaLocaleGroupedThousandsParse() throws {
        // German grouping uses "." — a pasted "1.234,56" must read 1234.56 USD.
        let tx = try draft(amountText: "1.234,56", currency: .usd).makeTransaction(locale: Locale(identifier: "de_DE")).get()
        XCTAssertEqual(tx.amount.amountMinor, 123_456)
    }

    func testDotLocaleLoneCommaWithinScaleIsDecimal() throws {
        // Even in a dot-decimal locale, a pasted lone comma with ≤ scale trailing digits reads as a
        // decimal separator — never a silent 10x.
        let tx = try draft(amountText: "1,5").makeTransaction(locale: Locale(identifier: "en_US")).get()
        XCTAssertEqual(tx.amount.amountMinor, 1_500, "en_US: pasted '1,5' must be 1.500 OMR")
        let usd = try draft(amountText: "12,34", currency: .usd).makeTransaction(locale: Locale(identifier: "en_US")).get()
        XCTAssertEqual(usd.amount.amountMinor, 1_234)
    }

    func testDotLocaleDotAmountsUnaffected() throws {
        let tx = try draft(amountText: "12.500").makeTransaction(locale: Locale(identifier: "en_US")).get()
        XCTAssertEqual(tx.amount.amountMinor, 12_500)
        // Over-precision still rejected in every locale.
        let bad = draft(amountText: "1.2345").makeTransaction(locale: Locale(identifier: "fr_FR"))
        XCTAssertEqual(bad, .failure(.invalidAmount("1.2345")))
    }

    func testNormalizedAmountTextHelperDirectly() {
        let fr = Locale(identifier: "fr_FR")
        XCTAssertEqual(ManualEntryDraft.normalizedAmountText("1,5", currency: .omr, locale: fr), "1.5")
        XCTAssertEqual(ManualEntryDraft.normalizedAmountText("1.234,56", currency: .usd, locale: fr), "1234.56")
        let en = Locale(identifier: "en_US")
        XCTAssertEqual(ManualEntryDraft.normalizedAmountText("1,5", currency: .omr, locale: en), "1.5")
        // A lone comma with MORE than scale trailing digits is left alone (Money.parse decides).
        XCTAssertEqual(ManualEntryDraft.normalizedAmountText("1,5000", currency: .omr, locale: en), "1,5000")
        XCTAssertEqual(ManualEntryDraft.normalizedAmountText("12.500", currency: .omr, locale: en), "12.500")
    }

    // MARK: - Persistence (the done-when: it persists and appears in the store)

    func testSavedTransactionPersistsAndAppearsInStore() async throws {
        let store = try makeStore()
        let tx = try draft(amountText: "9.750", merchant: "Lulu").makeTransaction().get()

        try await store.insert(tx)   // exactly what ManualEntryView.save() performs

        let all = try await store.fetchAll()
        XCTAssertEqual(all.count, 1)
        let fetched = try XCTUnwrap(all.first)
        XCTAssertEqual(fetched.id, tx.id)
        XCTAssertEqual(fetched.amount.amountMinor, 9_750)
        XCTAssertEqual(fetched.merchantName, "Lulu")
        XCTAssertEqual(fetched.confidence.level, .high)
    }
}
