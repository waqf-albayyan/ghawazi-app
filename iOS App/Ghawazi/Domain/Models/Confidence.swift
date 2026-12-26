// Parser output quality: a coarse level (high/medium/low) plus a numeric score.
import Foundation

/// Coarse confidence band. String raw values are fixed — changing them breaks persisted data.
///
/// Behaviour contract (from the parsing rules):
/// - **high**: accept quietly, no UI indicator.
/// - **medium**: accept, but keep it inspectable (visible in detail view). **Not** the review queue —
///   `ReviewQueueView` filters `maxConfidenceLevel: .low`, so a `.medium` result is stored and never
///   appears there. A site that means "route this to review" must produce `.low` (see
///   `Confidence.reviewCeiling`), not `.medium` — see `docs/Reviews/2026-07-27-medium-band-audit.md`
///   for the sites that used to get this wrong.
/// - **low**: accept, flag with a badge, surface in the review queue.
public enum ConfidenceLevel: String, Codable, Hashable, Sendable, CaseIterable {
    case high   = "high"
    case medium = "medium"
    case low    = "low"
}

/// A parsed field's quality, combining a coarse `ConfidenceLevel` with a 0.0–1.0 score.
///
/// `score` is clamped to [0, 1] on init so callers cannot accidentally produce out-of-range values.
/// The coarse `level` drives UI behaviour; `score` feeds the accuracy harness and rule learning.
public struct Confidence: Hashable, Codable, Sendable {
    public let level: ConfidenceLevel
    /// 0.0 = no confidence, 1.0 = certain. Clamped to [0.0, 1.0].
    public let score: Double

    public init(level: ConfidenceLevel, score: Double) {
        self.level = level
        self.score = Confidence.clamp(score)
    }

    /// Custom decode so a payload's out-of-range or NaN `score` gets the same
    /// [0,1] clamp as the memberwise init — the synthesized `Decodable` would
    /// otherwise store the raw value and poison downstream confidence math.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.level = try container.decode(ConfidenceLevel.self, forKey: .level)
        self.score = Confidence.clamp(try container.decode(Double.self, forKey: .score))
    }

    /// Clamp to [0.0, 1.0]; NaN maps to 0.0.
    private static func clamp(_ score: Double) -> Double {
        score.isNaN ? 0.0 : max(0.0, min(1.0, score))
    }

    // Convenience presets for the common cases.
    public static let high   = Confidence(level: .high,   score: 1.0)
    public static let medium = Confidence(level: .medium, score: 0.5)
    public static let low    = Confidence(level: .low,    score: 0.0)

    /// Score ceiling for anything that must actually route to the review queue under the shipped
    /// banding. `ParseResult.deriveOverallConfidence` and `ConfidenceThresholds.default` both draw the
    /// `.low` / `.medium` line at `0.5`; a site that wants a parsed-but-unverified field to land `.low`
    /// (not the quiet, non-routing `.medium` — see the behaviour contract above) must keep its score
    /// strictly below `0.5`. `0.49` is that ceiling with headroom, so a caller picking any score at or
    /// under it (e.g. `BankTemplate.reviewRequiredConfidence`) is safe even if the exact cut-off shifts
    /// by a hair. This is a **fixed** constant, independent of the user-tunable `ConfidenceThresholds`
    /// (Settings Advanced #115) — see that type's doc comment for why the deterministic parsing layer
    /// does not read user preferences.
    public static let reviewCeiling = 0.49

    /// The single `ConfidenceLevel` the review queue is defined by. Every site that decides "does this
    /// belong in the review queue" — `IngestionService.storeAndClassify`/`ingestBatch` (stored vs.
    /// `.storedForReview`), `ReviewQueueViewModel.load`/`confirmAll` and `RootTabView`/`HomeView`'s
    /// pending-count queries (`TransactionQuery(maxConfidenceLevel:)`) — must consume this constant
    /// rather than an inline `.low` literal, or the invariant "a review-required parse actually reaches
    /// the queue" becomes unenforceable (nothing ties the sites together). Lives here, not on a UI
    /// view model, because `IngestionService` (Services layer) must not depend on `UI/Review` — this is
    /// the Domain-layer home both Services and UI already reach into.
    public static let reviewQueueLevel: ConfidenceLevel = .low
}
