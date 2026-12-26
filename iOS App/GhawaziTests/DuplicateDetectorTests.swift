// v0.2.6-alpha — Duplicate detection.
// Re-submitting an identical / near-identical message must not yield a second transaction.
import XCTest
@testable import Ghawazi

final class DuplicateDetectorTests: XCTestCase {

    private let detector = DuplicateDetector()

    // MARK: - Fixtures (builders)

    /// A fully-formed transaction `ParseResult`. Callers vary only what a test cares about.
    private func txResult(
        raw: String,
        bankId: String? = "bank-muscat",
        accountRef: String? = "1234",
        amountMinor: Int64 = 25_500,
        direction: TransactionDirection = .debit,
        date: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> ParseResult {
        ParseResult(
            rawMessage: raw,
            senderId: nil,
            bankId: bankId,
            importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: amountMinor, currency: .omr), confidence: .high),
            direction: ParsedField(value: direction, confidence: .high),
            date: ParsedField(value: date, confidence: .high),
            accountRef: ParsedField(value: accountRef, confidence: .high)
        )
    }

    /// A balance-only notice: no required fields, so it is not a transaction.
    private func balanceResult(raw: String, balanceMinor: Int64 = 1_234_560) -> ParseResult {
        ParseResult(
            rawMessage: raw,
            importSource: .shortcutsSMS,
            amount: ParsedField(value: nil, confidence: .low),
            direction: ParsedField(value: nil, confidence: .low),
            date: ParsedField(value: nil, confidence: .low),
            balance: ParsedField(value: Money(amountMinor: balanceMinor, currency: .omr), confidence: .high)
        )
    }

    // MARK: - Raw fingerprint

    func testRawFingerprintNormalizesWhitespaceAndCase() {
        let a = detector.rawFingerprint("  Bank Muscat:   OMR 25.500\n debited  ")
        let b = detector.rawFingerprint("bank muscat: omr 25.500 debited")
        XCTAssertEqual(a, b)
    }

    func testRawFingerprintDistinguishesDifferentContent() {
        XCTAssertNotEqual(
            detector.rawFingerprint("OMR 25.500 debited"),
            detector.rawFingerprint("OMR 30.000 debited")
        )
    }

    // MARK: - Content signature

    func testSignatureNilForNonTransaction() {
        XCTAssertNil(detector.signature(for: balanceResult(raw: "balance is OMR 1.234")),
                     "a balance-only notice has no transaction signature")
    }

    func testSignatureEqualForSameTransactionFields() {
        let a = txResult(raw: "Bank Muscat: debited OMR 25.500")
        let b = txResult(raw: "Fwd: Bank Muscat: debited OMR 25.500") // different text, same fields
        XCTAssertEqual(detector.signature(for: a), detector.signature(for: b))
    }

    func testSignatureDiffersOnAmountAccountTimeOrDirection() {
        let base = txResult(raw: "x")
        XCTAssertNotEqual(detector.signature(for: base),
                          detector.signature(for: txResult(raw: "x", amountMinor: 30_000)))
        XCTAssertNotEqual(detector.signature(for: base),
                          detector.signature(for: txResult(raw: "x", accountRef: "9999")))
        XCTAssertNotEqual(detector.signature(for: base),
                          detector.signature(for: txResult(raw: "x", direction: .credit)))
        XCTAssertNotEqual(detector.signature(for: base),
                          detector.signature(for: txResult(raw: "x",
                              date: Date(timeIntervalSince1970: 1_700_000_060)))) // +60s
    }

    // MARK: - Pairwise / collection (stateless)

    func testPairwiseDuplicateByRawAndBySignature() {
        let original = txResult(raw: "Bank Muscat: debited OMR 25.500 on 18/06/2026")
        // Same text modulo whitespace/case → duplicate by raw fingerprint.
        let reSent = txResult(raw: "BANK MUSCAT:  debited OMR 25.500 on 18/06/2026 ")
        XCTAssertTrue(detector.isDuplicate(reSent, of: original))
        // Different text, same parsed transaction → duplicate by content signature.
        let forwarded = txResult(raw: "Fwd: receipt — debited OMR 25.500")
        XCTAssertTrue(detector.isDuplicate(forwarded, of: original))
    }

    func testPairwiseNotDuplicateForDistinctTransactions() {
        let a = txResult(raw: "Bank Muscat: debited OMR 25.500")
        let b = txResult(raw: "Bank Muscat: debited OMR 30.000", amountMinor: 30_000)
        XCTAssertFalse(detector.isDuplicate(a, of: b))
    }

    func testContainsDuplicateScansCollection() {
        let existing = [
            txResult(raw: "a", amountMinor: 10_000),
            txResult(raw: "b", amountMinor: 25_500)
        ]
        XCTAssertTrue(detector.containsDuplicate(of: txResult(raw: "c", amountMinor: 25_500), in: existing))
        XCTAssertFalse(detector.containsDuplicate(of: txResult(raw: "c", amountMinor: 99_000), in: existing))
    }

    // MARK: - Ledger (the IngestionService surface): re-send yields no second transaction

    func testLedgerRejectsIdenticalReSend() {
        var ledger = DuplicateLedger()
        let raw = "Bank Muscat: Your account XXXXXX1234 has been debited OMR 25.500"
        XCTAssertTrue(ledger.registerIfNew(rawMessage: raw))   // first time: new
        XCTAssertFalse(ledger.registerIfNew(rawMessage: raw))  // re-send: duplicate
        XCTAssertEqual(ledger.count, 1)
    }

    func testLedgerRejectsWhitespaceAndCaseVariant() {
        var ledger = DuplicateLedger()
        XCTAssertTrue(ledger.registerIfNew(rawMessage: "OMR 25.500 debited at LULU"))
        XCTAssertFalse(ledger.registerIfNew(rawMessage: "  omr 25.500   DEBITED at lulu\n"))
        XCTAssertEqual(ledger.count, 1)
    }

    func testLedgerRejectsForwardedSameTransactionBySignature() {
        var ledger = DuplicateLedger()
        let original = txResult(raw: "Bank Muscat: debited OMR 25.500 at LULU")
        let forwarded = txResult(raw: "Fwd: Bank Muscat: debited OMR 25.500 at LULU via Shortcuts")
        XCTAssertTrue(ledger.registerIfNew(original))
        XCTAssertFalse(ledger.registerIfNew(forwarded), "different text but identical transaction")
        XCTAssertEqual(ledger.count, 1)
    }

    func testLedgerKeepsGenuinelyDifferentTransactions() {
        var ledger = DuplicateLedger()
        XCTAssertTrue(ledger.registerIfNew(txResult(raw: "t1", amountMinor: 25_500)))
        XCTAssertTrue(ledger.registerIfNew(txResult(raw: "t2", amountMinor: 30_000)))      // diff amount
        XCTAssertTrue(ledger.registerIfNew(txResult(raw: "t3", accountRef: "9999")))       // diff account
        XCTAssertTrue(ledger.registerIfNew(txResult(raw: "t4",
            date: Date(timeIntervalSince1970: 1_700_000_060))))                            // diff time
        XCTAssertEqual(ledger.count, 4)
    }

    func testLedgerBalanceNoticesDedupeByRawOnly() {
        var ledger = DuplicateLedger()
        let notice = balanceResult(raw: "Bank Muscat: balance is OMR 1,234.560")
        XCTAssertTrue(ledger.registerIfNew(notice))
        XCTAssertFalse(ledger.registerIfNew(notice), "identical balance notice is a duplicate")
        // A different balance notice (no signature) must NOT be merged into the first.
        let other = balanceResult(raw: "Bank Muscat: balance is OMR 9,999.000", balanceMinor: 9_999_000)
        XCTAssertTrue(ledger.registerIfNew(other))
        XCTAssertEqual(ledger.count, 2)
    }

    func testIsDuplicateDoesNotRecord() {
        var ledger = DuplicateLedger()
        XCTAssertFalse(ledger.isDuplicate(rawMessage: "hello"))
        XCTAssertEqual(ledger.count, 0, "isDuplicate must not mutate the ledger")
        XCTAssertTrue(ledger.registerIfNew(rawMessage: "hello"))
        XCTAssertTrue(ledger.isDuplicate(rawMessage: "hello"))
    }

    // MARK: - Integration: re-parsing the same SMS through the engine yields one transaction

    func testReParsedFixtureMessageIsDedupedThroughEngine() async throws {
        let engine = ParsingEngine(templates: [BankMuscatTemplate()])
        let debit = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "debit" })

        let first  = try await engine.parse(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        let second = try await engine.parse(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)

        var ledger = DuplicateLedger()
        XCTAssertTrue(ledger.registerIfNew(try XCTUnwrap(first)))
        XCTAssertFalse(ledger.registerIfNew(try XCTUnwrap(second)), "same SMS parsed twice is one transaction")
        XCTAssertEqual(ledger.count, 1)
    }

    func testDistinctFixtureMessagesAreNotDeduped() async throws {
        let engine = ParsingEngine(templates: [BankMuscatTemplate()])
        let samples = try loadBankFixtures("BankMuscat").samples
        let debit  = try XCTUnwrap(samples.first { $0.type == "debit" })
        let credit = try XCTUnwrap(samples.first { $0.type == "credit" })

        var ledger = DuplicateLedger()
        let d = try await engine.parse(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        let c = try await engine.parse(rawMessage: credit.raw, senderId: credit.senderId, source: .shortcutsSMS)
        XCTAssertTrue(ledger.registerIfNew(try XCTUnwrap(d)))
        XCTAssertTrue(ledger.registerIfNew(try XCTUnwrap(c)), "a distinct credit is not a duplicate of the debit")
        XCTAssertEqual(ledger.count, 2)
    }
}
