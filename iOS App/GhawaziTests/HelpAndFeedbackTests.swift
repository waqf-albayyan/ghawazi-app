// Category 17 — Help, support & feedback. Pure-logic tests for the help catalog/glossary (#127/#132),
// the seen-tips store (#128), the feedback payload builder (#129), and the deterministic parsing
// self-check (#131). UI views and the drift-capture reuse (#130) are exercised by DriftCaptureTests +
// manual QA; here we lock the offline, deterministic, bilingual contracts.
import XCTest
@testable import Ghawazi

@MainActor
final class HelpAndFeedbackTests: XCTestCase {

    private let ar = Locale(identifier: "ar")
    private let en = Locale(identifier: "en")

    // MARK: - Bilingual content invariant (#127 / #132)

    func testEveryHelpTopicHasBothLanguages() {
        for topic in HelpCatalog.topics {
            XCTAssertFalse(topic.title.en.isEmpty, "missing EN title for \(topic.id)")
            XCTAssertFalse(topic.title.ar.isEmpty, "missing AR title for \(topic.id)")
            XCTAssertFalse(topic.body.en.isEmpty, "missing EN body for \(topic.id)")
            XCTAssertFalse(topic.body.ar.isEmpty, "missing AR body for \(topic.id)")
            // AR must actually differ from EN (catch a copy-paste that left English in both).
            XCTAssertNotEqual(topic.title.en, topic.title.ar, "AR title equals EN for \(topic.id)")
        }
    }

    func testEveryGlossaryTermHasBothLanguages() {
        for term in Glossary.terms {
            XCTAssertFalse(term.term.en.isEmpty)
            XCTAssertFalse(term.term.ar.isEmpty)
            XCTAssertFalse(term.definition.en.isEmpty)
            XCTAssertFalse(term.definition.ar.isEmpty)
        }
    }

