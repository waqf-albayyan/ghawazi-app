// v0.13.8 — GenericBankTemplate: the anchored, bank-agnostic, medium-capped tier between the precise
// bank templates and the positional heuristic.
import XCTest
@testable import Ghawazi

final class GenericBankTemplateTests: XCTestCase {

    private let generic = GenericBankTemplate()

    /// (i) Every content-only match is capped at medium — **never high** (so it is always reviewable).
    /// Overall may be low when the message is dateless (date absent), but no field is ever high.
    func testNeverHighConfidence() {
        let messages = [
            "OMR 12.500 debited from your account 1234 on 19/06/2026 11:00. Available Balance OMR 88.000",
            "USD 29.46 was debited from card 8539 on 19/11/2024 15:51. Balance OMR 90.623",
            "تم خصم 9.408 ر.ع من حسابك. الرصيد 57.342 ر.ع"
        ]
        for m in messages {
            let r = generic.parse(rawMessage: m, senderId: nil, source: .shortcutsSMS, bankId: nil)
            let result = try? XCTUnwrap(r)
            XCTAssertNotEqual(result?.overallConfidence.level, .high, "‘\(m)’ must never be high")
            XCTAssertEqual(result?.amount.confidence.level, .medium, "amount capped at medium")
            XCTAssertEqual(result?.direction.confidence.level, .medium, "direction capped at medium")
        }
    }

    /// (ii) It does not fabricate a transaction from an OTP / promo (no direction verb, or no anchored
    /// amount) — the false-positive guard.
    func testDoesNotFireOnNonTransactions() {
        XCTAssertNil(generic.parse(rawMessage: "Your OTP is 123456. Do not share it.", senderId: nil, source: .shortcutsSMS, bankId: nil))
        XCTAssertNil(generic.parse(rawMessage: "مبروك! اربح حتى 5.000 ر.ع الآن", senderId: nil, source: .shortcutsSMS, bankId: nil))
        XCTAssertNil(generic.parse(rawMessage: "Welcome to the bank app.", senderId: nil, source: .shortcutsSMS, bankId: nil))
    }

    /// A declined attempt is suppressed (money did not move).
    func testDeclineSuppressed() {
        XCTAssertNil(generic.parse(rawMessage: "Transaction declined: OMR 5.000 at SHOP. Insufficient funds.",
                                   senderId: nil, source: .shortcutsSMS, bankId: nil))
    }

    /// (iv) Known-sender drift is attributed to that bank; an unknown sender stays nil (never guessed).
    func testKnownSenderDriftAttribution() {
        let drift = "OMR 5.000 debited from card 1234. Balance OMR 10.000"  // not an exact Muscat layout
        XCTAssertEqual(generic.parse(rawMessage: drift, senderId: "bank muscat", source: .shortcutsSMS, bankId: "bank-muscat")?.bankId, "bank-muscat")
        XCTAssertNil(generic.parse(rawMessage: drift, senderId: nil, source: .shortcutsSMS, bankId: nil)?.bankId)
    }

    /// (iii) A precise bank match still wins — the generic tier only fills gaps. The Bank Muscat
    /// fixture routes to the precise template at HIGH confidence, not the generic tier's medium.
    func testPreciseMatchWinsOverGeneric() async throws {
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates,
                                   heuristicParser: HeuristicParser(),
                                   genericTemplate: GenericBankTemplate())
        let sample = try XCTUnwrap(try loadBankFixtures("BankMuscat", fileName: "format-samples.json").samples
            .first { $0.name == "english-card-used-for" })
        let r = try await engine.parse(rawMessage: sample.raw, senderId: sample.senderId, source: .shortcutsSMS)
        XCTAssertEqual(r?.bankId, "bank-muscat")
        XCTAssertEqual(r?.overallConfidence.level, .high, "the precise template wins; generic never runs")
    }

    /// A label-structured alert with **no currency token next to the figure** is still anchored — the
    /// bank's own "Amount:" label is the anchor. Previously such messages fell through this tier.
    func testLabelAnchoredAmountWithoutCurrencyToken() throws {
        let r = try XCTUnwrap(generic.parse(rawMessage: "Debit Alert. Amount: 5.500. A/c 1234 on 19/06/2026 11:00",
                                            senderId: nil, source: .shortcutsSMS, bankId: nil))
        XCTAssertEqual(r.amount.value?.amountMinor, 5_500)
        XCTAssertEqual(r.direction.value, .debit)
        XCTAssertNotEqual(r.overallConfidence.level, .high, "generic recovery stays reviewable")
    }

    /// Arabic label anchor: "المبلغ: …" anchors the amount the same way.
    func testArabicLabelAnchoredAmount() throws {
        let r = try XCTUnwrap(generic.parse(rawMessage: "تم خصم المبلغ: 7.250 من حسابك بتاريخ 19/06/2026. الرصيد 38.000",
                                            senderId: nil, source: .shortcutsSMS, bankId: nil))
        XCTAssertEqual(r.amount.value?.amountMinor, 7_250)
        XCTAssertEqual(r.direction.value, .debit)
        XCTAssertEqual(r.balance.value?.amountMinor, 38_000)
    }

    /// Drift end-to-end through the engine: a known sender whose precise template misses is recovered by
    /// the generic tier at medium, attributed to that bank.
    func testEngineUsesGenericForKnownSenderDrift() async throws {
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates,
                                   heuristicParser: HeuristicParser(),
                                   genericTemplate: GenericBankTemplate())
        let drift = "OMR 5.000 debited from card 1234 on 19/06/2026 11:00. Balance OMR 10.000"
        let r = try await engine.parse(rawMessage: drift, senderId: "bank muscat", source: .shortcutsSMS)
        XCTAssertEqual(r?.bankId, "bank-muscat", "known-sender drift keeps attribution")
        XCTAssertEqual(r?.overallConfidence.level, .medium, "generic recovery is always reviewable")
    }
}
