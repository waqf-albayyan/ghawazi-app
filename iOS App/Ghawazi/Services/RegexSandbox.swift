// Advanced (#114): run a candidate regex / custom template against stored message history (dry run).
import Foundation

/// A read-only "what would this template have parsed?" sandbox. A power user authoring a regex
/// (#108) or a field-mapping preset (#113) can point it at the raw messages already in their history
/// and instantly see how many it matches and what it extracts — **without** mutating any transaction.
/// Pure, deterministic, offline, free-tier: it just runs `CustomTemplate.extract` (the same code the
/// engine runs) over the supplied raw-message corpus and tallies the results.
public struct RegexSandbox: Sendable {

    public init() {}

    /// P-04: hard wall-clock budget for one `run(...)` call across up to `limit` messages — a
    /// pathological custom-template pattern (one that slipped past `CustomTemplate.looksCatastrophic`)
    /// must not hang the editor indefinitely. Mirrors `ParsingEngine.maxParseWallTime`'s SEC-333
    /// discipline for this power-user surface. Exceeding it stops the run early with whatever outcomes
    /// were already produced — a safe partial result, never a hang.
    public static let maxWallTime: TimeInterval = 2.0

    /// P-04: per-message deadline passed to `CustomTemplate.extract`, so a single catastrophic match on
    /// one message is interrupted (via `enumerateMatches(.reportProgress)`) well before it could consume
    /// the whole per-run budget by itself.
    public static let maxPerMessageTime: TimeInterval = 0.25

    /// One sandbox outcome: the raw message and what the template extracted from it (`nil` = no match).
    public struct Outcome: Hashable, Sendable, Identifiable {
        public let id: UUID
        public let rawMessage: String
        public let result: ParseResult?
        public var matched: Bool { result != nil }
        public init(id: UUID = UUID(), rawMessage: String, result: ParseResult?) {
            self.id = id
            self.rawMessage = rawMessage
            self.result = result
        }
    }

    /// Aggregate stats over a run — drives the editor's "matched 42 of 130, 38 with high confidence".
    public struct Summary: Equatable, Sendable {
        public let total: Int
        public let matched: Int
        public let highConfidence: Int
        public let mediumConfidence: Int
        public let lowConfidence: Int

        public var matchRate: Double { total == 0 ? 0 : Double(matched) / Double(total) }

        public init(total: Int, matched: Int, highConfidence: Int, mediumConfidence: Int, lowConfidence: Int) {
            self.total = total
            self.matched = matched
            self.highConfidence = highConfidence
            self.mediumConfidence = mediumConfidence
            self.lowConfidence = lowConfidence
        }
    }

    public struct Run: Sendable {
        public let outcomes: [Outcome]
        public let summary: Summary
        public init(outcomes: [Outcome], summary: Summary) {
            self.outcomes = outcomes
            self.summary = summary
        }
        /// Only the matched outcomes, for a focused preview list.
        public var matches: [Outcome] { outcomes.filter(\.matched) }
    }

    /// Run `template` over a corpus of raw messages, tallying matches and confidence bands. `senderId`
    /// is the sender to evaluate the (possibly sender-gated) template against; pass `nil` to test the
    /// content-match path. `limit` caps the corpus so a huge history doesn't stall the editor.
    public func run(
        template: CustomTemplate,
        over rawMessages: [String],
        senderId: String? = nil,
        limit: Int = 500
    ) -> Run {
        let corpus = Array(rawMessages.prefix(max(0, limit)))
        var outcomes: [Outcome] = []
        outcomes.reserveCapacity(corpus.count)
        var matched = 0, high = 0, medium = 0, low = 0
        // P-04: an overall wall-clock budget across the whole corpus, plus a small per-message deadline
        // threaded into `CustomTemplate.extract` so a pathological pattern that slipped past
        // `looksCatastrophic` can't hang the editor over up to `limit` stored messages.
        let overallDeadline = Date().addingTimeInterval(Self.maxWallTime)
        for raw in corpus {
            guard Date() < overallDeadline else { break }
            let perMessageDeadline = Date().addingTimeInterval(Self.maxPerMessageTime)
            let result = template.extract(rawMessage: raw, senderId: senderId, source: .manual,
                                          deadline: perMessageDeadline)
            if let result {
                matched += 1
                switch result.overallConfidence.level {
                case .high: high += 1
                case .medium: medium += 1
                case .low: low += 1
                }
            }
            outcomes.append(Outcome(rawMessage: raw, result: result))
        }
        return Run(
            outcomes: outcomes,
            summary: Summary(total: outcomes.count, matched: matched,
                             highConfidence: high, mediumConfidence: medium, lowConfidence: low)
        )
    }

    /// Extract the testable corpus from a transaction list: the non-empty `rawMessage`s only (manual
    /// entries have none). Newest first so the preview shows the most recent traffic.
    public func corpus(from transactions: [Transaction]) -> [String] {
        transactions
            .sorted { $0.date > $1.date }
            .compactMap { $0.rawMessage?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
