// v0.13.6 — deterministic parsing accuracy wins (normalization + template scoring is in LearningPipelineTests).
import XCTest
@testable import Ghawazi

final class ParsingAccuracyTests: XCTestCase {

    // MARK: - Tatweel/kashida folding (Arabic robustness)

    func testNormalizeDropsTatweel() {
        // The Arabic elongation char ـ (U+0640) is cosmetic; normalize must remove it so an elongated
        // keyword matches its plain form.
        XCTAssertEqual(TemplateRegex.normalize("خصــم"), "خصم")
        XCTAssertEqual(TemplateRegex.normalize("سحــــب"), "سحب")
    }

    func testHeuristicDirectionMatchesElongatedArabicKeyword() {
        // "خصــم" (debit, elongated) must still classify as debit after normalization.
        let normalized = TemplateRegex.normalize("تم خصــم مبلغ 5.000 ر.ع")
        XCTAssertEqual(HeuristicParser.direction(in: normalized), .debit)
    }

    func testTatweelDoesNotCorruptDigitsOrAmounts() {
        // Folding tatweel must not disturb numbers next to Arabic text.
        let normalized = TemplateRegex.normalize("سحــب ٥.٠٠٠")   // Arabic-Indic 5.000
        XCTAssertTrue(normalized.contains("5.000"))
        XCTAssertEqual(HeuristicParser.decimalNumbers(in: normalized).first, "5.000")
    }

    // MARK: - Diacritic / letter-variant folding for keyword matching

    func testFoldArabicForMatchRemovesHarakatAndUnifiesVariants() {
        XCTAssertEqual(TemplateRegex.foldArabicForMatch("خَصْم"), "خصم")     // harakāt removed
        XCTAssertEqual(TemplateRegex.foldArabicForMatch("إيداع"), "ايداع")   // إ → ا
        XCTAssertEqual(TemplateRegex.foldArabicForMatch("DEBITED"), "debited")
    }

    func testHeuristicDirectionMatchesVocalisedArabicKeyword() {
        let normalized = TemplateRegex.normalize("تم خَصْم مبلغ 5.000 ر.ع")   // vocalised خصم
        XCTAssertEqual(HeuristicParser.direction(in: normalized), .debit)
    }

    // MARK: - OTP / promo rejector (false-positive control)

    func testClassifierFlagsOtpAndPromo() {
        XCTAssertTrue(MessageClassifier.isLikelyNonTransaction("Your OTP is 123456. Do not share."))
        XCTAssertTrue(MessageClassifier.isLikelyNonTransaction("رمز التحقق هو 4321"))
        XCTAssertTrue(MessageClassifier.isLikelyNonTransaction("مبروك! اربح حتى 5.000 ر.ع عند الشراء"))
    }

    func testClassifierDoesNotFlagRealDebitsEvenWithKhasm() {
        // خصم means both "discount" and "deduction"; a real debit using it must NOT be suppressed.
        XCTAssertFalse(MessageClassifier.isLikelyNonTransaction("تم خصم 5.000 ر.ع من حسابك 01/01/2026"))
        XCTAssertFalse(MessageClassifier.isLikelyNonTransaction("Your card was debited OMR 5.000 at LULU"))
    }

    func testEngineSuppressesPromoTheHeuristicWouldOtherwiseParse() async throws {
        // This promo carries a debit keyword (سحب), a decimal, and a date — the heuristic WOULD parse it,
        // so the classifier guard is what keeps it from becoming a fake transaction.
        let engine = ParsingEngine(templates: [], heuristicParser: HeuristicParser())
        let promo = "تهانينا! اربح حتى 5.000 ر.ع. سحب من الفرع 01/01/2026 12:00"
        let result = try await engine.parse(rawMessage: promo, senderId: nil, source: .shortcutsSMS)
        XCTAssertNil(result)
    }

