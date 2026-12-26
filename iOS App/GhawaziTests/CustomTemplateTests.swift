// v0.7.9 — user-taught custom templates + dry-run parse preview (the test-drive core).
import XCTest
@testable import Ghawazi

final class CustomTemplateTests: XCTestCase {

    private let raw = "NBO: 9.750 OMR debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000"

    func testLearnThenReExtractTheSameMessage() throws {
        let confirmed = CustomTemplate.Confirmed(amountText: "9.750", direction: .debit, balanceText: "100.000")
        let t = try XCTUnwrap(CustomTemplate.learned(name: "NBO debit", senderId: "NBO", rawMessage: raw, confirmed: confirmed))

        let r = try XCTUnwrap(t.extract(rawMessage: raw, senderId: "NBO", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 9_750)
        XCTAssertEqual(r.direction.value, .debit)
        XCTAssertEqual(r.balance.value?.amountMinor, 100_000)
        XCTAssertTrue(r.hasRequiredFields)
        XCTAssertEqual(r.overallConfidence.level, .high, "a user-vouched template is high confidence")
    }

    func testGeneralisesToTheSameShapeWithDifferentValues() throws {
        let confirmed = CustomTemplate.Confirmed(amountText: "9.750", direction: .debit, balanceText: "100.000")
        let t = try XCTUnwrap(CustomTemplate.learned(name: "NBO", senderId: "NBO", rawMessage: raw, confirmed: confirmed))

        let other = "NBO: 5.250 OMR debited from a/c 5678 at LULU on 04/03/2026 12:00. Bal 95.000"
        let r = try XCTUnwrap(t.extract(rawMessage: other, senderId: "NBO", source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 5_250, "the learned anchor re-extracts a new amount")
        XCTAssertEqual(r.balance.value?.amountMinor, 95_000)
        XCTAssertEqual(r.merchant.value, "LULU")
    }

    func testSenderGatedTemplateDeclinesOtherSenders() throws {
        let confirmed = CustomTemplate.Confirmed(amountText: "9.750", direction: .debit)
        let t = try XCTUnwrap(CustomTemplate.learned(name: "NBO", senderId: "NBO", rawMessage: raw, confirmed: confirmed))
        XCTAssertNil(t.extract(rawMessage: raw, senderId: "SomeOtherBank", source: .shortcutsSMS))
    }

    func testAmountAndBalanceLearnDistinctAnchors() throws {
        let raw = "Card used for OMR 9.524 at QUILL KITE on 19/07/2024 08:31. Avl Bal OMR 42.916"
        let t = try XCTUnwrap(CustomTemplate.learned(name: "card", senderId: nil, rawMessage: raw,
                                                     confirmed: .init(amountText: "9.524", direction: .debit, balanceText: "42.916")))
        XCTAssertNotEqual(t.amountPattern, t.balancePattern, "amount and balance must not learn the same anchor")
        let r = try XCTUnwrap(t.extract(rawMessage: raw, senderId: nil, source: .shortcutsSMS))
        XCTAssertEqual(r.amount.value?.amountMinor, 9_524)
        XCTAssertEqual(r.balance.value?.amountMinor, 42_916, "balance is distinct from the amount, not a mirror of it")
    }

    func testSenderlessForwardIsNotBlockedByGate() throws {
        let raw = "NBO: 9.750 OMR debited from a/c 5678 on 03/03/2026 10:00"
        let t = try XCTUnwrap(CustomTemplate.learned(name: "NBO", senderId: "NBO", rawMessage: raw,
                                                     confirmed: .init(amountText: "9.750", direction: .debit)))
        XCTAssertNotNil(t.extract(rawMessage: raw, senderId: nil, source: .shortcutsSMS),
                        "a sender-less forward is content-matched, not blocked")
        XCTAssertNil(t.extract(rawMessage: raw, senderId: "OtherBank", source: .shortcutsSMS),
                     "a different, present sender is still rejected")
    }

    func testEngineTriesCustomTemplateFirst() async throws {
        let confirmed = CustomTemplate.Confirmed(amountText: "9.750", direction: .debit, balanceText: "100.000")
        let t = try XCTUnwrap(CustomTemplate.learned(name: "NBO", senderId: nil, rawMessage: raw, confirmed: confirmed))
        let engine = ParsingEngine(templates: IngestionComposition.launchTemplates,
                                   heuristicParser: HeuristicParser(), customTemplates: [t])
        let r = try await engine.parse(rawMessage: raw, senderId: nil, source: .shortcutsSMS)
        XCTAssertEqual(r?.amount.value?.amountMinor, 9_750)
        XCTAssertEqual(r?.overallConfidence.level, .high)
    }
}

final class CustomTemplateStoreTests: XCTestCase {

    private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "test.\(UUID().uuidString)")! }

