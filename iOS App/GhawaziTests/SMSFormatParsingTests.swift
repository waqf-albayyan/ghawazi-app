// Invented examples of parser-specific SMS formats and sender routing.
import XCTest
@testable import Ghawazi

final class SMSFormatParsingTests: XCTestCase {

    /// The full launch set behind one engine — the production routing path.
    private let engine = ParsingEngine(templates: [
        BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(),
        BankNizwaTemplate(), DhofarTemplate(), SoharInternationalTemplate()
    ])

    /// Fixture folder and expected bank ID.
    private let banks: [(folder: String, bankId: String)] = [
        ("BankMuscat", "bank-muscat"), ("Meethaq", "meethaq"),
        ("BankNizwa", "bank-nizwa"), ("Alizz", "alizz"),
        ("Dhofar", "bank-dhofar"), ("SoharInternational", "sohar-international")
    ]

    func testFormatFixturesAreSynthetic() throws {
        for bank in banks {
            let f = try loadBankFixtures(bank.folder, fileName: "format-samples.json")
            XCTAssertTrue(f.synthetic, "\(bank.folder)/format-samples.json must be marked synthetic")
            XCTAssertEqual(f.bankId, bank.bankId)
            XCTAssertFalse(f.samples.isEmpty, "\(bank.folder) must include at least one sample")
        }
    }

    /// Sender routing must extract the expected fields and send foreign-currency debits to review.
    func testFormatSamplesParseRoutedBySender() throws {
        for bank in banks {
            for s in try loadBankFixtures(bank.folder, fileName: "format-samples.json").samples {
                let r = engine.parseDeterministically(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS)
                let result = try XCTUnwrap(r, "\(bank.bankId)/\(s.name) returned nil — still unreadable")
                XCTAssertEqual(result.bankId, bank.bankId, "\(bank.bankId)/\(s.name) routed to the wrong bank")
                XCTAssertTrue(result.hasRequiredFields, "\(bank.bankId)/\(s.name) missing a required field")
                // OMR parses are high confidence; a foreign-currency amount is deliberately demoted to
                // review (ACC-11), so it must land at .low (the review-queue band), not high.
                if s.expect.currency == nil || s.expect.currency == "OMR" {
                    XCTAssertEqual(result.overallConfidence.level, .high, "\(bank.bankId)/\(s.name) should be high confidence")
                } else {
                    XCTAssertEqual(result.overallConfidence.level, .low, "\(bank.bankId)/\(s.name) foreign-currency → review")
                }

                let e = s.expect
                if let dir = e.direction { XCTAssertEqual(result.direction.value?.rawValue, dir, "direction in \(s.name)") }
                if let minor = e.amountMinor {
                    XCTAssertEqual(result.amount.value?.amountMinor, minor, "amount in \(s.name)")
                    XCTAssertEqual(result.amount.value?.currency.code, e.currency, "currency in \(s.name)")
                }
                if let acct = e.accountRef { XCTAssertEqual(result.accountRef.value, acct, "accountRef in \(s.name)") }
                if let m = e.merchant { XCTAssertEqual(result.merchant.value, m, "merchant in \(s.name)") }
                if let bal = e.balanceMinor { XCTAssertEqual(result.balance.value?.amountMinor, bal, "balance in \(s.name)") }
                if let st = e.status { XCTAssertEqual(result.status.rawValue, st, "status in \(s.name)") }
            }
        }
    }

    /// Bank Muscat and Meethaq emit the IDENTICAL "Card of a/c … used for … Avl Bal" alert, so only the
    /// SMS sender can disambiguate them. With the sender each routes to its own bank; WITHOUT it the
    /// shared card format is ambiguous, so the engine refuses to guess (ACC-34) and leaves `bankId` nil
    /// rather than mis-attributing the Meethaq alert to whichever template is tried first (Bank Muscat).
    /// This is exactly why the Shortcut must forward the sender — the test pins the behaviour.
    func testSharedCardFormatNeedsSenderToDisambiguate() throws {
        let meethaq = try XCTUnwrap(try loadBankFixtures("Meethaq", fileName: "format-samples.json").samples
            .first { $0.name == "english-card-used-for" })

        let withSender = engine.parseDeterministically(rawMessage: meethaq.raw, senderId: meethaq.senderId, source: .shortcutsSMS)
        XCTAssertEqual(withSender?.bankId, "meethaq", "with the sender, the Meethaq alert routes to Meethaq")

        let withoutSender = engine.parseDeterministically(rawMessage: meethaq.raw, senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(withoutSender?.bankId,
                     "without a sender, the shared card format is ambiguous and must not guess a bank (ACC-34)")
    }

    /// Balance-only notices must not cross-claim between banks under SENDER-LESS content routing: a bare
    /// `balance OMR` / `is OMR` substring appears in several banks' formats, so each balance branch must
    /// be anchored to its own bank's wording. Every fixture was previously routed only by its own sender,
    /// so this loop (senderId: nil, first-match-wins) is the path that exposes the cross-claim.
    func testBalanceNoticesDoNotCrossClaimWithoutSender() throws {
        let allBanks: [(folder: String, bankId: String)] = [
            ("BankMuscat", "bank-muscat"), ("Alizz", "alizz"), ("Meethaq", "meethaq"),
            ("BankNizwa", "bank-nizwa"), ("Dhofar", "bank-dhofar"), ("SoharInternational", "sohar-international")
        ]
        for bank in allBanks {
            guard let balance = try loadBankFixtures(bank.folder).samples.first(where: { $0.type == "balance" }) else { continue }
            let r = engine.parseDeterministically(rawMessage: balance.raw, senderId: nil, source: .shortcutsSMS)
            XCTAssertEqual(r?.bankId, bank.bankId,
                           "\(bank.bankId) balance notice cross-claimed to \(r?.bankId ?? "nil") under content routing")
            XCTAssertFalse(r?.hasRequiredFields ?? true, "\(bank.bankId) balance notice is not a transaction")
        }
    }

    /// Both digit scripts must produce the same amount, date and account for the invented Arabic sample.
    func testArabicIndicDigitsNormaliseAndParse() throws {
        let sample = try XCTUnwrap(try loadBankFixtures("BankMuscat", fileName: "format-samples.json").samples
            .first { $0.name == "arabic-debit-card" })
        let arabicIndicDigits = Dictionary(uniqueKeysWithValues: zip("0123456789", "٠١٢٣٤٥٦٧٨٩"))
        let localized = String(sample.raw.map { arabicIndicDigits[$0] ?? $0 })

        let ascii = try XCTUnwrap(engine.parseDeterministically(
            rawMessage: sample.raw, senderId: sample.senderId, source: .shortcutsSMS))
        let arabic = try XCTUnwrap(engine.parseDeterministically(
            rawMessage: localized, senderId: sample.senderId, source: .shortcutsSMS))
        XCTAssertTrue(ascii.hasRequiredFields)
        XCTAssertTrue(arabic.hasRequiredFields)
        XCTAssertEqual(ascii.amount.value?.amountMinor, sample.expect.amountMinor)
        XCTAssertEqual(arabic.amount.value, ascii.amount.value)
        XCTAssertEqual(arabic.accountRef.value, sample.expect.accountRef)
        XCTAssertEqual(arabic.date.value, ascii.date.value)
        XCTAssertEqual(arabic.bankId, "bank-muscat")
    }
}
