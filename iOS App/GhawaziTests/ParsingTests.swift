// Repeatable parser tests with invented examples.
// v0.2.0: BankTemplate protocol contract.
// v0.2.1: SenderResolver routing.
// v0.2.2: ParsingEngine deterministic pipeline.
// v0.2.3: Bank Muscat template and synthetic fixtures.
// v0.2.4: remaining Oman templates (Alizz, Meethaq, Bank Nizwa, Dhofar), fixture-driven.
// v0.2.5: 6th bank (Sohar International), completing the launch set of 6.
// v0.2.7: accuracy harness — per-bank + overall, enforcing the 85% launch gate.
//         (v0.2.6 duplicate detection lives in DuplicateDetectorTests.swift.)
import XCTest
@testable import Ghawazi

// MARK: - v0.2.0 — BankTemplate protocol contract

final class BankTemplateProtocolTests: XCTestCase {

    // A minimal in-process mock to verify protocol conformance compiles and behaves.
    private struct MockTemplate: BankTemplate {
        let bankId      = "mock-bank"
        let displayName = "Mock Bank"
        let senderIds   = ["MOCK-BANK", "MockBank-OM"]

        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
            nil // deliberately non-matching
        }
    }

    private let template = MockTemplate()

    func testRecognisesKnownSenderExact() {
        XCTAssertTrue(template.recognises(senderId: "MOCK-BANK"))
    }

    func testRecognisesKnownSenderCaseInsensitive() {
        XCTAssertTrue(template.recognises(senderId: "mock-bank"))
        XCTAssertTrue(template.recognises(senderId: "Mock-Bank"))
        XCTAssertTrue(template.recognises(senderId: "mockbank-om"))
    }

    func testDoesNotRecogniseUnknownSender() {
        XCTAssertFalse(template.recognises(senderId: "OTHER-BANK"))
        XCTAssertFalse(template.recognises(senderId: ""))
    }

    func testExtractReturnsNilForNonMatchingMessage() {
        let result = template.extract(
            rawMessage: "some random SMS",
            senderId: "MOCK-BANK",
            source: .shortcutsSMS
        )
        XCTAssertNil(result)
    }

    // Confidence preset sanity: required > optional, both clamped to [0,1].
    func testConfidencePresets() {
        let req = MockTemplate.requiredFieldConfidence
        let opt = MockTemplate.optionalFieldConfidence
        let misReq = MockTemplate.missingRequiredConfidence
        let misOpt = MockTemplate.missingOptionalConfidence

        XCTAssertGreaterThan(req.score, opt.score)
        XCTAssertEqual(misReq.level, .low)
        XCTAssertEqual(misOpt.level, .low)
        XCTAssertEqual(misReq.score, 0.0)
        XCTAssertEqual(misOpt.score, 0.0)

        for c in [req, opt, misReq, misOpt] {
            XCTAssertGreaterThanOrEqual(c.score, 0.0)
            XCTAssertLessThanOrEqual(c.score, 1.0)
        }
    }
}

// MARK: - v0.2.1 — SenderResolver routing

final class SenderResolverTests: XCTestCase {

    /// A non-parsing stub standing in for a real template; only its routing
    /// metadata (bankId / senderIds) matters here. `extract` always declines.
    private struct StubTemplate: BankTemplate {
        let bankId: String
        let displayName: String
        let senderIds: [String]

