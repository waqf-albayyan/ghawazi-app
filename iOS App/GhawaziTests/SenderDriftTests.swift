// v0.12.2-alpha — Template drift handling.
// Done-when: observed real-world format drift is captured and handled. Covers the drift-tolerant
// sender matching (separator/case/whitespace, without over-matching), the known-sender check that
// distinguishes drift from non-bank messages, and the telemetry drift counter that captures it.
import XCTest
@testable import Ghawazi

final class SenderDriftTests: XCTestCase {

    private struct StubTemplate: BankTemplate {
        let bankId: String
        let displayName: String
        let senderIds: [String]
        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? { nil }
    }

    // MARK: - Normalized key

    func testNormalizedKeyStripsSeparatorsAndUppercases() {
        XCTAssertEqual(BankTemplateSender.normalizedKey("Bank-Muscat OM!"), "BANKMUSCATOM")
        XCTAssertEqual(BankTemplateSender.normalizedKey("bank muscat"), "BANKMUSCAT")
        XCTAssertEqual(BankTemplateSender.normalizedKey("   "), "")
        XCTAssertEqual(BankTemplateSender.normalizedKey("---"), "")
    }

    // MARK: - recognises is drift-tolerant but not fuzzy

    func testRecognisesSeparatorWhitespaceAndCaseDrift() {
        let t = StubTemplate(bankId: "bank-muscat", displayName: "Bank Muscat", senderIds: ["BankMuscat"])
        XCTAssertTrue(t.recognises(senderId: "BankMuscat"))
        XCTAssertTrue(t.recognises(senderId: "Bank Muscat"))
        XCTAssertTrue(t.recognises(senderId: "bank-muscat"))
        XCTAssertTrue(t.recognises(senderId: "BANK_MUSCAT"))
        XCTAssertTrue(t.recognises(senderId: "  bankmuscat  "))
    }

    func testRecognisesDoesNotOverMatch() {
        let t = StubTemplate(bankId: "bank-muscat", displayName: "Bank Muscat", senderIds: ["BankMuscat"])
        XCTAssertFalse(t.recognises(senderId: "Bank"))         // substring is not a full match
        XCTAssertFalse(t.recognises(senderId: "Muscat"))
        XCTAssertFalse(t.recognises(senderId: "BankMuscatOM")) // extra suffix → different sender
        XCTAssertFalse(t.recognises(senderId: ""))
        XCTAssertFalse(t.recognises(senderId: "---"))          // separators-only → empty key → no match
    }

    func testLaunchTemplateAcceptsDriftedSender() {
        // Real launch template, not a stub.
        XCTAssertTrue(BankMuscatTemplate().recognises(senderId: "bank muscat"))
        XCTAssertTrue(BankMuscatTemplate().recognises(senderId: "BANK-MUSCAT"))
    }

    // MARK: - Resolver routing + known-sender (drift vs non-bank)

    func testResolverRoutesDriftedSenders() {
        let resolver = SenderResolver(templates: [
            StubTemplate(bankId: "bank-muscat", displayName: "Bank Muscat", senderIds: ["BankMuscat"]),
            StubTemplate(bankId: "alizz", displayName: "Alizz", senderIds: ["Alizz"]),
        ])
        XCTAssertEqual(resolver.resolve(senderId: "bank muscat")?.bankId, "bank-muscat")
        XCTAssertEqual(resolver.resolve(senderId: "ALIZZ")?.bankId, "alizz")
    }

    func testIsKnownSenderDistinguishesDriftFromNonBank() {
        let resolver = SenderResolver(templates: [
            StubTemplate(bankId: "bank-muscat", displayName: "Bank Muscat", senderIds: ["BankMuscat"]),
        ])
        XCTAssertTrue(resolver.isKnownSender("BANK-MUSCAT"))   // known bank → an unparse here is drift
        XCTAssertFalse(resolver.isKnownSender("HSBC"))          // not our bank → just unrecognized
        XCTAssertFalse(resolver.isKnownSender(nil))
    }

    // MARK: - Telemetry captures drift (counts only)

    func testTelemetryCapturesDriftWithoutDoubleCountingMessages() {
        let suite = "drift-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let telemetry = Telemetry(defaults: defaults)
        telemetry.setEnabled(true)
        telemetry.recordParse(recognized: true)        // a clean parse
        telemetry.record(ingestion: .unrecognized)     // a message we couldn't parse…
        telemetry.recordKnownSenderUnparsed()          // …and it was from a known bank → drift

        let s = telemetry.snapshot()
        XCTAssertEqual(s.knownSenderUnparsed, 1)
        XCTAssertEqual(s.totalMessages, 2, "drift is a subset signal, not an extra message")
        XCTAssertEqual(s.metrics.driftRate!, 0.5, accuracy: 0.0001)  // 1 drift of 2 messages
    }
}