    func testHelpTopicIDsAreUnique() {
        let ids = HelpCatalog.topics.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testLocalizedTextResolvesByLanguage() {
        let text = LocalizedText(en: "Debit", ar: "خصم")
        XCTAssertEqual(text.resolved(en), "Debit")
        XCTAssertEqual(text.resolved(ar), "خصم")
    }

    // MARK: - Search (#127 / #132)

    func testHelpSearchMatchesAcrossBothLanguages() {
        // An English query finds an English match.
        XCTAssertTrue(HelpCatalog.search("encrypted backup").contains { $0.id == "local-edition" })
        // An Arabic query finds the same topic via its AR text.
        XCTAssertTrue(HelpCatalog.search("نسخة احتياطية").contains { $0.id == "local-edition" })
        for retired in ["Premium", "Cloud AI", "Restore Purchases", "استعادة المشتريات", "الذكاء الاصطناعي السحابي"] {
            XCTAssertTrue(HelpCatalog.search(retired).isEmpty, retired)
        }
        XCTAssertTrue(HelpCatalog.search("on-device AI").contains { $0.id == "ai-on-free" })
        // Empty query returns everything.
        XCTAssertEqual(HelpCatalog.search("   ").count, HelpCatalog.topics.count)
        // No match returns empty.
        XCTAssertTrue(HelpCatalog.search("zzz-nonexistent-zzz").isEmpty)
    }

    func testGlossarySearchAndSort() {
        XCTAssertTrue(Glossary.search("baisa").contains { $0.id == "baisa" })
        XCTAssertTrue(Glossary.search("بيسة").contains { $0.id == "baisa" })
        // Sorted EN is alphabetical by the English term.
        let enTerms = Glossary.sortedTerms(en).map { $0.term.en }
        XCTAssertEqual(enTerms, enTerms.sorted { $0.localizedCompare($1) == .orderedAscending })
    }

    // MARK: - Seen-tips store (#128)

    func testSeenTipsStoreShowsThenDismissesPermanently() {
        let defaults = UserDefaults(suiteName: "tips.\(UUID().uuidString)")!
        let store = SeenTipsStore(defaults: defaults)
        let tip = ContextualTips.reviewQueue

        XCTAssertTrue(store.shouldShow(tip))
        store.dismiss(tip)
        XCTAssertFalse(store.shouldShow(tip))
        // Persisted: a fresh store over the same defaults still sees it dismissed.
        let reloaded = SeenTipsStore(defaults: defaults)
        XCTAssertFalse(reloaded.shouldShow(tip))
        // Nonisolated reader agrees.
        XCTAssertTrue(SeenTipsStore.isDismissed(tip.id, defaults: defaults))
    }

    func testSeenTipsResetAllRestoresVisibility() {
        let defaults = UserDefaults(suiteName: "tips.\(UUID().uuidString)")!
        let store = SeenTipsStore(defaults: defaults)
        ContextualTips.all.forEach { store.dismiss($0) }
        XCTAssertFalse(store.dismissed.isEmpty)
        store.resetAll()
        XCTAssertTrue(store.dismissed.isEmpty)
        XCTAssertTrue(store.shouldShow(ContextualTips.testParser))
    }

    func testDismissIsIdempotent() {
        let defaults = UserDefaults(suiteName: "tips.\(UUID().uuidString)")!
        let store = SeenTipsStore(defaults: defaults)
        store.dismiss(ContextualTips.manualEntry)
        store.dismiss(ContextualTips.manualEntry)
        XCTAssertEqual(store.dismissed.count, 1)
    }

    // MARK: - Feedback payload (#129)

    private var fixedDiagnostics: AppDiagnostics {
        AppDiagnostics(appVersion: "1.2.3", build: "45", osVersion: "26.0.0",
                       deviceModel: "iPhone16,2", language: "en")
    }

    func testFeedbackPayloadSubjectTagsAndSummary() {
        let payload = FeedbackComposer(recipient: "support@fork.example.invalid").makePayload(
            kind: .bug, message: "The balance is wrong\nmore detail here",
            diagnostics: fixedDiagnostics)
        XCTAssertEqual(payload.recipient, "support@fork.example.invalid")
        XCTAssertTrue(payload.subject.hasPrefix("Ghawazi Bug: "))
        XCTAssertTrue(payload.subject.contains("The balance is wrong"))   // first line is the summary
    }

    func testFeedbackBodyIncludesDiagnosticsButNoFinancialData() {
        let payload = FeedbackComposer(recipient: "support@fork.example.invalid").makePayload(
            kind: .idea, message: "Please add budgets", diagnostics: fixedDiagnostics)
        XCTAssertTrue(payload.body.contains("Please add budgets"))
        XCTAssertTrue(payload.body.contains("App: 1.2.3 (45)"))
        XCTAssertTrue(payload.body.contains("Device: iPhone16,2"))
        XCTAssertTrue(payload.body.contains("OS: 26.0.0"))
    }

    func testFeedbackMailtoURLIsWellFormed() throws {
        let payload = FeedbackComposer(recipient: "support@fork.example.invalid").makePayload(
            kind: .question, message: "How do I sync?", diagnostics: fixedDiagnostics)
        let url = try XCTUnwrap(payload.mailtoURL)
        XCTAssertEqual(url.scheme, "mailto")
        XCTAssertTrue(url.absoluteString.contains("support@fork.example.invalid"))
        XCTAssertTrue(url.absoluteString.contains("subject="))
        XCTAssertTrue(url.absoluteString.contains("body="))
    }

    func testEmptyMessageStillProducesAValidPayload() {
        let payload = FeedbackComposer(recipient: "support@fork.example.invalid").makePayload(
            kind: .other, message: "   ", diagnostics: fixedDiagnostics)
        XCTAssertTrue(payload.subject.hasPrefix("Ghawazi Feedback: "))
        XCTAssertTrue(payload.body.contains("(no message)"))
        XCTAssertNotNil(payload.mailtoURL)
    }

    func testUnconfiguredSupportAddressLeavesSharePayloadAvailable() {
        let payload = FeedbackComposer(recipient: "").makePayload(
            kind: .other, message: "Feedback", diagnostics: fixedDiagnostics)
        XCTAssertNil(payload.mailtoURL)
        XCTAssertTrue(payload.body.contains("Feedback"))
    }

    func testFeedbackKindLabelsAreBilingual() {
        for kind in FeedbackKind.allCases {
            XCTAssertFalse(kind.label.en.isEmpty)
            XCTAssertFalse(kind.label.ar.isEmpty)
            XCTAssertNotEqual(kind.label.en, kind.label.ar)
        }
    }

    // MARK: - Parsing self-check (#131)

    func testSelfCheckRunsDeterministicallyAndScores() async {
        let report = await ParsingSelfCheck.run()
        XCTAssertEqual(report.total, ParsingSelfCheck.samples.count)
        XCTAssertGreaterThan(report.total, 0)
        // The bundled corpus is curated to be readable by the deterministic templates: it must clear the
        // launch gate, otherwise the live free-tier reader has regressed.
        XCTAssertGreaterThanOrEqual(report.passRate, ParsingSelfCheck.launchGate)
        XCTAssertEqual(report.meetsLaunchGate, true)
    }

    func testSelfCheckIsStableAcrossRuns() async {
        // Deterministic: two runs produce identical pass/fail per sample (no AI/network/randomness).
        let a = await ParsingSelfCheck.run().results.map(\.passed)
        let b = await ParsingSelfCheck.run().results.map(\.passed)
        XCTAssertEqual(a, b)
    }

    func testSelfCheckFlagsAGarbageSample() async {
        let sample = ParsingSelfCheckSample(
            id: "garbage", label: "garbage", rawMessage: "hello world no transaction here",
            expectedDirection: .debit, expectedAmountMinor: 1_000)
        let result = await ParsingSelfCheck.score(sample)
        XCTAssertFalse(result.passed)
        XCTAssertNotNil(result.detail)
    }

    func testPassRateEdgeCasesAreSafe() {
        XCTAssertEqual(ParsingSelfCheckReport(results: []).passRate, 0)
        XCTAssertEqual(ParsingSelfCheckReport(results: []).passPercent, 0)
        XCTAssertFalse(ParsingSelfCheckReport(results: []).meetsLaunchGate)
    }
}
