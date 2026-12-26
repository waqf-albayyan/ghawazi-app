// FEAT-001 — on-device persistence for user-entered non-cash assets (property, vehicle, equity, etc.).
// The `ManualAsset` model + `NetWorthService` existed but nothing persisted a list; this is that store.
// Feeds the net-worth composition and (as `otherZakatable`) the deterministic zakat base. FREE, on-device.
//
// Mirrors `LiabilityStore`/`RecurringEnvelopeStore`: a @MainActor ObservableObject over UserDefaults+JSON
// with a `nonisolated` static loader. A corrupt/missing decode reconciles to an empty list.
import Foundation

@MainActor
public final class ManualAssetStore: ObservableObject {

    @Published public private(set) var assets: [ManualAsset]

    private let defaults: UserDefaults
    nonisolated static let storageKey = "ghawazi.manualAssets"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.assets = Self.load(defaults: defaults)
    }

    // MARK: - CRUD

    /// Insert a new asset or replace an existing one with the same id. Newest first.
    public func upsert(_ asset: ManualAsset) {
        if let idx = assets.firstIndex(where: { $0.id == asset.id }) {
            assets[idx] = asset
        } else {
            assets.insert(asset, at: 0)
        }
        persist()
    }

    public func remove(_ asset: ManualAsset) {
        assets.removeAll { $0.id == asset.id }
        persist()
    }

    public func removeAll() {
        assets.removeAll()
        persist()
    }

    // MARK: - DATA-001 durability adapter

    public func exportPayload() throws -> Data {
        let values = assets.sorted { $0.id.uuidString < $1.id.uuidString }
        return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<[ManualAsset]>
        do {
            decoded = try DurabilityPayloadCoder.decode([ManualAsset].self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.manualAssets)
        }
        guard decoded.recordCount == decoded.value.count else {
            throw DurabilityArchiveError.invalidPayload(.manualAssets)
        }
        try DurabilityPayloadCoder.requireUnique(decoded.value.map(\.id), domain: .manualAssets)
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        assets = try DurabilityPayloadCoder.decode([ManualAsset].self, from: payload).value
        persist()
    }

    // MARK: - Persistence

    private func persist() {
        // SVC-04: keep prior data on an encode failure rather than wiping the key to empty Data().
        guard let data = try? JSONEncoder().encode(assets) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// Read saved assets without a live instance. Returns [] on missing/corrupt data.
    nonisolated public static func load(defaults: UserDefaults = .standard) -> [ManualAsset] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([ManualAsset].self, from: data) else {
            return []
        }
        return decoded
    }
}
