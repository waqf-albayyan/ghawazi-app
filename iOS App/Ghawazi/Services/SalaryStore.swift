// On-device persistence for F17 — the single salary/income profile. Mirrors `GoalStore`: a @MainActor
// ObservableObject over UserDefaults+JSON, with a `nonisolated` static loader. A corrupt/missing decode
// reconciles to `nil` so the app never crashes on bad data. Nothing leaves the device.
import Foundation

@MainActor
public final class SalaryStore: ObservableObject {

    @Published public private(set) var profile: SalaryProfile?

    private var slot: DefaultsJSON.Slot<SalaryProfile>
    nonisolated static let storageKey = "ghawazi.salaryProfile"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.profile = slot.value
    }

    /// Set (or replace) the salary profile.
    @discardableResult
    public func save(_ profile: SalaryProfile) -> Bool {
        return persist(profile)
    }

    /// Clear the salary profile.
    @discardableResult
    public func clear() -> Bool {
        return persist(nil)
    }

    public var hasProfile: Bool { profile != nil }

    // MARK: - DATA-001 durability adapter

    func requireCurrent() throws {
        try slot.requireCurrent()
    }

    public func exportPayload() throws -> Data {
        try requireCurrent()
        return try DurabilityPayloadCoder.encode(profile, recordCount: profile == nil ? 0 : 1)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<SalaryProfile?>
        do {
            decoded = try DefaultsJSON.decodePayload(SalaryProfile?.self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.salary)
        }
        guard decoded.recordCount == (decoded.value == nil ? 0 : 1) else {
            throw DurabilityArchiveError.invalidPayload(.salary)
        }
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        let next = try DefaultsJSON.decodePayload(SalaryProfile?.self, from: payload).value
        try slot.replace(next)
        profile = next
    }

    // MARK: - Persistence

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<SalaryProfile> {
        DefaultsJSON.Slot(storageKey, in: defaults)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        profile = slot.value
        return true
    }

    @discardableResult
    private func persist(_ next: SalaryProfile?) -> Bool {
        guard slot.save(next) else { return false }
        profile = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> SalaryProfile? {
        open(defaults).value
    }
}
