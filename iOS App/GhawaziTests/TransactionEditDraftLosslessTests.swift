// D-1 — an unedited transaction must survive the edit round-trip byte-for-byte.
//
// THE BUG THIS PINS. `TransactionEditDraft` did not carry `tags`, `splits`, `reference`,
// `linkedTransferId` or `isSampleData`, so `makeTransaction()` fell through to their defaults in
// `Transaction.init` (`[]`, `nil`, `nil`, `nil`, `false`). Opening a transaction and saving it — even
// just correcting a typo in the merchant name — silently reset all five, with nothing on screen to
// suggest it and no way to undo it. Four are load-bearing: `reference` is what `DuplicateDetector`
// dedups bank messages on, `linkedTransferId` pairs the two halves of a transfer (clearing one side
// orphans the other), `splits` is the bill-split result and is unreachable from this screen, and
// `isSampleData` is the honesty flag that keeps seeded/decoy rows out of the real ledger.
//
// A fix was written a month ago (commit `520e6c3`, preserved as tag `rescued/520e6c3-edit-data-loss`)
// and never landed on main. It shipped with a test that listed the fields it fixed — which is exactly
// the shape of test that would NOT have caught `isSampleData`, added to `Transaction` afterwards.
//
// So the primary test here is deliberately NOT a list of fields. `testUnchangedDraftRoundTripsExactly`
// asserts full `Transaction` equality, so ANY field added to the model in future — one nobody thought
// to thread through the draft — fails this immediately. The per-field tests below exist only to make a
// failure diagnosable; equality is the guarantee.
import XCTest
@testable import Ghawazi

final class TransactionEditDraftLosslessTests: XCTestCase {

    /// A transaction with every optional field populated — the point is that nothing is left at its
    /// default, so a dropped field always shows up as a difference.
    private func fullyPopulated() -> Transaction {
        Transaction(
            accountId: UUID(),
            amount: Money(amountMinor: 12_750, currency: .omr),
            direction: .debit,
            date: Date(timeIntervalSince1970: 1_750_000_000),
            merchantName: "Carrefour Muscat",
            categoryId: UUID(),
            confidence: .medium,
            status: .posted,
            note: "weekly shop",
            location: "Muscat",
            rawMessage: "Your account was debited OMR 12.750 at CARREFOUR",
            excludedFromReports: true,
            isBusiness: true,
            isSampleData: true,
            tags: ["groceries", "reimbursable"],
            splits: [TransactionSplit(categoryId: UUID(), amountMinor: 7_000, note: "food"),
                     TransactionSplit(categoryId: UUID(), amountMinor: 5_750, note: "household")],
            reference: "BM-00042",
            linkedTransferId: UUID(),
            fieldProvenance: nil,
            createdAt: Date(timeIntervalSince1970: 1_749_000_000)
        )
    }

    // MARK: - The guarantee

    /// THE test. Load a transaction into the draft, change nothing, rebuild it — the result must equal
    /// the original exactly. This is what makes the draft lossless for fields nobody has thought of yet:
    /// add a property to `Transaction` and forget to thread it through the draft, and this fails.
    func testUnchangedDraftRoundTripsExactly() throws {
        let original = fullyPopulated()
        let draft = TransactionEditDraft(transaction: original)

        guard case .success(let rebuilt) = draft.makeTransaction() else {
            return XCTFail("an unedited, valid transaction must rebuild")
        }

        XCTAssertEqual(
            rebuilt, original,
            """
            The edit round-trip is LOSSY. A field on `Transaction` is not carried by \
            `TransactionEditDraft`, so saving an unchanged transaction silently resets it to its \
            default. Add it to the draft (a `let`, seeded in `init`, passed in `makeTransaction()`) \
            rather than relaxing this assertion — see the D-1 note in TransactionDetailView.swift.
            """
        )
    }

    /// The realistic path: the user edits ONE field. Everything else must still survive — this is the
    /// scenario the bug actually hit, since a draft is only saved after some edit.
    func testEditingOnlyTheMerchantPreservesEverythingElse() throws {
        let original = fullyPopulated()
        var draft = TransactionEditDraft(transaction: original)
        draft.merchantName = "Lulu Hypermarket"

        guard case .success(let rebuilt) = draft.makeTransaction() else {
            return XCTFail("a merchant edit must rebuild")
        }

        XCTAssertEqual(rebuilt.merchantName, "Lulu Hypermarket", "the edit must apply")
        // Everything the screen does not edit must be identical to the original.
        XCTAssertEqual(rebuilt.tags, original.tags)
        XCTAssertEqual(rebuilt.splits, original.splits)
        XCTAssertEqual(rebuilt.reference, original.reference)
        XCTAssertEqual(rebuilt.linkedTransferId, original.linkedTransferId)
        XCTAssertEqual(rebuilt.isSampleData, original.isSampleData)
        XCTAssertEqual(rebuilt.excludedFromReports, original.excludedFromReports)
        XCTAssertEqual(rebuilt.rawMessage, original.rawMessage)
        XCTAssertEqual(rebuilt.location, original.location)
        XCTAssertEqual(rebuilt.id, original.id, "identity must never change on edit")
        XCTAssertEqual(rebuilt.createdAt, original.createdAt)
    }