        init(bankId: String, displayName: String, senderIds: [String]) {
            self.bankId = bankId
            self.displayName = displayName
            self.senderIds = senderIds
        }

        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
            nil
        }
    }

    // A representative multi-bank set (real senderIds arrive with each template in v0.2.3+).
    private let muscat  = StubTemplate(bankId: "bank-muscat", displayName: "Bank Muscat",
                                       senderIds: ["BankMuscat", "BkMuscat-OM"])
    private let nizwa   = StubTemplate(bankId: "bank-nizwa",  displayName: "Bank Nizwa",
                                       senderIds: ["BankNizwa"])
    private let alizz   = StubTemplate(bankId: "alizz",       displayName: "Alizz Islamic Bank",
                                       senderIds: ["Alizz", "AlizzBank"])

    private var resolver: SenderResolver {
        SenderResolver(templates: [muscat, nizwa, alizz])
    }

    // MARK: Correct routing

    func testResolvesExactSenderToCorrectBank() {
        XCTAssertEqual(resolver.resolve(senderId: "BankMuscat")?.bankId, "bank-muscat")
        XCTAssertEqual(resolver.resolve(senderId: "BankNizwa")?.bankId, "bank-nizwa")
        XCTAssertEqual(resolver.resolve(senderId: "Alizz")?.bankId, "alizz")
    }

    func testResolvesAnyOfATemplatesSenderIds() {
        XCTAssertEqual(resolver.resolve(senderId: "BkMuscat-OM")?.bankId, "bank-muscat")
        XCTAssertEqual(resolver.resolve(senderId: "AlizzBank")?.bankId, "alizz")
    }

    func testResolutionIsCaseInsensitive() {
        XCTAssertEqual(resolver.resolve(senderId: "bankmuscat")?.bankId, "bank-muscat")
        XCTAssertEqual(resolver.resolve(senderId: "ALIZZ")?.bankId, "alizz")
        XCTAssertEqual(resolver.resolve(senderId: "BankNizWa")?.bankId, "bank-nizwa")
    }

    func testResolutionTrimsSurroundingWhitespace() {
        XCTAssertEqual(resolver.resolve(senderId: "  BankMuscat  ")?.bankId, "bank-muscat")
        XCTAssertEqual(resolver.resolve(senderId: "\nAlizz\t")?.bankId, "alizz")
    }

    // MARK: No wrong guesses

    func testUnknownSenderResolvesToNil() {
        XCTAssertNil(resolver.resolve(senderId: "HSBC"))
        XCTAssertNil(resolver.resolve(senderId: "Some-Random-Sender"))
    }

    func testNilSenderResolvesToNil() {
        XCTAssertNil(resolver.resolve(senderId: nil))
    }

    func testEmptyOrWhitespaceSenderResolvesToNil() {
        XCTAssertNil(resolver.resolve(senderId: ""))
        XCTAssertNil(resolver.resolve(senderId: "   "))
        XCTAssertNil(resolver.resolve(senderId: "\n\t"))
    }

    func testPartialSenderMatchDoesNotResolve() {
        // Substring of a known sender must not be treated as a match — exact only.
        XCTAssertNil(resolver.resolve(senderId: "Bank"))
        XCTAssertNil(resolver.resolve(senderId: "Muscat"))
    }

    // MARK: Convenience + edge cases

    func testBankIdConvenienceMatchesResolve() {
        XCTAssertEqual(resolver.bankId(forSenderId: "BankNizwa"), "bank-nizwa")
        XCTAssertNil(resolver.bankId(forSenderId: "Unknown"))
        XCTAssertNil(resolver.bankId(forSenderId: nil))
    }

    func testEmptyResolverNeverMatches() {
        let empty = SenderResolver(templates: [])
        XCTAssertNil(empty.resolve(senderId: "BankMuscat"))
        XCTAssertNil(empty.bankId(forSenderId: "BankMuscat"))
    }

    func testFirstMatchingTemplateWins() {
        // Two templates claiming the same sender: priority order (array order) decides.
        let a = StubTemplate(bankId: "bank-a", displayName: "A", senderIds: ["SHARED"])
        let b = StubTemplate(bankId: "bank-b", displayName: "B", senderIds: ["SHARED"])
        XCTAssertEqual(SenderResolver(templates: [a, b]).resolve(senderId: "SHARED")?.bankId, "bank-a")
        XCTAssertEqual(SenderResolver(templates: [b, a]).resolve(senderId: "SHARED")?.bankId, "bank-b")
    }
}

// MARK: - v0.2.2 — ParsingEngine deterministic pipeline

final class ParsingEngineTests: XCTestCase {

    /// A template that "matches" only when the message contains its `marker`, and then
    /// returns a fully-formed high-confidence result. Stands in for a real regex template
    /// so the engine's orchestration can be tested without the v0.2.3+ bank templates.
    private struct MarkerTemplate: BankTemplate {
        let bankId: String
        let displayName: String
        let senderIds: [String]
        let marker: String

        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? {
            guard rawMessage.range(of: marker, options: .caseInsensitive) != nil else { return nil }
            return ParseResult(
                rawMessage: rawMessage,
                senderId: senderId,
                bankId: bankId,
                importSource: source,
                amount: ParsedField(value: Money(amountMinor: 1250, currency: .omr),
                                    confidence: Self.requiredFieldConfidence),
                direction: ParsedField(value: .debit, confidence: Self.requiredFieldConfidence),
                date: ParsedField(value: Date(timeIntervalSince1970: 0),
                                  confidence: Self.requiredFieldConfidence)
            )
        }
    }

