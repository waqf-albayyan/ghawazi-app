// Advanced (#115): user-configurable confidence thresholds that decide accept / review banding.
import Foundation

/// The two score cut-offs that map a raw `Confidence.score` to a coarse `ConfidenceLevel`.
///
/// The deterministic pipeline derives `ParseResult.overallConfidence` from fixed cut-offs
/// (≥0.8 → high, ≥0.5 → medium, else low — see `ParseResult.overallConfidence`). A power user who
/// wants the app to send *more* (or *fewer*) borderline transactions to the review queue can move
/// these lines. This is a **pure, offline, deterministic** preference — no AI, no network: it only
/// re-bands a score the deterministic parser already produced. It never changes an extracted value.
///
/// Banding is monotonic: `reviewBelow ≤ trustAbove`, both clamped to (0, 1). A score at or above
/// `trustAbove` is `.high` (auto-accept, no badge); below `reviewBelow` is `.low` (badge + review
/// queue); in between is `.medium` (accepted but inspectable). The defaults reproduce the built-in
/// 0.5 / 0.8 banding exactly, so an untouched install behaves identically to before this feature.
public struct ConfidenceThresholds: Equatable, Codable, Sendable {

    /// Scores at or above this are `.high` (auto-accept). Clamped to (`reviewBelow`, 1].
    public let trustAbove: Double
    /// Scores below this are `.low` (review queue + badge). Clamped to [0, `trustAbove`).
    public let reviewBelow: Double

    /// The shipped banding (matches `ParseResult.overallConfidence`): high ≥ 0.8, low < 0.5.
    public static let `default` = ConfidenceThresholds(trustAbove: 0.8, reviewBelow: 0.5)

    /// Hard floor/ceiling so a stored preference can never invert the banding or push everything to
    /// one level. `reviewBelow` is always strictly below `trustAbove` by at least `minGap`.
    public static let minGap = 0.05
    public static let lowerBound = 0.05
    public static let upperBound = 0.95

    public init(trustAbove: Double, reviewBelow: Double) {
        // Clamp each into the global bounds first.
        let clampedTrust = Self.clampBound(trustAbove)
        var clampedReview = Self.clampBound(reviewBelow)
        // Enforce the minimum gap by pushing `reviewBelow` down if the two crossed/touched.
        if clampedReview > clampedTrust - Self.minGap {
            clampedReview = max(Self.lowerBound, clampedTrust - Self.minGap)
        }
        self.trustAbove = clampedTrust
        self.reviewBelow = clampedReview
    }

    private static func clampBound(_ value: Double) -> Double {
        Swift.max(lowerBound, Swift.min(upperBound, value))
    }

    // MARK: - Banding

    /// Map a raw score to the coarse level under these thresholds. Pure and total.
    public func level(forScore score: Double) -> ConfidenceLevel {
        if score >= trustAbove { return .high }
        if score >= reviewBelow { return .medium }
        return .low
    }

    /// Re-band a `Confidence`: keep its score, recompute its level under these thresholds. Used to
    /// re-evaluate a `ParseResult.overallConfidence`'s *level* against the user's banding without
    /// recomputing the underlying per-field scores (those are the parser's, untouched).
    public func reband(_ confidence: Confidence) -> Confidence {
        Confidence(level: level(forScore: confidence.score), score: confidence.score)
    }

    /// Whether a result with this overall confidence should route to the review queue under these
    /// thresholds — i.e. its re-banded level is `.low`. The ingestion/review surfaces ask this rather
    /// than re-deriving the rule, so "what counts as review-worthy" lives in one place.
    public func routesToReview(_ overall: Confidence) -> Bool {
        level(forScore: overall.score) == .low
    }
}

/// Persists `ConfidenceThresholds` **on device only** (UserDefaults, JSON), mirroring
/// `CustomTemplateStore` / `LearnedRuleStore`: an `@MainActor ObservableObject` for the advanced
/// Settings UI plus a `nonisolated` static loader for the background ingestion / review paths that
/// have no live instance. Deterministic and offline; nothing here ever leaves the device.
@MainActor
public final class ConfidenceThresholdStore: ObservableObject {

    @Published public private(set) var thresholds: ConfidenceThresholds

    private var slot: DefaultsJSON.Slot<ConfidenceThresholds>
    nonisolated public static let storageKey = "ghawazi.confidenceThresholds"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.thresholds = slot.value ?? .default
    }

    /// Update the banding. The `ConfidenceThresholds` init re-clamps, so an out-of-range pair from a
    /// slider is corrected before it is stored.
    @discardableResult
    public func set(trustAbove: Double, reviewBelow: Double) -> Bool {
        return persist(ConfidenceThresholds(trustAbove: trustAbove, reviewBelow: reviewBelow))
    }

    @discardableResult
    public func reset() -> Bool {
        return persist(.default)
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<ConfidenceThresholds> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: validate)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        thresholds = slot.value ?? .default
        return true
    }

    @discardableResult
    private func persist(_ next: ConfidenceThresholds) -> Bool {
        guard slot.save(next) else { return false }
        thresholds = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> ConfidenceThresholds {
        open(defaults).value ?? .default
    }

    nonisolated private static func validate(_ value: ConfidenceThresholds) throws {
        guard ConfidenceThresholds(trustAbove: value.trustAbove, reviewBelow: value.reviewBelow) == value else {
            throw DefaultsJSON.Failure.damaged
        }
    }
}
