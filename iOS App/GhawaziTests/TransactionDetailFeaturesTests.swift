// Covers the pure helpers added to TransactionDetailView for the detail-hub feature wave:
//   NF-010 FieldAttention   — derive which editable field(s) to flag from a stored row's signals
//   NF-013 TransactionShareText — clean one-line copy/share text for a single transaction
//   NF-007 TransferPairing  — deterministic detection of an inter-account transfer's opposite leg
// The SwiftUI body isn't headless-testable, so these exercise the pure, view-free logic only.
import XCTest
@testable import Ghawazi

final class TransactionDetailFeaturesTests: XCTestCase {

    // MARK: - Fixtures

    private let accountA = UUID(uuidString: "D0000001-0000-0000-0000-00000000000A")!
    private let accountB = UUID(uuidString: "D0000001-0000-0000-0000-00000000000B")!
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func tx(
        account: UUID,
        minor: Int64 = 50_000,
        direction: TransactionDirection = .debit,
        currency: Currency = .omr,
        date: Date? = nil,
        createdAt: Date? = nil,
        merchant: String? = "Transfer",
        note: String? = nil
    ) -> Transaction {
        Transaction(
            accountId: account,
            amount: Money(amountMinor: minor, currency: currency),
            direction: direction,
            date: date ?? baseDate,
            merchantName: merchant,
            note: note,
            createdAt: createdAt ?? baseDate
        )
    }

    // MARK: - NF-010 · FieldAttention

    func testHighConfidenceFlagsNothing() {
        let fields = FieldAttention.fields(confidence: .high, amountCurrency: .omr, accountCurrency: .omr)
        XCTAssertTrue(fields.isEmpty, "a trusted row stays quiet")
    }

    func testForeignCurrencyFlagsAmountFirst() {
        // A USD amount on an OMR account can be mis-scaled — flag the amount, mirroring ReviewReason.
        let fields = FieldAttention.fields(
            confidence: Confidence(level: .low, score: 0.2),
            amountCurrency: .usd,
            accountCurrency: .omr
        )
        XCTAssertEqual(fields, [.amount])
    }

    func testLowConfidenceSameCurrencyFlagsAmountAndDate() {
        let fields = FieldAttention.fields(
            confidence: Confidence(level: .low, score: 0.2),
            amountCurrency: .omr,
            accountCurrency: .omr
        )
        XCTAssertEqual(fields, [.amount, .date])
    }

    func testMediumConfidenceFlagsOnlyDate() {
        let fields = FieldAttention.fields(
            confidence: Confidence(level: .medium, score: 0.6),
            amountCurrency: .omr,
            accountCurrency: .omr
        )
        XCTAssertEqual(fields, [.date])
    }

    func testUnknownAccountCurrencyComparesAgainstOMR() {
        // No account currency → OMR is the implicit home, so an OMR amount is not foreign.
        let fields = FieldAttention.fields(
            confidence: Confidence(level: .medium, score: 0.6),
            amountCurrency: .omr,
            accountCurrency: nil
        )
        XCTAssertEqual(fields, [.date], "OMR amount is not flagged as foreign when account currency is unknown")
    }

    // MARK: - NF-013 · TransactionShareText

    func testShareTextHasMerchantSignedAmountDateAccount() {
        let t = tx(account: accountA, minor: 12_500, direction: .debit, merchant: "Lulu")
        let text = TransactionShareText.make(
            for: t,
            accountName: "Bank Muscat",
            locale: Locale(identifier: "en_US"),
            calendar: Calendar(identifier: .gregorian)
        )
        XCTAssertTrue(text.contains("Lulu"), "merchant present")
        XCTAssertTrue(text.contains("Bank Muscat"), "account present")
        XCTAssertTrue(text.contains("-"), "a debit is signed negative")
        XCTAssertTrue(text.contains("·"), "fields are dot-separated")
    }

    func testShareTextCreditIsSignedPositive() {
        let t = tx(account: accountA, direction: .credit, merchant: "Salary")
        let text = TransactionShareText.make(for: t, accountName: "Main",
                                             locale: Locale(identifier: "en_US"))
        XCTAssertTrue(text.contains("+"), "a credit is signed positive")
    }

    func testShareTextAppendsReferenceWhenProvided() {
        let t = tx(account: accountA, merchant: "Lulu")
        let text = TransactionShareText.make(for: t, accountName: "Main", reference: "BM-00042",
                                             locale: Locale(identifier: "en_US"))
        XCTAssertTrue(text.contains("BM-00042"), "reference is appended when present")
    }