    // MARK: - Per-field, for diagnosability

    /// `reference` is what `DuplicateDetector` dedups bank messages on, so losing it can let the same
    /// bank SMS import twice as two separate transactions.
    func testReferenceSurvives() throws {
        let original = fullyPopulated()
        var draft = TransactionEditDraft(transaction: original)
        draft.note = "edited"
        guard case .success(let rebuilt) = draft.makeTransaction() else { return XCTFail("rebuild") }
        XCTAssertEqual(rebuilt.reference, "BM-00042")
    }

    /// Clearing one side of a transfer orphans the other, which still points back at this row.
    func testLinkedTransferIdSurvives() throws {
        let original = fullyPopulated()
        var draft = TransactionEditDraft(transaction: original)
        draft.note = "edited"
        guard case .success(let rebuilt) = draft.makeTransaction() else { return XCTFail("rebuild") }
        XCTAssertEqual(rebuilt.linkedTransferId, original.linkedTransferId)
        XCTAssertNotNil(rebuilt.linkedTransferId)
    }

    /// Splits are produced by bill-splitting and are unreachable from this screen — once dropped they
    /// cannot be re-entered here.
    func testSplitsSurviveWithTheirAmounts() throws {
        let original = fullyPopulated()
        var draft = TransactionEditDraft(transaction: original)
        draft.note = "edited"
        guard case .success(let rebuilt) = draft.makeTransaction() else { return XCTFail("rebuild") }
        XCTAssertEqual(rebuilt.splits?.count, 2)
        XCTAssertEqual(rebuilt.splits?.map(\.amountMinor), [7_000, 5_750])
    }

    func testTagsSurvive() throws {
        let original = fullyPopulated()
        var draft = TransactionEditDraft(transaction: original)
        draft.note = "edited"
        guard case .success(let rebuilt) = draft.makeTransaction() else { return XCTFail("rebuild") }
        XCTAssertEqual(rebuilt.tags, ["groceries", "reimbursable"])
    }

    /// The honesty flag. Resetting it to `false` promotes a seeded/decoy row into the real ledger —
    /// precisely the confusion `PROJECT_DESCRIPTION.md` introduced `isSampleData` to make impossible.
    /// This field postdates the original fix, which is why the equality test above matters more than
    /// any hand-maintained list.
    func testSampleDataFlagSurvives() throws {
        let original = fullyPopulated()
        var draft = TransactionEditDraft(transaction: original)
        draft.note = "edited"
        guard case .success(let rebuilt) = draft.makeTransaction() else { return XCTFail("rebuild") }
        XCTAssertTrue(rebuilt.isSampleData, "a sample/decoy row must not become real by being edited")
    }

    /// A real transaction must not gain the flag either — the carry is verbatim in both directions.
    func testRealTransactionDoesNotBecomeSampleData() throws {
        let real = Transaction(accountId: UUID(),
                               amount: Money(amountMinor: 1_000, currency: .omr),
                               direction: .debit,
                               date: Date(),
                               isSampleData: false)
        var draft = TransactionEditDraft(transaction: real)
        draft.note = "edited"
        guard case .success(let rebuilt) = draft.makeTransaction() else { return XCTFail("rebuild") }
        XCTAssertFalse(rebuilt.isSampleData)
    }

    /// The empty/nil case must round-trip too — `[]` must not become `nil`, or vice versa.
    func testEmptyOptionalsRoundTripUnchanged() throws {
        let bare = Transaction(accountId: UUID(),
                               amount: Money(amountMinor: 500, currency: .omr),
                               direction: .credit,
                               date: Date(timeIntervalSince1970: 1_700_000_000))
        let draft = TransactionEditDraft(transaction: bare)
        guard case .success(let rebuilt) = draft.makeTransaction() else { return XCTFail("rebuild") }
        XCTAssertEqual(rebuilt, bare)
        XCTAssertEqual(rebuilt.tags, [])
        XCTAssertNil(rebuilt.splits)
        XCTAssertNil(rebuilt.reference)
        XCTAssertNil(rebuilt.linkedTransferId)
    }
}
