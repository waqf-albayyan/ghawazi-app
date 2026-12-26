// Scaffolding for the layered HeuristicParser rewrite (docs/Plans/2026-07-27-layered-parser-spec.md).
// Additive only in this commit — nothing constructs these yet; HeuristicParser is unchanged.
import Foundation

/// Which layer of the layered heuristic produced a field. Cases are declared **weakest → strongest**
/// (salvage … anchored) so `<` / `max` express precision comparisons directly — the same convention as
/// `ParseProvenance.trustRank`, which is also weakest-first.
public enum ParseLayer: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    case salvage    = "salvage"      // L4 — broadest coverage, partial results
    case positional = "positional"   // L3 — canonical field order
    case keyword    = "keyword"      // L2 — word-bounded cue classes
    case anchored   = "anchored"     // L1 — explicit bank label + anchor

    public var precisionRank: Int {
        switch self {
        case .salvage: return 0
        case .positional: return 1
        case .keyword: return 2
        case .anchored: return 3
        }
    }

    /// The confidence SCORE a field carries when this layer produced it.
    /// Scores — not levels — are what matter: `IngestionService` re-bands the level through the user's
    /// `ConfidenceThresholds` before storage, so a level set here is discarded. Default banding is
    /// `>= 0.8 high`, `>= 0.5 medium`, else low.
    public var score: Double {
        switch self {
        case .anchored:   return 0.80   // at the `.high` line — an anchored capture is near-template
        case .keyword:    return 0.60   // mid `.medium`
        case .positional: return 0.50   // the `.medium` floor — one nudge from review
        case .salvage:    return 0.35   // BELOW the review line — always queued
        }
    }

    public var confidence: Confidence {
        Confidence(level: ConfidenceThresholds.default.level(forScore: score), score: score)
    }

    public static func < (lhs: ParseLayer, rhs: ParseLayer) -> Bool {
        lhs.precisionRank < rhs.precisionRank
    }
}

/// The fields a parse can be missing. Drives `ParseResult.missingFields`, the review row's focus target,
/// and the AI request's `missing` array — one vocabulary for all three.
public enum ParsedFieldKind: String, Codable, Hashable, Sendable, CaseIterable {
    case amount, direction, date, merchant, accountRef, balance, institution

    /// The three fields a valid transaction requires. A result missing any of these is incomplete.
    public static let required: Set<ParsedFieldKind> = [.amount, .direction, .date]

    /// Localization key for the review row's "missing X" label. Every case must have a catalog entry —
    /// `scripts/check-localization.sh` is a hard CI gate. (Catalog entries are added when this key is
    /// first read, not here — see docs/Plans/2026-07-27-layered-parser-spec.md §5.)
    public var localizationKey: String { "parse.missing.\(rawValue)" }
}
