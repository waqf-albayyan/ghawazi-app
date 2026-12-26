// v0.7.10 — pure mapping from the on-device model's string fields to a typed AIExtraction, plus the
// custom-template date-format learning (v0.7.9 extension). The model call itself is non-deterministic
// and not unit-tested; this pins the deterministic bridge that turns its output into a transaction.
import XCTest
@testable import Ghawazi

final class AIExtractionMappingTests: XCTestCase {

    func testParsesAmountDirectionDateMerchant() {
        let e = AIExtraction.fromModel(amount: "OMR 12.500", direction: "debit", date: "25/05/2026 14:30", merchant: "LULU")
        XCTAssertEqual(e?.amount?.amountMinor, 12_500)
        XCTAssertEqual(e?.direction, .debit)
        XCTAssertNotNil(e?.date)
        XCTAssertEqual(e?.merchant, "LULU")
        XCTAssertTrue(e?.hasRequiredFields == true)
        XCTAssertEqual(e?.confidence.level, .medium, "default AI confidence is medium (capped, inspectable)")
    }

    func testHandlesIsoDateAndCreditWord() {
        let e = AIExtraction.fromModel(amount: "0.095", direction: "Credit", date: "2026-04-21 01:20:04")
        XCTAssertEqual(e?.amount?.amountMinor, 95)
        XCTAssertEqual(e?.direction, .credit)
        XCTAssertNotNil(e?.date)
    }

    func testFoldsArabicDigitsAndKeywordsAndYyyymmdd() {
        let e = AIExtraction.fromModel(amount: "٤.٢٧٣", direction: "خصم", date: "20240519")
        XCTAssertEqual(e?.amount?.amountMinor, 4_273, "Arabic-Indic digits fold to ASCII")
        XCTAssertEqual(e?.direction, .debit, "Arabic debit keyword classified")
        XCTAssertNotNil(e?.date, "yyyyMMdd date parsed")
    }

    func testReturnsNilWhenRequiredFieldsAreGarbage() {
        XCTAssertNil(AIExtraction.fromModel(amount: "n/a", direction: "?", date: "soon"))
        XCTAssertNil(AIExtraction.fromModel(amount: "12.500", direction: "debit", date: "no date here"))
    }

    func testEmptyMerchantBecomesNil() {
        let e = AIExtraction.fromModel(amount: "1.000", direction: "debit", date: "01/01/2026", merchant: "  ")
        XCTAssertNil(e?.merchant)
    }

    // MARK: - Review-fix regressions

    func testRejectsZeroOrPlaceholderAmount() {
        XCTAssertNil(AIExtraction.fromModel(amount: "OMR 0.000", direction: "debit", date: "01/01/2026"),
                     "a zero/placeholder amount degrades to unreadable, not an OMR 0.000 transaction")
    }

    func testDoesNotFabricateAmountFromADateOrTimeField() {
        XCTAssertNil(AIExtraction.firstMoney(in: "25/05/2026"), "a date misrouted into the amount slot is not an amount")
        XCTAssertNil(AIExtraction.firstMoney(in: "14:30:05"), "a time is not an amount")
    }

    func testFlexibleDateExtractsFromSurroundingText() {
        XCTAssertNotNil(AIExtraction.flexibleDate("on 16 JUN 2026"), "a date with surrounding words still parses")
        XCTAssertNotNil(AIExtraction.flexibleDate("بتاريخ 20240519"))
    }

    /// An unavailable on-device client must short-circuit before any model call (fast, deterministic).
    /// The available path is intentionally not exercised here — it would invoke the real on-device
    /// model, which is non-deterministic and slow; the mapping it depends on is covered above.
    func testUnavailableOnDeviceClientNeverCallsModel() async {
        let off = await OnDeviceAIClient(availability: .unavailable(.requiresPremium))
            .extractTransaction(rawMessage: "weird unparseable", senderId: nil)
        XCTAssertNil(off)
    }

    func testUnavailableOnDeviceClientKnownAwareOverloadAlsoNeverCallsModel() async {
        let off = await OnDeviceAIClient(availability: .unavailable(.requiresPremium)).extractTransaction(
            rawMessage: "weird unparseable", senderId: nil,
            known: AIContract.AIKnownFields(amount: "5.000"), missing: [.merchant]
        )
        XCTAssertNil(off)
    }

    // MARK: - AI-1: the known-aware `fromModel` bridge — `known` always wins over the reply