    private let muscat = MarkerTemplate(bankId: "bank-muscat", displayName: "Bank Muscat",
                                        senderIds: ["BankMuscat"], marker: "MUSCAT-TXN")
    private let alizz  = MarkerTemplate(bankId: "alizz", displayName: "Alizz Islamic Bank",
                                        senderIds: ["Alizz"], marker: "ALIZZ-TXN")

    private var engine: ParsingEngine {
        ParsingEngine(templates: [muscat, alizz])
    }

    // MARK: Sender-routed extraction

    func testKnownSenderRoutesToItsTemplate() async throws {
        let result = try await engine.parse(rawMessage: "Purchase MUSCAT-TXN at shop",
                                            senderId: "BankMuscat", source: .shortcutsSMS)
        XCTAssertEqual(result?.bankId, "bank-muscat")
    }

    func testKnownSenderIsAuthoritative_noFallthroughToOtherBanks() async throws {
        // Sender resolves to Bank Muscat, but the body only matches Alizz's format.
        // We must NOT mis-attribute it to Alizz — a known sender is authoritative.
        let result = try await engine.parse(rawMessage: "Purchase ALIZZ-TXN at shop",
                                            senderId: "BankMuscat", source: .shortcutsSMS)
        XCTAssertNil(result)
    }

    func testKnownSenderNonFinancialMessageReturnsNil() async throws {
        // e.g. an OTP from a real bank: sender known, but no template field match.
        let result = try await engine.parse(rawMessage: "Your OTP is 123456",
                                            senderId: "BankMuscat", source: .shortcutsSMS)
        XCTAssertNil(result)
    }

    // MARK: Content fallback for unknown / absent senders

    func testUnknownSenderFallsBackToContentMatch() async throws {
        // Sender string present but not recognised → content fallback across templates.
        let result = try await engine.parse(rawMessage: "Purchase ALIZZ-TXN at shop",
                                            senderId: "HSBC", source: .shortcutsSMS)
        XCTAssertEqual(result?.bankId, "alizz")
    }

    func testNilSenderFallsBackToContentMatch() async throws {
        let result = try await engine.parse(rawMessage: "Purchase MUSCAT-TXN at shop",
                                            senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.bankId, "bank-muscat")
    }

    func testUnrecognisedMessageReturnsNil() async throws {
        let result = try await engine.parse(rawMessage: "Totally unrelated text",
                                            senderId: nil, source: .manual)
        XCTAssertNil(result)
    }

    func testFirstContentMatchWinsByOrder() async throws {
        // A message that both templates would claim; array order decides.
        let both = "MUSCAT-TXN and ALIZZ-TXN together"
        let muscatFirst = ParsingEngine(templates: [muscat, alizz])
        let alizzFirst  = ParsingEngine(templates: [alizz, muscat])
        let r1 = try await muscatFirst.parse(rawMessage: both, senderId: nil, source: .manual)
        let r2 = try await alizzFirst.parse(rawMessage: both, senderId: nil, source: .manual)
        XCTAssertEqual(r1?.bankId, "bank-muscat")
        XCTAssertEqual(r2?.bankId, "alizz")
    }

    // MARK: Result shape

    func testResultCarriesConfidenceAndSource() async throws {
        let result = try await engine.parse(rawMessage: "Purchase MUSCAT-TXN at shop",
                                            senderId: "BankMuscat", source: .shortcutsSMS)
        let unwrapped = try XCTUnwrap(result)
        XCTAssertTrue(unwrapped.hasRequiredFields)
        XCTAssertEqual(unwrapped.overallConfidence.level, .high)
        XCTAssertEqual(unwrapped.importSource, .shortcutsSMS)
    }

    func testEmptyEngineReturnsNil() async throws {
        let empty = ParsingEngine(templates: [])
        let r1 = try await empty.parse(rawMessage: "MUSCAT-TXN", senderId: "BankMuscat", source: .manual)
        let r2 = try await empty.parse(rawMessage: "MUSCAT-TXN", senderId: nil, source: .manual)
        XCTAssertNil(r1)
        XCTAssertNil(r2)
    }
}

// MARK: - v0.2.3 — Bank Muscat template (synthetic fixtures)

