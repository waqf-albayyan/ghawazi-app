// Parsing accuracy self-check (#131, Advanced). Runs a fixture-style, fully DETERMINISTIC check over a
// set of bundled redacted sample messages and reports a pass rate — the same kind of measurement the
// test-suite accuracy harness performs, surfaced in-app for the user to confirm reading is healthy.
//
// Deterministic-first / offline / free-tier-safe by construction: it runs ONLY the regex/template
// pipeline via `GuidedFirstParse` (no AI, no network, no store side effects). The samples are bundled in
// code (redacted, synthetic-or-redacted-real) so the check has no file/bundle dependency and produces a
// stable result every run. Surfaced behind Advanced mode, but the logic here is pure and standalone.
import Foundation

/// One bundled sample: a redacted message and the deterministic outcome we expect the pipeline to read.
/// Expectations are intentionally coarse (recognized? right direction? right amount in MINOR units?) so a
/// harmless formatting nicety never fails the check while a real regression does.
public struct ParsingSelfCheckSample: Equatable, Sendable, Identifiable {
    public let id: String
    /// Human label for the result list (e.g. "Bank Muscat · debit").
    public let label: String
    public let rawMessage: String
    /// Expected direction, or `nil` for a balance-only/non-directional sample.
    public let expectedDirection: TransactionDirection?
    /// Expected amount in the currency's MINOR units (OMR = baisa, 3 decimals), or `nil` when not checked.
    public let expectedAmountMinor: Int64?

    public init(id: String, label: String, rawMessage: String,
                expectedDirection: TransactionDirection?, expectedAmountMinor: Int64?) {
        self.id = id
        self.label = label
        self.rawMessage = rawMessage
        self.expectedDirection = expectedDirection
        self.expectedAmountMinor = expectedAmountMinor
    }
}

/// The outcome for a single sample after running the deterministic pipeline.
public struct ParsingSelfCheckResult: Equatable, Sendable, Identifiable {
    public let sample: ParsingSelfCheckSample
    /// True when the pipeline recognized the message AND every checked field matched the expectation.
    public let passed: Bool
    /// A short, bilingual reason when it didn't pass (recognized but wrong, or not recognized at all).
    public let detail: LocalizedText?

    public var id: String { sample.id }

    public init(sample: ParsingSelfCheckSample, passed: Bool, detail: LocalizedText?) {
        self.sample = sample
        self.passed = passed
        self.detail = detail
    }
}

/// The whole-run summary: per-sample results plus the headline pass rate.
public struct ParsingSelfCheckReport: Equatable, Sendable {
    public let results: [ParsingSelfCheckResult]

    public init(results: [ParsingSelfCheckResult]) {
        self.results = results
    }

    public var total: Int { results.count }
    public var passedCount: Int { results.filter(\.passed).count }

    /// Pass rate in 0...1; zero when there are no samples (avoids a divide-by-zero).
    public var passRate: Double {
        total == 0 ? 0 : Double(passedCount) / Double(total)
    }

    /// Pass rate as a whole-number percent (0...100), rounded.
    public var passPercent: Int { Int((passRate * 100).rounded()) }

    /// Whether the run cleared the documented launch gate (≥85%, docs/parsing-accuracy.md).
    public var meetsLaunchGate: Bool { passRate >= ParsingSelfCheck.launchGate }
}

/// Runs the deterministic pipeline over the bundled samples and scores them. Stateless and pure — the
/// parse path it calls (`GuidedFirstParse`) is the SAME deterministic template set the live ingestion
/// path uses, so a green self-check means real reading is healthy, not a parallel implementation.
public enum ParsingSelfCheck {

    /// The launch accuracy gate mirrored from the test harness / docs/parsing-accuracy.md.
    public static let launchGate: Double = 0.85

