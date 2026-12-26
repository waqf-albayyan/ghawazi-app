// Advanced (#111): force a fixed debit/credit direction for a given merchant (deterministic override).
import Foundation

/// A user-pinned direction for a merchant. Some senders phrase a refund, a wallet top-up, or a salary
/// in wording the heuristic mis-signs; rather than correcting every occurrence, a power user pins
/// "this merchant is always a credit" (or debit) once. **Deterministic, offline, free-tier**: it only
/// flips a direction the parser already extracted — no AI, no network.
public struct MerchantDirectionOverride: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// The merchant the override keys on, stored canonical/readable; matched case/diacritic-insensitive.
    public var merchant: String
    /// The direction every transaction from this merchant is forced to.
    public var direction: TransactionDirection
    public let createdAt: Date

    public init(id: UUID = UUID(), merchant: String, direction: TransactionDirection, createdAt: Date = Date()) {
        self.id = id
        self.merchant = merchant
        self.direction = direction
        self.createdAt = createdAt
    }
}

/// The pure resolver: given a set of overrides, return the forced direction for a merchant, or `nil`.
/// Matching reuses `MerchantNormalizer.fold` (the same fold the learned-rule path uses) so an override
/// is as transparent and offline as a learned merchant→category rule.
public struct MerchantDirectionResolver: Sendable {
    private let byMerchantKey: [String: TransactionDirection]

    public init(overrides: [MerchantDirectionOverride]) {
        // Newest-wins on the folded key, independent of caller order: sort ascending by
        // createdAt so the last write into `map` is the newest override (as MerchantAliasResolver does).
        var map: [String: TransactionDirection] = [:]
        for override in overrides.sorted(by: { $0.createdAt < $1.createdAt }) {
            let key = MerchantNormalizer.fold(override.merchant)
            guard !key.isEmpty else { continue }
            map[key] = override.direction
        }
        self.byMerchantKey = map
    }

    /// The forced direction for `merchant`, or `nil` when no override matches (or the merchant is blank).
    public func direction(forMerchant merchant: String?) -> TransactionDirection? {
        guard let merchant else { return nil }
        let key = MerchantNormalizer.fold(merchant)
        guard !key.isEmpty else { return nil }
        return byMerchantKey[key]
    }

    /// Apply the override to a `ParseResult`: if the result has a merchant with a pinned direction that
    /// differs from the extracted one, return a copy with the direction flipped (value-only change,
    /// confidence preserved). Returns the input untouched when no override applies. Pure.
    public func apply(to result: ParseResult) -> ParseResult {
        guard let forced = direction(forMerchant: result.merchant.value),
              result.direction.value != forced else { return result }
        return result.replacingRequiredFields(
            direction: ParsedField(value: forced, confidence: result.direction.confidence)
        )
    }
}

/// Persists `MerchantDirectionOverride`s **on device only** (UserDefaults, JSON), mirroring
/// `CustomTemplateStore`. `@MainActor ObservableObject` for the advanced Settings UI plus a
/// `nonisolated` static loader for the background ingestion path. Deterministic + offline.
@MainActor
public final class MerchantDirectionOverrideStore: ObservableObject {

    @Published public private(set) var overrides: [MerchantDirectionOverride]

    private var slot: DefaultsJSON.Slot<[MerchantDirectionOverride]>
    nonisolated public static let storageKey = "ghawazi.merchantDirectionOverrides"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.overrides = slot.value ?? []
    }

    /// Add or replace the override for a merchant (one override per folded merchant key, newest first).
    @discardableResult
    public func set(merchant: String, direction: TransactionDirection) -> Bool {
        let trimmed = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = MerchantNormalizer.fold(trimmed)
        guard !key.isEmpty else { return false }
        var next = overrides
        next.removeAll { MerchantNormalizer.fold($0.merchant) == key }
        next.insert(MerchantDirectionOverride(merchant: trimmed, direction: direction), at: 0)
        return persist(next)
    }

    public func remove(_ override: MerchantDirectionOverride) {
        var next = overrides
        next.removeAll { $0.id == override.id }
        persist(next)
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[MerchantDirectionOverride]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: DefaultsJSON.unique)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        overrides = slot.value ?? []
        return true
    }

    @discardableResult
    private func persist(_ next: [MerchantDirectionOverride]) -> Bool {
        guard slot.save(next) else { return false }
        overrides = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [MerchantDirectionOverride] {
        open(defaults).value ?? []
    }
}