/// Decoded shape of `Fixtures/<Bank>/samples.json`. Shared by later per-bank tests.
struct BankFixtureFile: Decodable {
    let bankId: String
    let synthetic: Bool
    let samples: [Sample]

    struct Sample: Decodable {
        let name: String
        let type: String          // "debit" | "credit" | "balance" | "declined" | "reversed" | "noise"
        let senderId: String?
        let raw: String
        let expect: Expect
    }

    struct Expect: Decodable {
        let direction: String?
        let amountMinor: Int64?
        let currency: String?
        let accountRef: String?
        let merchant: String?
        let balanceMinor: Int64?
        /// Optional settlement-state expectation (v0.13.8): "posted" | "declined" | "reversed". Absent in
        /// older fixtures → no assertion. A "declined" sample expects suppression (no transaction).
        let status: String?
    }
}

/// Loads a bank corpus from the test bundle. `samples.json` is the synthetic corpus and
/// Additional format cases use synthetic alerts.
func loadBankFixtures(_ bank: String, fileName: String = "samples.json") throws -> BankFixtureFile {
    try TestResources.decodeFixture(BankFixtureFile.self, folder: bank, fileName: fileName)
}

final class BankMuscatTemplateTests: XCTestCase {

    private let template = BankMuscatTemplate()

    func testIdentity() {
        XCTAssertEqual(template.bankId, "bank-muscat")
        XCTAssertTrue(template.recognises(senderId: "bankmuscat"))
        XCTAssertTrue(template.recognises(senderId: "Bank Muscat"))
    }

    func testDefaultFixturesAreSynthetic() throws {
        let fixtures = try loadBankFixtures("BankMuscat")
        XCTAssertEqual(fixtures.bankId, "bank-muscat")
        XCTAssertTrue(fixtures.synthetic, "Bank Muscat fixtures must be marked synthetic.")
        XCTAssertFalse(fixtures.samples.isEmpty)
    }

    // Done-when: all Bank Muscat fixtures parse with correct amount + direction + account.
    func testAllFixturesParseExpectedFields() throws {
        for sample in try loadBankFixtures("BankMuscat").samples {
            let r = try XCTUnwrap(
                template.extract(rawMessage: sample.raw, senderId: sample.senderId, source: .shortcutsSMS),
                "Template returned nil for \(sample.name)"
            )
            let e = sample.expect

            if let dir = e.direction {
                XCTAssertEqual(r.direction.value?.rawValue, dir, "direction in \(sample.name)")
            }
            if let minor = e.amountMinor {
                XCTAssertEqual(r.amount.value?.amountMinor, minor, "amount in \(sample.name)")
                XCTAssertEqual(r.amount.value?.currency.code, e.currency, "currency in \(sample.name)")
            }
            if let acct = e.accountRef {
                XCTAssertEqual(r.accountRef.value, acct, "accountRef in \(sample.name)")
            }
            if let merchant = e.merchant {
                XCTAssertEqual(r.merchant.value, merchant, "merchant in \(sample.name)")
            }
            if let bal = e.balanceMinor {
                XCTAssertEqual(r.balance.value?.amountMinor, bal, "balance in \(sample.name)")
            }
        }
    }

    func testTransactionFixturesAreHighConfidence() throws {
        for sample in try loadBankFixtures("BankMuscat").samples where sample.type != "balance" {
            let r = try XCTUnwrap(template.extract(rawMessage: sample.raw, senderId: sample.senderId, source: .shortcutsSMS))
            XCTAssertTrue(r.hasRequiredFields, "\(sample.name) should have all required fields")
            XCTAssertEqual(r.overallConfidence.level, .high, "\(sample.name) should be high confidence")
        }
    }

    func testBalanceFixtureIsLowConfidenceNonTransaction() throws {
        let balance = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "balance" })
        let r = try XCTUnwrap(template.extract(rawMessage: balance.raw, senderId: balance.senderId, source: .shortcutsSMS))
        XCTAssertFalse(r.hasRequiredFields, "a balance notice is not a transaction")
        XCTAssertEqual(r.overallConfidence.level, .low)
        XCTAssertNotNil(r.balance.value)
    }

    func testNonFinancialMessageDeclines() {
        XCTAssertNil(template.extract(rawMessage: "Your OTP is 123456", senderId: "BankMuscat", source: .shortcutsSMS))
    }

    func testParsesThroughEngine() async throws {
        let engine = ParsingEngine(templates: [template])
        let debit = try XCTUnwrap(try loadBankFixtures("BankMuscat").samples.first { $0.type == "debit" })
        let result = try await engine.parse(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
        XCTAssertEqual(result?.bankId, "bank-muscat")
        XCTAssertEqual(result?.direction.value, .debit)
    }
}