    /// Bundled, redacted sample messages spanning the Oman-first banks and message types. All amounts,
    /// account numbers, and names are redacted/synthetic — this corpus mirrors the test-suite fixtures in
    /// spirit and exists so the in-app check has no external dependency and a stable result.
    public static let samples: [ParsingSelfCheckSample] = [
        ParsingSelfCheckSample(
            id: "bm-debit",
            label: "Bank Muscat · debit",
            rawMessage: "Bank Muscat: Your account XXXXXX1234 has been debited OMR 25.500 at LULU HYPERMARKET on 18/06/2026 13:45. Avl Bal OMR 1,234.560",
            expectedDirection: .debit, expectedAmountMinor: 25_500),
        ParsingSelfCheckSample(
            id: "bm-credit",
            label: "Bank Muscat · credit",
            rawMessage: "Bank Muscat: Your account XXXXXX1234 has been credited OMR 1,500.000 from ACME PAYROLL on 25/06/2026 09:00. Avl Bal OMR 2,734.560",
            expectedDirection: .credit, expectedAmountMinor: 1_500_000),
        ParsingSelfCheckSample(
            id: "ar-debit",
            label: "Arabic · debit",
            rawMessage: "تم خصم 5.000 ر.ع من حسابك المنتهي 1234 لدى لولو 01/01/2026 12:00",
            expectedDirection: .debit, expectedAmountMinor: 5_000),
        ParsingSelfCheckSample(
            id: "ar-credit",
            label: "Arabic · credit",
            rawMessage: "تم إيداع 1500.000 ر.ع في حسابك 1234 من الراتب 25/06/2026 09:00",
            expectedDirection: .credit, expectedAmountMinor: 1_500_000),
        ParsingSelfCheckSample(
            id: "fx-debit",
            label: "Foreign currency · debit",
            rawMessage: "Card debited USD 12.50 at AMAZON on 01/01/2026 10:00",
            expectedDirection: .debit, expectedAmountMinor: 1_250),
        ParsingSelfCheckSample(
            id: "ampm-debit",
            label: "AM/PM time · debit",
            rawMessage: "Your card was debited OMR 9.900 at COFFEE SHOP on 01/01/2026 3:30 PM",
            expectedDirection: .debit, expectedAmountMinor: 9_900)
    ]

    /// The deterministic engine used for the check — the SAME Oman-first template set as the live
    /// ingestion path (`GuidedFirstParse.templates`), plus the heuristic + generic anchored tiers, and an
    /// `UnavailableAIClient` (the default), so NO AI step can ever run. Built once and reused.
    static let engine = ParsingEngine(
        templates: GuidedFirstParse.templates,
        heuristicParser: HeuristicParser(),
        genericTemplate: GenericBankTemplate()
    )

    /// Run the deterministic check over `samples` (defaults to the bundled corpus) and return the scored
    /// report. `async` because it drives the full pipeline (`ParsingEngine.parse`) — which includes the
    /// template, generic, and heuristic tiers — but with the default `UnavailableAIClient` NO AI step
    /// runs, so it makes no network or AI call and is identical on the free and paid tiers.
    ///
    /// PE-037: each sample drives the full template→generic→heuristic pipeline and the samples are mutually
    /// independent and AI-free (stateless `engine`, `UnavailableAIClient`), so they are scored concurrently
    /// with a `TaskGroup` rather than one-at-a-time. Results are re-sorted back into the input order before
    /// being returned, so the report is byte-for-byte identical to the sequential version — only faster.
    public static func run(samples: [ParsingSelfCheckSample] = ParsingSelfCheck.samples) async -> ParsingSelfCheckReport {
        guard !samples.isEmpty else { return ParsingSelfCheckReport(results: []) }
        // A single sample has no concurrency to win — skip the group's overhead.
        if samples.count == 1 {
            return ParsingSelfCheckReport(results: [await score(samples[0])])
        }
        let indexed: [(offset: Int, result: ParsingSelfCheckResult)] =
            await withTaskGroup(of: (Int, ParsingSelfCheckResult).self) { group in
                for (offset, sample) in samples.enumerated() {
                    group.addTask { (offset, await score(sample)) }
                }
                var collected: [(offset: Int, result: ParsingSelfCheckResult)] = []
                collected.reserveCapacity(samples.count)
                for await pair in group {
                    collected.append((pair.0, pair.1))
                }
                return collected
            }
        // Restore deterministic input order — TaskGroup yields in completion order.
        let results = indexed.sorted { $0.offset < $1.offset }.map(\.result)
        return ParsingSelfCheckReport(results: results)
    }

    /// Score one sample against the full deterministic pipeline (templates → generic → heuristic), the
    /// SAME path the live ingestion uses, minus AI. Sender is unknown for a bundled/pasted sample.
    static func score(_ sample: ParsingSelfCheckSample) async -> ParsingSelfCheckResult {
        let parsed = (try? await engine.parse(
            rawMessage: sample.rawMessage, senderId: nil, source: .manual)) ?? nil
        guard let parsed, parsed.hasRequiredFields else {
            return ParsingSelfCheckResult(
                sample: sample, passed: false,
                detail: LocalizedText(en: "Not recognized", ar: "لم يُتعرف عليها"))
        }
        if let expectedDir = sample.expectedDirection, parsed.direction.value != expectedDir {
            return ParsingSelfCheckResult(
                sample: sample, passed: false,
                detail: LocalizedText(en: "Wrong direction", ar: "اتجاه خاطئ"))
        }
        if let expectedAmount = sample.expectedAmountMinor, parsed.amount.value?.amountMinor != expectedAmount {
            return ParsingSelfCheckResult(
                sample: sample, passed: false,
                detail: LocalizedText(en: "Wrong amount", ar: "مبلغ خاطئ"))
        }
        return ParsingSelfCheckResult(sample: sample, passed: true, detail: nil)
    }
}
