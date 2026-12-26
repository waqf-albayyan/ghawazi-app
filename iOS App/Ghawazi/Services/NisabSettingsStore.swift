// S12 — Editable niṣāb weights (gold/silver grams) persisted on-device. Mirrors HiddenAccountStore /
// IslamicFinanceStore: a @MainActor ObservableObject over UserDefaults, offline-first, no network, no
// entitlement gate. Defaults to the classical fiqh weights (85 g gold / 595 g silver) so an untouched
// install behaves exactly as before. Weights are integer milligrams (the file's weight convention).
import Foundation

@MainActor
public final class NisabSettingsStore: ObservableObject {
    nonisolated static let goldKey   = "ghawazi.islamic.nisab.goldMilligrams"
    nonisolated static let silverKey = "ghawazi.islamic.nisab.silverMilligrams"

    private let defaults: UserDefaults

    /// User-chosen gold nisab weight in milligrams (default 85 g).
    @Published public private(set) var goldMilligrams: Int64
    /// User-chosen silver nisab weight in milligrams (default 595 g).
    @Published public private(set) var silverMilligrams: Int64

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let g = defaults.object(forKey: Self.goldKey) as? NSNumber
        let s = defaults.object(forKey: Self.silverKey) as? NSNumber
        self.goldMilligrams   = (g?.int64Value).flatMap { $0 > 0 ? $0 : nil } ?? NisabThreshold.goldMilligrams
        self.silverMilligrams = (s?.int64Value).flatMap { $0 > 0 ? $0 : nil } ?? NisabThreshold.silverMilligrams
    }

    /// The configured weight (mg) for a metal, or `nil` for a metal that does not anchor the nisab.
    public func milligrams(for metal: PreciousMetal) -> Int64? {
        switch metal {
        case .gold:   return goldMilligrams
        case .silver: return silverMilligrams
        default:      return nil
        }
    }

    public func setGoldMilligrams(_ mg: Int64) {
        let v = max(0, mg)
        goldMilligrams = v
        defaults.set(NSNumber(value: v), forKey: Self.goldKey)
    }
    public func setSilverMilligrams(_ mg: Int64) {
        let v = max(0, mg)
        silverMilligrams = v
        defaults.set(NSNumber(value: v), forKey: Self.silverKey)
    }

    /// Restore both weights to the classical fiqh defaults (85 g / 595 g).
    public func reset() {
        setGoldMilligrams(NisabThreshold.goldMilligrams)
        setSilverMilligrams(NisabThreshold.silverMilligrams)
    }

    /// Whether either weight differs from the classical default (drives a 'customized' hint).
    public var isCustomized: Bool {
        goldMilligrams != NisabThreshold.goldMilligrams || silverMilligrams != NisabThreshold.silverMilligrams
    }

    // MARK: - DATA-001 durability adapter

    public func exportPayload() throws -> Data {
        try DurabilityPayloadCoder.encode(
            NisabSettingsDurabilityValue(
                goldMilligrams: goldMilligrams,
                silverMilligrams: silverMilligrams
            ),
            recordCount: 1
        )
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<NisabSettingsDurabilityValue>
        do {
            decoded = try DurabilityPayloadCoder.decode(NisabSettingsDurabilityValue.self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.nisabSettings)
        }
        guard decoded.recordCount == 1,
              decoded.value.goldMilligrams > 0,
              decoded.value.silverMilligrams > 0 else {
            throw DurabilityArchiveError.invalidPayload(.nisabSettings)
        }
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        let value = try DurabilityPayloadCoder.decode(NisabSettingsDurabilityValue.self, from: payload).value
        goldMilligrams = value.goldMilligrams
        silverMilligrams = value.silverMilligrams
        defaults.set(NSNumber(value: value.goldMilligrams), forKey: Self.goldKey)
        defaults.set(NSNumber(value: value.silverMilligrams), forKey: Self.silverKey)
    }

    /// The binding nisab threshold in integer minor units, given the current gold/silver prices.
    ///
    /// Classical fiqh uses the LOWER of the gold and silver nisab (the silver nisab is usually far
    /// cheaper), since the lower threshold catches more liability — using gold alone under-detects
    /// zakat. When only one price is set, that metal's nisab is used; when both are set, the smaller
    /// positive value wins. Returns `0` when neither anchor price is available. This is the single
    /// source of truth for the "lower of the two" rule so every consumer (the zakat screen, reminders,
    /// widgets, a future Android port) computes the same binding threshold instead of duplicating it.
    ///
    /// Uses the store's editable weights and the same integer math as `MetalPrice.nisabValue(milligrams:)`
    /// (no `Double`, OMR 3-decimal scale preserved).
    public func bindingNisabValueMinor(goldPrice: MetalPrice?, silverPrice: MetalPrice?) -> Int64 {
        let candidates = [
            goldPrice?.nisabValue(milligrams: goldMilligrams)?.amountMinor,
            silverPrice?.nisabValue(milligrams: silverMilligrams)?.amountMinor
        ]
        .compactMap { $0 }
        .filter { $0 > 0 }
        return candidates.min() ?? 0
    }
}