// MARK: - v0.2.4–v0.2.5 — Remaining launch templates (Alizz, Meethaq, Nizwa, Dhofar, Sohar)

/// Fixture-driven tests for the non-Muscat launch banks, parameterised over one table so each new
/// bank is one row, not a new copy of every assertion. Each template parses its OWN synthetic
/// fixtures (`Fixtures/<folder>/samples.json`). Bank Muscat has its own test class above.
final class OmanBankTemplatesTests: XCTestCase {

    /// (fixture folder, template, expected bankId) — one row per non-Muscat launch bank.
    /// Rows 1–4 are v0.2.4; row 5 (Sohar International) is the v0.2.5 sixth bank.
    private let banks: [(folder: String, template: BankTemplate, bankId: String)] = [
        ("Alizz",              AlizzTemplate(),              "alizz"),
        ("Meethaq",            MeethaqTemplate(),            "meethaq"),
        ("BankNizwa",          BankNizwaTemplate(),          "bank-nizwa"),
        ("Dhofar",             DhofarTemplate(),             "bank-dhofar"),
        ("SoharInternational", SoharInternationalTemplate(), "sohar-international")
    ]

    // MARK: Identity & routing metadata

    func testEachTemplateReportsItsBankIdAndRecognisesItsSenders() {
        for bank in banks {
            XCTAssertEqual(bank.template.bankId, bank.bankId)
            // Every sender the template claims must resolve back to it (case-insensitively).
            for sender in bank.template.senderIds {
                XCTAssertTrue(bank.template.recognises(senderId: sender.lowercased()),
                              "\(bank.bankId) should recognise its own sender \(sender)")
            }
        }
    }

    // MARK: Synthetic fixture metadata

    func testDefaultFixturesAreSynthetic() throws {
        for bank in banks {
            let fixtures = try loadBankFixtures(bank.folder)
            XCTAssertEqual(fixtures.bankId, bank.bankId, "\(bank.folder) fixture bankId")
            XCTAssertTrue(fixtures.synthetic,
                          "\(bank.folder) fixtures must be marked synthetic.")
            XCTAssertFalse(fixtures.samples.isEmpty, "\(bank.folder) must ship at least one sample")
        }
    }

    // MARK: Done-when — every fixture parses with the fields its `expect` block declares

    func testAllFixturesParseExpectedFields() throws {
        for bank in banks {
            for sample in try loadBankFixtures(bank.folder).samples {
                try assertFields(sample, parsedBy: bank.template)
            }
        }
    }

    func testTransactionFixturesAreHighConfidence() throws {
        for bank in banks {
            for sample in try loadBankFixtures(bank.folder).samples where sample.type != "balance" {
                let r = try XCTUnwrap(
                    bank.template.extract(rawMessage: sample.raw, senderId: sample.senderId, source: .shortcutsSMS),
                    "\(bank.bankId)/\(sample.name) returned nil"
                )
                XCTAssertTrue(r.hasRequiredFields, "\(bank.bankId)/\(sample.name) should have all required fields")
                XCTAssertEqual(r.overallConfidence.level, .high, "\(bank.bankId)/\(sample.name) should be high confidence")
            }
        }
    }

    func testBalanceFixturesAreLowConfidenceNonTransactions() throws {
        for bank in banks {
            guard let balance = try loadBankFixtures(bank.folder).samples.first(where: { $0.type == "balance" }) else {
                continue // a bank without a balance sample is allowed; nothing to assert here
            }
            let r = try XCTUnwrap(
                bank.template.extract(rawMessage: balance.raw, senderId: balance.senderId, source: .shortcutsSMS)
            )
            XCTAssertFalse(r.hasRequiredFields, "\(bank.bankId) balance notice is not a transaction")
            XCTAssertEqual(r.overallConfidence.level, .low, "\(bank.bankId) balance notice should be low confidence")
            XCTAssertNotNil(r.balance.value, "\(bank.bankId) balance notice should still extract the balance figure")
        }
    }

