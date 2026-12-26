// FEAT-002 (NF-054) — on-device persistence for recurring spending envelopes: the FREE, deterministic
// budgeting-lite tool. A `RecurringEnvelope` sets a per-period spend cap (optionally category-scoped);
// the caller tracks progress via `EnvelopeScheduler.progress(for:transactions:)`. This is the persistence
// the list UI needs — deliberately its OWN store (not IslamicFinanceStore, which owns seasonal envelopes
// and Islamic-finance data) so the two concerns stay separated.
//
// Mirrors `LiabilityStore`/`GoalStore`: a @MainActor ObservableObject over UserDefaults+JSON with a
// `nonisolated` static loader. Everything stays on device. A corrupt/missing decode reconciles to an
// empty list so the app never crashes on bad data. FREE feature — must never be premium-gated.
import Foundation

@MainActor
public final class RecurringEnvelopeStore: ObservableObject {

    @Published public private(set) var envelopes: [RecurringEnvelope]

    private let defaults: UserDefaults
    nonisolated static let storageKey = "ghawazi.recurringEnvelopes"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.envelopes = Self.load(defaults: defaults)
    }

    // MARK: - CRUD

    /// Insert a new envelope or replace an existing one with the same id. Newest first.
    public func upsert(_ envelope: RecurringEnvelope) {
        if let idx = envelopes.firstIndex(where: { $0.id == envelope.id }) {
            envelopes[idx] = envelope
        } else {
            envelopes.insert(envelope, at: 0)
        }
        persist()
    }

    public func remove(_ envelope: RecurringEnvelope) {
        envelopes.removeAll { $0.id == envelope.id }
        persist()
    }

    public func removeAll() {
        envelopes.removeAll()
        persist()
    }

    // MARK: - DATA-001 durability adapter

    public func exportPayload() throws -> Data {
        let values = envelopes.sorted { $0.id.uuidString < $1.id.uuidString }
        return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<[RecurringEnvelope]>
        do {
            decoded = try DurabilityPayloadCoder.decode([RecurringEnvelope].self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.recurringEnvelopes)
        }
        guard decoded.recordCount == decoded.value.count else {
            throw DurabilityArchiveError.invalidPayload(.recurringEnvelopes)
        }
        try DurabilityPayloadCoder.requireUnique(decoded.value.map(\.id), domain: .recurringEnvelopes)
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        envelopes = try DurabilityPayloadCoder.decode([RecurringEnvelope].self, from: payload).value
        persist()
    }

    // MARK: - Persistence

    private func persist() {
        // SVC-04: on an encode failure, KEEP the previously-saved data rather than overwriting the key
        // with empty Data() (which load() reads back as []), silently wiping every envelope.
        guard let data = try? JSONEncoder().encode(envelopes) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// Read saved envelopes without a live instance. Returns [] on missing/corrupt data so a decode
    /// failure never crashes a background caller.
    nonisolated public static func load(defaults: UserDefaults = .standard) -> [RecurringEnvelope] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([RecurringEnvelope].self, from: data) else {
            return []
        }
        return decoded
    }
}