    func testEngineStillParsesARealHeuristicMessage() async throws {
        let engine = ParsingEngine(templates: [], heuristicParser: HeuristicParser())
        let real = "تم سحب 5.000 ر.ع من حسابك 01/01/2026 12:00"
        let result = try await engine.parse(rawMessage: real, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.direction.value, .debit)
        XCTAssertEqual(result?.amount.value?.amountMinor, 5_000)
    }

    func testEnginePreciseTemplateIsNeverGatedByClassifier() async throws {
        // A precise template match wins before the classifier is ever consulted, even for OTP text.
        let stubResult = ParseResult(
            rawMessage: "raw", importSource: .shortcutsSMS,
            amount: ParsedField(value: Money(amountMinor: 1_000, currency: .omr), confidence: .high),
            direction: ParsedField(value: .debit, confidence: .high),
            date: ParsedField(value: Date(timeIntervalSince1970: 1_700_000_000), confidence: .high)
        )
        let engine = ParsingEngine(templates: [StubMatchTemplate(result: stubResult)])
        let otp = "Your OTP is 1234. Do not share."
        let result = try await engine.parse(rawMessage: otp, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.amount.value?.amountMinor, 1_000)   // precise match, not suppressed
    }

    private struct StubMatchTemplate: BankTemplate {
        let bankId = "stub"
        let displayName = "Stub"
        let senderIds: [String] = ["STUB"]
        let result: ParseResult?
        func extract(rawMessage: String, senderId: String?, source: ImportSource) -> ParseResult? { result }
    }

    // MARK: - Per-message currency detection (multi-currency correctness)

    func testHeuristicDetectsCurrency() {
        XCTAssertEqual(HeuristicParser.currency(in: "USD 12.50 debited").code, "USD")
        XCTAssertEqual(HeuristicParser.currency(in: "AED 50.00 spent").code, "AED")
        XCTAssertEqual(HeuristicParser.currency(in: "$12.50 charged").code, "USD")
        XCTAssertEqual(HeuristicParser.currency(in: "خصم 5.000 ر.ع").code, "OMR")        // default
        XCTAssertEqual(HeuristicParser.currency(in: "Payment to SARAH 5.000").code, "OMR") // SARAH ≠ SAR
    }

    func testHeuristicParsesForeignCurrencyWithCorrectScale() {
        let result = HeuristicParser().parse(
            rawMessage: "Card debited USD 12.50 at AMAZON on 01/01/2026 10:00", senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.amount.value?.currency.code, "USD")
        XCTAssertEqual(result?.amount.value?.amountMinor, 1_250)   // 12.50 USD = 1250 cents, NOT 12500 baisa
    }

    // MARK: - AM/PM time

    func testHeuristicParsesAmPmTime() throws {
        let date = try XCTUnwrap(HeuristicParser.date(in: TemplateRegex.normalize("on 01/01/2026 3:30 PM")))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Muscat")
        formatter.dateFormat = "HH:mm"
        XCTAssertEqual(formatter.string(from: date), "15:30")   // 3:30 PM → 15:30
    }

    // MARK: - Labeled balance beats positional last-decimal

    func testHeuristicPrefersLabeledBalanceOverTrailingNumber() {
        // "Bal 100.000" is the real balance, but "9999.000" is the LAST decimal — the label must win.
        let raw = "Debited 5.000 OMR. Bal 100.000. Ref 9999.000 on 01/01/2026 10:00"
        let result = HeuristicParser().parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(result?.amount.value?.amountMinor, 5_000)
        XCTAssertEqual(result?.balance.value?.amountMinor, 100_000)   // labeled, not the trailing 9999.000
    }

    func testBalanceLabelDoesNotMatchInsideWords() {
        // "global" contains "bal" — the word boundary must stop it being read as a balance label.
        XCTAssertNil(HeuristicParser.balance(in: TemplateRegex.normalize("global offer 9.000"),
                                             decimals: ["9.000"], currency: .omr))
    }
}