    // MARK: No false positives — non-financial messages decline

    func testNonFinancialMessagesDecline() {
        for bank in banks {
            XCTAssertNil(
                bank.template.extract(rawMessage: "Your OTP is 123456", senderId: bank.template.senderIds.first,
                                      source: .shortcutsSMS),
                "\(bank.bankId) must decline an OTP message"
            )
        }
    }

    // MARK: All five templates coexist — sender routing picks the right one

    func testSenderRoutingAcrossAllLaunchTemplates() async throws {
        // The full launch set of 6 (Bank Muscat v0.2.3 + the four v0.2.4 banks + Sohar v0.2.5)
        // behind one engine — proves the templates coexist and sender routing stays unambiguous.
        let engine = ParsingEngine(templates: [
            BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(),
            BankNizwaTemplate(), DhofarTemplate(), SoharInternationalTemplate()
        ])
        for bank in banks {
            let debit = try XCTUnwrap(try loadBankFixtures(bank.folder).samples.first { $0.type == "debit" })
            let result = try await engine.parse(rawMessage: debit.raw, senderId: debit.senderId, source: .shortcutsSMS)
            XCTAssertEqual(result?.bankId, bank.bankId,
                           "sender \(debit.senderId ?? "nil") should route to \(bank.bankId)")
            XCTAssertEqual(result?.direction.value, .debit)
        }
    }

    // MARK: Helper

    /// Assert a fixture sample extracts the fields its `expect` block declares.
    /// Only declared (non-nil) expectations are checked — mirrors the Bank Muscat assertion.
    private func assertFields(
        _ sample: BankFixtureFile.Sample,
        parsedBy template: BankTemplate,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let r = try XCTUnwrap(
            template.extract(rawMessage: sample.raw, senderId: sample.senderId, source: .shortcutsSMS),
            "Template returned nil for \(sample.name)", file: file, line: line
        )
        let e = sample.expect
        if let dir = e.direction {
            XCTAssertEqual(r.direction.value?.rawValue, dir, "direction in \(sample.name)", file: file, line: line)
        }
        if let minor = e.amountMinor {
            XCTAssertEqual(r.amount.value?.amountMinor, minor, "amount in \(sample.name)", file: file, line: line)
            XCTAssertEqual(r.amount.value?.currency.code, e.currency, "currency in \(sample.name)", file: file, line: line)
        }
        if let acct = e.accountRef {
            XCTAssertEqual(r.accountRef.value, acct, "accountRef in \(sample.name)", file: file, line: line)
        }
        if let merchant = e.merchant {
            XCTAssertEqual(r.merchant.value, merchant, "merchant in \(sample.name)", file: file, line: line)
        }
        if let bal = e.balanceMinor {
            XCTAssertEqual(r.balance.value?.amountMinor, bal, "balance in \(sample.name)", file: file, line: line)
        }
    }
}

// MARK: - v0.2.7 — Accuracy harness

/// Measures deterministic parsing correctness on the default synthetic fixtures and reports scores
/// by bank and overall.
///
/// **Accuracy definition (v0.0.1-alpha).** A *transaction* message (debit/credit) is **correct**
/// iff — routed by its sender through the engine, the production path — the parse yields the right
/// **amount + direction + account**. Merchant and balance are scored **separately** as secondary
/// metrics and do not affect the core gate. A balance-only notice is not a transaction; it is scored
/// on a separate metric (recognised as a non-transaction with the right balance + account).
///
/// The 85% threshold applies to these fixtures. Field accuracy requires a separate evaluation.
final class ParsingAccuracyHarnessTests: XCTestCase {

    /// The 85% launch gate from PROJECT_DESCRIPTION ("acceptable parsing accuracy target").
    private static let launchGate = 0.85

    /// All six launch banks behind one engine — the production routing path.
    private let templates: [BankTemplate] = [
        BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(),
        BankNizwaTemplate(), DhofarTemplate(), SoharInternationalTemplate()
    ]
    /// (fixture folder, expected bankId) for every launch bank.
    private let corpus: [(folder: String, bankId: String)] = [
        ("BankMuscat", "bank-muscat"), ("Alizz", "alizz"), ("Meethaq", "meethaq"),
        ("BankNizwa", "bank-nizwa"), ("Dhofar", "bank-dhofar"),
        ("SoharInternational", "sohar-international")
    ]

