// Regression cover for AlizzTemplate's two attribution/date defects: claiming generic English purchase
// alerts under sender-less routing, and losing a date that printed without a clock time.
import XCTest
@testable import Ghawazi

final class AlizzAttributionTests: XCTestCase {

    private let template = AlizzTemplate()

    /// Generic English bank phrasing carrying no Alizz marker — no `card ending`, no `Available balance`,
    /// no Alizz lead-in. Exactly the shape a pasted/forwarded message from an untemplated bank has.
    private let genericPurchase = "Purchase of OMR 3.250 at MEGA MART on 16/06/2026"

    /// 16/06/2026 00:00 in the Asia/Muscat reporting zone (UTC+4) — the instant a time-less date resolves to.
    private var june16Muscat: Date {
        var components = DateComponents()
        components.year = 2026; components.month = 6; components.day = 16
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat")!
        return calendar.date(from: components)!
    }

    // MARK: - Honest attribution

    func testDeclinesGenericPurchaseAlertFromAnUnknownSender() {
        XCTAssertNil(
            template.extract(rawMessage: genericPurchase, senderId: nil, source: .manual),
            "a message with no Alizz marker must not be claimed (and stamped) as Alizz"
        )
        XCTAssertNil(
            template.extract(rawMessage: genericPurchase, senderId: "SomeOtherBank", source: .shortcutsSMS),
            "an unrecognised sender is no licence to claim generic phrasing either"
        )
    }

    /// A known sender stays authoritative — that is the engine's routing policy, and the drift tolerance
    /// a real bank's wording changes depend on. The guard must not narrow it.
    func testKnownAlizzSenderStillClaimsTheSameMessage() throws {
        for sender in template.senderIds {
            let result = try XCTUnwrap(
                template.extract(rawMessage: genericPurchase, senderId: sender, source: .shortcutsSMS),
                "sender \(sender) is Alizz's own — the template must still parse for it"
            )
            XCTAssertEqual(result.bankId, "alizz")
            XCTAssertEqual(result.amount.value?.amountMinor, 3_250)
            XCTAssertEqual(result.direction.value, .debit)
        }
    }

    /// The guard keys on Alizz's own layout, not on the sender alone: a sender-less message that *does*
    /// carry a marker is still claimed, so a forward that dropped the sender id keeps working.
    func testSenderLessMessageCarryingAnAlizzMarkerIsStillClaimed() throws {
        let withMarker = "Purchase of OMR 12.750 on card ending 5678 at AMAZON.AE on 18-06-2026 14:30. Available balance OMR 845.200"
        let result = try XCTUnwrap(template.extract(rawMessage: withMarker, senderId: nil, source: .manual))
        XCTAssertEqual(result.amount.value?.amountMinor, 12_750)
        XCTAssertEqual(result.accountRef.value, "5678")
        XCTAssertEqual(result.balance.value?.amountMinor, 845_200)
    }

    // MARK: - ACC-03: a date printed without a time is still a date

    func testParsesADatePrintedWithoutATime() throws {
        // Known sender, so the attribution guard is not what is under test here.
        let result = try XCTUnwrap(
            template.extract(rawMessage: genericPurchase, senderId: "Alizz", source: .shortcutsSMS)
        )
        XCTAssertEqual(result.date.value, june16Muscat,
                       "a time-less date must resolve to midnight Muscat, not be dropped")
        XCTAssertTrue(result.hasRequiredFields, "amount + direction + date are all present")
    }

    func testTimeBearingDatesAreUnchanged() throws {
        let dated = "Alizz: Purchase of OMR 12.750 on card ending 5678 at AMAZON.AE on 18-06-2026 14:30. Available balance OMR 845.200"
        let result = try XCTUnwrap(template.extract(rawMessage: dated, senderId: "Alizz", source: .shortcutsSMS))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: try XCTUnwrap(result.date.value))
        XCTAssertEqual(parts.day, 18)
        XCTAssertEqual(parts.month, 6)
        XCTAssertEqual(parts.year, 2026)
        XCTAssertEqual(parts.hour, 14, "the message's own time still wins over the time-less fallback")
        XCTAssertEqual(parts.minute, 30)
    }

    // MARK: - End to end: the tiers Alizz used to short-circuit now get their turn

    /// The user-visible consequence of the mis-claim: a precise template match short-circuits the generic
    /// and heuristic tiers, so the date those tiers *would* have read was lost and the transaction was
    /// stored at the receipt time under a bank that never sent it.
    func testSenderLessGenericAlertNowFallsThroughToTheGenericTierWithItsDate() async throws {
        let engine = ParsingEngine(
            templates: IngestionComposition.launchTemplates,
            heuristicParser: HeuristicParser(),
            genericTemplate: GenericBankTemplate()
        )
        let parsed = try await engine.parse(rawMessage: genericPurchase, senderId: nil, source: .manual)
        let result = try XCTUnwrap(parsed)
        XCTAssertNil(result.bankId, "no template legitimately owns this message, so it is attributed to none")
        XCTAssertEqual(result.amount.value?.amountMinor, 3_250)
        XCTAssertEqual(result.direction.value, .debit)
        XCTAssertEqual(result.date.value, june16Muscat, "the date the message states is recovered, not invented")
        XCTAssertEqual(result.merchant.value, "MEGA MART")
    }

    /// And the preview agrees with it — the surface the mis-claim showed an "assumed" date on.
    func testGuidedPreviewShowsTheMessagesOwnDate() {
        guard case .parsed(let fields) = GuidedFirstParse.parse(genericPurchase,
                                                                locale: Locale(identifier: "en_US_POSIX")) else {
            return XCTFail("a generic purchase alert previews as parsed")
        }
        let label = NSLocalizedString("onboarding.firstParse.field.date", comment: "")
        let date = fields.first { $0.label == label }?.value
        XCTAssertEqual(date?.contains("("), false, "a real parsed date carries no 'assumed' marker")
        XCTAssertEqual(date?.contains("2026"), true)
    }
}
