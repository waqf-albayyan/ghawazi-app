// On-device persistence for F14 budgets (per-category or overall caps with optional rollover).
//
// Mirrors `GoalStore`/`RecurringStore`: a @MainActor ObservableObject over UserDefaults+JSON, with a
// `nonisolated` static loader for any background/off-main caller. Budgets never leave the device here. A
// corrupt/missing decode reconciles to an empty list so the app never crashes on bad data.
import Foundation

@MainActor
public final class BudgetStore: ObservableObject {

    @Published public private(set) var budgets: [Budget]

    private var slot: DefaultsJSON.Slot<[Budget]>
    nonisolated static let storageKey = "ghawazi.budgets"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.budgets = slot.value ?? []
    }

    // MARK: - CRUD

    /// Insert a new budget or replace an existing one with the same id. Newest first.
    @discardableResult
    public func upsert(_ budget: Budget) -> Bool {
        var next = budgets
        if let idx = next.firstIndex(where: { $0.id == budget.id }) {
            next[idx] = budget
        } else {
            next.insert(budget, at: 0)
        }
        return persist(next)
    }

    @discardableResult
    public func remove(_ budget: Budget) -> Bool {
        var next = budgets
        next.removeAll { $0.id == budget.id }
        return persist(next)
    }

    @discardableResult
    public func setArchived(_ budget: Budget, archived: Bool) -> Bool {
        var next = budgets
        guard let idx = next.firstIndex(where: { $0.id == budget.id }) else { return false }
        next[idx].isArchived = archived
        return persist(next)
    }

    @discardableResult
    public func removeAll() -> Bool {
        return persist([])
    }

    // MARK: - DATA-001 durability adapter

    func requireCurrent() throws {
        try slot.requireCurrent()
    }

    public func exportPayload() throws -> Data {
        try requireCurrent()
        let values = budgets.sorted { $0.id.uuidString < $1.id.uuidString }
        return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<[Budget]>
        do {
            decoded = try DefaultsJSON.decodePayload([Budget].self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.budgets)
        }
        guard decoded.recordCount == decoded.value.count else {
            throw DurabilityArchiveError.invalidPayload(.budgets)
        }
        try Self.validate(decoded.value)
    }

    nonisolated private static func validate(_ values: [Budget]) throws {
        try DurabilityPayloadCoder.requireUnique(values.map(\.id), domain: .budgets)
        for budget in values {
            try DurabilityPayloadCoder.requireUnique(budget.rolloverEntries.map(\.id), domain: .budgets)
            guard budget.rolloverEntries.allSatisfy({ $0.budgetID == budget.id && $0.currency == budget.currency }) else {
                throw DurabilityArchiveError.referentialIntegrity(.budgets, budget.id.uuidString)
            }
        }
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        let next = try DefaultsJSON.decodePayload([Budget].self, from: payload).value
        try slot.replace(next)
        budgets = next
    }

    /// Active (non-archived) budgets, newest first — what the list screen shows by default.
    public var active: [Budget] { budgets.filter { !$0.isArchived } }

    // MARK: - Persistence

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[Budget]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: validate)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        budgets = slot.value ?? []
        return true
    }

    @discardableResult
    private func persist(_ next: [Budget]) -> Bool {
        guard slot.save(next) else { return false }
        budgets = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [Budget] {
        open(defaults).value ?? []
    }
}