    /// A correct/total tally. An empty tally reads as 1.0 to avoid divide-by-zero in the report.
    private struct Metric {
        private(set) var total = 0
        private(set) var correct = 0
        mutating func record(_ ok: Bool) { total += 1; if ok { correct += 1 } }
        var accuracy: Double { total == 0 ? 1.0 : Double(correct) / Double(total) }
        var summary: String { "\(correct)/\(total) " + String(format: "%5.1f%%", accuracy * 100) }
    }

    private struct BankScore {
        let bankId: String
        var core = Metric()       // amount + direction + account, per transaction message
        var merchant = Metric()   // secondary
        var balance = Metric()    // secondary: balance-only notices handled correctly
    }

    // MARK: Scoring (the v0.0.1 definition)

    /// Core correctness: routed to the right bank, has required fields, and every declared
    /// amount/direction/account expectation matches.
    private func coreCorrect(_ r: ParseResult?, _ e: BankFixtureFile.Expect, bankId: String) -> Bool {
        guard let r, r.bankId == bankId, r.hasRequiredFields else { return false }
        if let dir = e.direction, r.direction.value?.rawValue != dir { return false }
        if let minor = e.amountMinor {
            guard r.amount.value?.amountMinor == minor, r.amount.value?.currency.code == e.currency else { return false }
        }
        if let acct = e.accountRef, r.accountRef.value != acct { return false }
        return true
    }

    /// A balance notice is handled correctly when it is recognised as a *non*-transaction with the
    /// right balance + account.
    private func balanceCorrect(_ r: ParseResult?, _ e: BankFixtureFile.Expect) -> Bool {
        guard let r, !r.hasRequiredFields else { return false }
        if let bal = e.balanceMinor, r.balance.value?.amountMinor != bal { return false }
        if let acct = e.accountRef, r.accountRef.value != acct { return false }
        return true
    }

    // MARK: Done-when — prints a per-bank and overall accuracy number, and enforces the gate

    func testAccuracyReportMeetsLaunchGate() throws {
        let engine = ParsingEngine(templates: templates)
        var scores: [BankScore] = []

        for bank in corpus {
            var score = BankScore(bankId: bank.bankId)
            for s in try loadBankFixtures(bank.folder).samples {
                let r = engine.parseDeterministically(rawMessage: s.raw, senderId: s.senderId, source: .shortcutsSMS)
                if s.type == "balance" {
                    score.balance.record(balanceCorrect(r, s.expect))
                } else {
                    score.core.record(coreCorrect(r, s.expect, bankId: bank.bankId))
                    if let m = s.expect.merchant { score.merchant.record(r?.merchant.value == m) }
                }
            }
            XCTAssertGreaterThan(score.core.total, 0, "\(bank.bankId) must contribute transaction samples")
            scores.append(score)
        }

        let totalCorrect = scores.reduce(0) { $0 + $1.core.correct }
        let totalCount   = scores.reduce(0) { $0 + $1.core.total }
        let overall = totalCount == 0 ? 0.0 : Double(totalCorrect) / Double(totalCount)

        print(report(scores, overall: overall, correct: totalCorrect, total: totalCount))

        XCTAssertGreaterThanOrEqual(
            overall, Self.launchGate,
            "Overall core parsing accuracy \(pct(overall)) is below the \(pct(Self.launchGate)) launch gate"
        )
    }

    // MARK: Report formatting

    private func pct(_ x: Double) -> String { String(format: "%.1f%%", x * 100) }

    private func pad(_ s: String, _ width: Int) -> String {
        s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
    }

    private func report(_ scores: [BankScore], overall: Double, correct: Int, total: Int) -> String {
        var out = "\n=== Parsing accuracy (v0.2.7 harness) — SYNTHETIC corpus ===\n"
        out += "Definition (v0.0.1): a transaction is correct iff amount + direction + account all parse correctly.\n"
        out += "Merchant and balance are secondary metrics (not part of the gate).\n\n"
        out += pad("Bank", 22) + pad("Core(txn)", 16) + pad("Merchant", 16) + "Balance\n"
        for sc in scores {
            out += pad(sc.bankId, 22) + pad(sc.core.summary, 16) + pad(sc.merchant.summary, 16) + sc.balance.summary + "\n"
        }
        out += "\nOVERALL core: \(correct)/\(total) \(pct(overall))  (launch gate \(pct(Self.launchGate)))\n"
        return out
    }
}