    func testKnownAwareFromModelPrefersKnownOverReply() {
        // The reply (what the model returned for fields it was actually asked about) disagrees with
        // `known` on amount/direction — `known` must win on every field it carries.
        let known = AIContract.AIKnownFields(amount: "5.000", currency: "OMR", direction: "debit", date: "25/05/2026")
        let e = AIExtraction.fromModel(
            known: known,
            replyAmount: "999.000", replyDirection: "credit", replyDate: "01/01/2020", replyMerchant: "LULU"
        )
        XCTAssertEqual(e?.amount?.amountMinor, 5_000, "known amount wins over the reply's amount")
        XCTAssertEqual(e?.direction, .debit, "known direction wins over the reply's direction")
        XCTAssertEqual(e?.merchant, "LULU", "merchant was NOT known, so the reply's value is used")
    }

    func testKnownAwareFromModelFillsGapsFromTheReply() {
        // Only amount/direction/date are known (the common case: the deterministic parse got the
        // required trio but not the merchant) — merchant comes from the reply.
        let known = AIContract.AIKnownFields(amount: "5.000", direction: "debit", date: "25/05/2026")
        let e = AIExtraction.fromModel(
            known: known, replyAmount: "", replyDirection: "", replyDate: "", replyMerchant: "LULU"
        )
        XCTAssertEqual(e?.amount?.amountMinor, 5_000)
        XCTAssertEqual(e?.direction, .debit)
        XCTAssertEqual(e?.merchant, "LULU")
        XCTAssertTrue(e?.hasRequiredFields == true)
    }

    func testKnownAwareFromModelFullyKnownNeedsNoReplyContribution() {
        // Everything required is known; the reply is empty/garbage (as if the model was asked for
        // nothing, or the call was skipped entirely) — the extraction still builds successfully from
        // `known` alone.
        let known = AIContract.AIKnownFields(amount: "5.000", currency: "OMR", direction: "debit", date: "25/05/2026")
        let e = AIExtraction.fromModel(
            known: known, replyAmount: "", replyDirection: "", replyDate: "", replyMerchant: ""
        )
        XCTAssertTrue(e?.hasRequiredFields == true)
        XCTAssertNil(e?.merchant, "merchant was neither known nor answered")
    }

    func testKnownAwareFromModelWithEmptyKnownBehavesLikeThePlainBridge() {
        let e = AIExtraction.fromModel(
            known: .none,
            replyAmount: "OMR 12.500", replyDirection: "debit", replyDate: "25/05/2026 14:30", replyMerchant: "LULU"
        )
        XCTAssertEqual(e?.amount?.amountMinor, 12_500)
        XCTAssertEqual(e?.direction, .debit)
        XCTAssertEqual(e?.merchant, "LULU")
    }

    func testKnownAwareFromModelReturnsNilWhenNeitherKnownNorReplyResolveARequiredField() {
        let known = AIContract.AIKnownFields(merchant: "LULU")   // amount/direction/date still unresolved
        let e = AIExtraction.fromModel(
            known: known, replyAmount: "", replyDirection: "", replyDate: "", replyMerchant: ""
        )
        XCTAssertNil(e, "a merchant alone is not a transaction")
    }
}

final class CustomTemplateDateLearningTests: XCTestCase {

    /// Learns the Bank Muscat Arabic `yyyyMMdd` date format (which the heuristic's slash-date can't read)
    /// and re-extracts it on a fresh message of the same shape.
    func testLearnsYyyymmddDateFormat() throws {
        let raw = "تم خصم 4.273 OMR من حسابك بتاريخ 20240519. رصيدك الحالي هو 58.942 OMR"
        let t = try XCTUnwrap(CustomTemplate.learned(
            name: "BM Arabic", senderId: "bank muscat", rawMessage: raw,
            confirmed: .init(amountText: "4.273", direction: .debit, balanceText: "58.942")))
        XCTAssertEqual(t.dateFormats, ["yyyyMMdd"], "the learner detected the date format")

        let other = "تم خصم 5.250 OMR من حسابك بتاريخ 20260415. رصيدك الحالي هو 9.000 OMR"
        let r = try XCTUnwrap(t.extract(rawMessage: other, senderId: "bank muscat", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 5_250)
        XCTAssertTrue(r.hasRequiredFields, "the learned yyyyMMdd date parsed on a fresh message")
    }

    func testLearnsMonthNameDateFormat() throws {
        let raw = "Card of a/c 9187 used for OMR 6.432 at RAINLANTERN BOOKS on 21 Aug 2024 17:42. Avl Bal OMR 83.519"
        let t = try XCTUnwrap(CustomTemplate.learned(
            name: "card", senderId: nil, rawMessage: raw,
            confirmed: .init(amountText: "6.432", direction: .debit)))
        XCTAssertEqual(t.dateFormats?.first, "d MMM yyyy H:mm")
        let r = try XCTUnwrap(t.extract(rawMessage: raw, senderId: nil, source: .shortcutsSMS))
        XCTAssertTrue(r.hasRequiredFields)
    }
}
