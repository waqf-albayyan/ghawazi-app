// Tests for the forward-path hardening helpers added to ForwardMessageIntent.swift:
//   NF-019  ForwardChrome           — strip forwarding chrome before parsing
//   NF-030  SenderAllowlistGuard     — drop unknown-sender + no-money-anchor junk early
//   NF-029  UnknownSenderTelemetry   — counts-only, opt-in, hashed unknown-sender tally
// These are pure/deterministic, so they are unit-tested directly (no headless AppIntent run needed).
import XCTest
@testable import Ghawazi

final class ForwardIntakeHardeningTests: XCTestCase {

    // MARK: - NF-019: forwarded-message de-chrome

    func testStripIsNoOpOnDirectlyReceivedMessage() {
        let direct = "Your a/c XXX1234 debited OMR 25.500 at LULU on 12/06"
        XCTAssertEqual(ForwardChrome.strip(direct), direct,
                       "a non-forwarded message must be unchanged (idempotent convergence)")
    }

    func testStripRemovesFwdPrefix() {
        XCTAssertEqual(
            ForwardChrome.strip("Fwd: Your a/c debited OMR 25.500"),
            "Your a/c debited OMR 25.500"
        )
    }

    func testStripRemovesSignatureAndQuoteMarkers() {
        let raw = "> Your a/c debited OMR 25.500 at LULU\nSent from my iPhone"
        XCTAssertEqual(ForwardChrome.strip(raw), "Your a/c debited OMR 25.500 at LULU")
    }

    func testStripKeepsLabelledLinesWithColons() {
        // A real bank line that merely contains a colon must survive — only recognized header
        // prefixes (From:/Sent:/…) are dropped, never an "Amount:" content line.
        let raw = "From: BankMuscat\nSubject: Alert\nAmount: OMR 25.500 debited"
        XCTAssertEqual(ForwardChrome.strip(raw), "Amount: OMR 25.500 debited")
    }

    func testStripKeepsOnlyBodyAfterForwardedDelimiter() {
        let raw = "----- Forwarded message -----\nYour a/c debited OMR 25.500"
        XCTAssertEqual(ForwardChrome.strip(raw), "Your a/c debited OMR 25.500")
    }

    func testStripDoesNotEatGenuineDashesInsideContent() {
        // A line of dashes is a separator and dropped; a content line with an inline dash is kept.
        let raw = "Card ending-1234 debited OMR 25.500"
        XCTAssertEqual(ForwardChrome.strip(raw), "Card ending-1234 debited OMR 25.500")
    }

    // MARK: - NF-030: sender-allowlist guard

    private var resolver: SenderResolver { IngestionComposition.senderResolver }

    func testGuardDropsUnknownSenderWithNoMoneyAnchor() {
        XCTAssertTrue(SenderAllowlistGuard.shouldShortCircuit(
            sender: "MARKETING", body: "Your verification code is 123456", resolver: resolver))
    }

    func testGuardKeepsUnknownSenderThatHasMoneyAnchor() {
        // A brand-new-but-valid bank we have no template for yet still flows to the engine.
        XCTAssertFalse(SenderAllowlistGuard.shouldShortCircuit(
            sender: "NEWBANK", body: "OMR 25.500 debited from your account", resolver: resolver))
    }

    func testGuardNeverBlocksKnownSender() {
        XCTAssertFalse(SenderAllowlistGuard.shouldShortCircuit(
            sender: "BankMuscat", body: "anything at all", resolver: resolver))
    }

    func testGuardNeverBlocksWhenNoSenderGiven() {
        // No sender → let the content-matching engine try (unchanged behaviour).
        XCTAssertFalse(SenderAllowlistGuard.shouldShortCircuit(
            sender: nil, body: "no anchor here", resolver: resolver))
        XCTAssertFalse(SenderAllowlistGuard.shouldShortCircuit(
            sender: "   ", body: "no anchor here", resolver: resolver))
    }

    func testMoneyAnchorDetectsArabicCurrency() {
        XCTAssertTrue(SenderAllowlistGuard.hasMoneyAnchor("تم خصم 25.500 ر.ع من حسابك"))
        XCTAssertFalse(SenderAllowlistGuard.hasMoneyAnchor("رمز التحقق هو 1234"))
    }

    // MARK: - NF-029: unknown-sender telemetry (counts-only, opt-in, hashed)

    private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "test.\(UUID().uuidString)")! }

    func testUnknownSenderTelemetryIsNoOpWhenDisabled() {
        let defaults = freshDefaults()
        let telemetry = Telemetry(defaults: defaults)   // disabled by default
        UnknownSenderTelemetry.record(sender: "HSBC", telemetry: telemetry, defaults: defaults)
        XCTAssertTrue(UnknownSenderTelemetry.snapshot(defaults: defaults).isEmpty,
                      "nothing recorded until the user opts into telemetry")
    }

    func testUnknownSenderTelemetryRecordsHashedBucketWhenEnabled() {
        let defaults = freshDefaults()
        let telemetry = Telemetry(defaults: defaults)
        telemetry.setEnabled(true)

        UnknownSenderTelemetry.record(sender: "HSBC", telemetry: telemetry, defaults: defaults)
        UnknownSenderTelemetry.record(sender: "hsbc", telemetry: telemetry, defaults: defaults)  // normalized → same bucket

        let snap = UnknownSenderTelemetry.snapshot(defaults: defaults)
        XCTAssertEqual(snap.count, 1, "case-insensitive normalization collapses to one bucket")
        XCTAssertEqual(snap.values.first, 2)
        // The raw sender is never stored — the only key is a hashed bucket, never "HSBC".
        XCTAssertNil(snap["HSBC"])
        XCTAssertFalse(snap.keys.contains { $0.lowercased().contains("hsbc") })
    }

    func testUnknownSenderTelemetryIgnoresEmptySender() {
        let defaults = freshDefaults()
        let telemetry = Telemetry(defaults: defaults)
        telemetry.setEnabled(true)
        UnknownSenderTelemetry.record(sender: "  ", telemetry: telemetry, defaults: defaults)
        UnknownSenderTelemetry.record(sender: nil, telemetry: telemetry, defaults: defaults)
        XCTAssertTrue(UnknownSenderTelemetry.snapshot(defaults: defaults).isEmpty)
    }
}