    func testShareTextPutsNoteOnItsOwnLine() {
        let t = tx(account: accountA, merchant: "Lulu", note: "weekly shop")
        let text = TransactionShareText.make(for: t, accountName: "Main",
                                             locale: Locale(identifier: "en_US"))
        XCTAssertTrue(text.contains("\nweekly shop"), "note goes on a second line")
    }

    func testShareTextOmitsBlankMerchantAndAccount() {
        let t = tx(account: accountA, merchant: nil)
        let text = TransactionShareText.make(for: t, accountName: nil,
                                             locale: Locale(identifier: "en_US"))
        XCTAssertFalse(text.hasPrefix("·"), "no leading separator when merchant is absent")
    }

    // MARK: - NF-007 · TransferPairing

    func testFindsOppositeLegSameAmountDifferentAccount() {
        let debit = tx(account: accountA, minor: 50_000, direction: .debit)
        let credit = tx(account: accountB, minor: 50_000, direction: .credit,
                        date: baseDate.addingTimeInterval(120))   // 2 min later
        let match = TransferPairing.counterpart(for: debit, in: [debit, credit])
        XCTAssertEqual(match?.id, credit.id)
    }

    func testNoMatchWhenAmountDiffers() {
        let debit = tx(account: accountA, minor: 50_000, direction: .debit)
        let credit = tx(account: accountB, minor: 49_999, direction: .credit,
                        date: baseDate.addingTimeInterval(60))
        XCTAssertNil(TransferPairing.counterpart(for: debit, in: [debit, credit]))
    }

    func testNoMatchOnSameAccount() {
        let debit = tx(account: accountA, minor: 50_000, direction: .debit)
        let credit = tx(account: accountA, minor: 50_000, direction: .credit,
                        date: baseDate.addingTimeInterval(60))
        XCTAssertNil(TransferPairing.counterpart(for: debit, in: [debit, credit]),
                     "both legs on one account is not an inter-account transfer")
    }

    func testNoMatchOutsideTimeWindow() {
        let debit = tx(account: accountA, minor: 50_000, direction: .debit)
        let credit = tx(account: accountB, minor: 50_000, direction: .credit,
                        date: baseDate.addingTimeInterval(60 * 60 * 3))  // 3h later
        XCTAssertNil(TransferPairing.counterpart(for: debit, in: [debit, credit]))
    }

    func testNoMatchWhenCurrencyDiffers() {
        let debit = tx(account: accountA, minor: 50_000, direction: .debit, currency: .omr)
        let credit = tx(account: accountB, minor: 50_000, direction: .credit, currency: .usd,
                        date: baseDate.addingTimeInterval(60))
        XCTAssertNil(TransferPairing.counterpart(for: debit, in: [debit, credit]))
    }

    func testPicksClosestInTimeAmongCandidates() {
        let debit = tx(account: accountA, minor: 50_000, direction: .debit)
        let near = tx(account: accountB, minor: 50_000, direction: .credit,
                      date: baseDate.addingTimeInterval(30))
        let far = tx(account: accountB, minor: 50_000, direction: .credit,
                     date: baseDate.addingTimeInterval(600))
        let match = TransferPairing.counterpart(for: debit, in: [far, near, debit])
        XCTAssertEqual(match?.id, near.id, "ties break to the nearest leg in time")
    }
    func testMatchesOnlyUniqueBankReferenceAcrossPostingDays() {
        var debit = tx(account: accountA, minor: 8_125, direction: .debit)
        debit.rawMessage = "Transfer ref. BNZWMBTest9876"
        var settled = tx(account: accountB, minor: 8_125, direction: .credit,
                         date: baseDate.addingTimeInterval(2 * 24 * 3600))
        settled.rawMessage = "You have received OMR 8.125 from SAMPLE. Txn Id BNZWMBTest9876."
        var unrelated = tx(account: accountB, minor: 8_125, direction: .credit)
        unrelated.rawMessage = "Transfer ref. BNZWMBTest1234"
        XCTAssertEqual(TransferPairing.counterpart(for: debit, in: [unrelated, settled])?.id, settled.id)
        let competing = Transaction(accountId: accountB, amount: settled.amount, direction: .credit,
                                    date: settled.date, rawMessage: settled.rawMessage)
        XCTAssertNil(TransferPairing.counterpart(for: debit, in: [settled, competing]))
        settled.status = .reversed
        XCTAssertNil(TransferPairing.counterpart(for: debit, in: [settled]))
        XCTAssertNil(TransferPairing.counterpart(for: debit, in: [unrelated]))
    }
}