    @MainActor func testRoundTripPersistence() {
        let defaults = freshDefaults()
        let store = CustomTemplateStore(defaults: defaults)
        XCTAssertTrue(store.templates.isEmpty)

        let t = CustomTemplate(name: "NBO", amountPattern: #"NBO\D{0,10}?([\d,]+\.\d{1,3})"#, debitKeyword: "debited")
        store.add(t)

        XCTAssertEqual(store.templates.count, 1)
        XCTAssertEqual(CustomTemplateStore.load(defaults: defaults).first?.id, t.id, "background loader sees the saved template")
        XCTAssertEqual(CustomTemplateStore(defaults: defaults).templates.first?.name, "NBO", "a fresh instance reloads it")
    }

    @MainActor func testRemove() {
        let defaults = freshDefaults()
        let store = CustomTemplateStore(defaults: defaults)
        let t = CustomTemplate(name: "X", amountPattern: #"([\d,]+\.\d{1,3})"#)
        store.add(t)
        store.remove(t)
        XCTAssertTrue(store.templates.isEmpty)
        XCTAssertTrue(CustomTemplateStore.load(defaults: defaults).isEmpty)
    }
}

final class DryRunParserTests: XCTestCase {

    private let runner = DryRunParser(customTemplates: [], templates: IngestionComposition.launchTemplates)

    func testPreviewTagsTemplateLayer() throws {
        let muscat = try XCTUnwrap(try loadBankFixtures("BankMuscat", fileName: "format-samples.json").samples
            .first { $0.name == "english-card-used-for" })
        let preview = runner.preview(muscat.raw, senderId: muscat.senderId)
        XCTAssertEqual(preview.layer, .template)
        XCTAssertEqual(preview.bankId, "bank-muscat")
        XCTAssertTrue(preview.isRecognized)
        XCTAssertEqual(preview.fields.first { $0.label == "Amount" }?.value, "OMR 6.432")
        XCTAssertEqual(preview.fields.first { $0.label == "Direction" }?.value, "Debit")
    }

    func testPreviewTagsHeuristicLayer() {
        // FIX 7(e) note: this message deliberately has NO currency token adjacent to the amount ("9.750"
        // stands alone, not "9.750 OMR") so `GenericBankTemplate.anchoredAmount` (which requires the
        // amount to sit next to a currency token or an explicit "Amount:" label) refuses it and the
        // preview falls through to the positional heuristic — the tier this test targets. A message with
        // "9.750 OMR" both here and adjacent is legitimately caught by the generic anchored tier first
        // (as `DryRunParser.preview` now correctly mirrors `ParsingEngine.parseBeforeAIFallback`'s tier
        // order — see FIX 7(e) in ParsePreview.swift), so it no longer reaches `.heuristic` and would be
        // the wrong fixture for THIS test.
        let preview = runner.preview("NBO: 9.750 debited from a/c 5678 at MEGA MART on 03/03/2026 10:00. Bal 100.000")
        XCTAssertEqual(preview.layer, .heuristic)
        XCTAssertNil(preview.bankId)
        XCTAssertTrue(preview.isRecognized)
        XCTAssertEqual(preview.fields.first { $0.label == "Merchant" }?.value, "MEGA MART")
    }

    func testPreviewUnrecognised() {
        let preview = runner.preview("Your OTP is 123456")
        XCTAssertEqual(preview.layer, .none)
        XCTAssertFalse(preview.isRecognized)
        XCTAssertTrue(preview.fields.allSatisfy { !$0.isFound })
    }

    @MainActor
    func testPreviewAndRegexEditorKeepPOSIXMuscatDateOutput() throws {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-09T20:30:00Z"))
        XCTAssertEqual(ParsePreview.dateString(instant), "10/10/2026 00:30")
        XCTAssertEqual(CustomRegexEditorView.dateString(instant), "10/10/2026 00:30")
    }
}
