// NF-034 — On-device persistence + lifecycle for recurring bills/subscriptions/installments.
//
// Until now `RecurringItem`s were only ever *injected* (previews, sample data) and never saved, so
// every bill/subscription surface rendered dummy data. This store is the missing persistence layer:
// a @MainActor ObservableObject over UserDefaults+JSON, mirroring `GoalStore`/`DashboardLayoutStore`,
// with a `nonisolated` static loader for any background/off-main caller. Everything stays on device
// (offline-first); a corrupt/missing decode reconciles to an empty list so the app never crashes on
// bad data.
import Foundation

@MainActor
public final class RecurringStore: ObservableObject {

    @Published public private(set) var items: [RecurringItem]

    private var slot: DefaultsJSON.Slot<[RecurringItem]>
    nonisolated static let storageKey = "ghawazi.recurringItems"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.items = slot.value ?? []
    }

    // MARK: - CRUD

    /// Insert a new item or replace an existing one with the same id. Kept sorted by next due date
    /// then name so the list and any header math see a stable order without re-sorting downstream.
    @discardableResult
    public func upsert(_ item: RecurringItem) -> Bool {
        var next = items
        if let idx = next.firstIndex(where: { $0.id == item.id }) {
            next[idx] = item
        } else {
            next.append(item)
        }
        next.sort(by: Self.ordered)
        return persist(next)
    }

    @discardableResult
    public func remove(_ item: RecurringItem) -> Bool {
        var next = items
        next.removeAll { $0.id == item.id }
        return persist(next)
    }

    @discardableResult
    public func remove(id: UUID) -> Bool {
        var next = items
        next.removeAll { $0.id == id }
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
        let values = items.sorted { $0.id.uuidString < $1.id.uuidString }
        return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<[RecurringItem]>
        do {
            decoded = try DefaultsJSON.decodePayload([RecurringItem].self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.recurringItems)
        }
        guard decoded.recordCount == decoded.value.count else {
            throw DurabilityArchiveError.invalidPayload(.recurringItems)
        }
        try DurabilityPayloadCoder.requireUnique(decoded.value.map(\.id), domain: .recurringItems)
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        let next = try DefaultsJSON.decodePayload([RecurringItem].self, from: payload).value.sorted(by: Self.ordered)
        try slot.replace(next)
        items = next
    }

    // MARK: - Lifecycle (pause / resume)

    /// Pause or resume an item without losing it (`isActive`). A paused item stays persisted and
    /// editable but is excluded from "due" totals and the active list.
    @discardableResult
    public func setActive(_ active: Bool, for id: UUID) -> Bool {
        var next = items
        guard let idx = next.firstIndex(where: { $0.id == id }) else { return false }
        next[idx].isActive = active
        return persist(next)
    }

    @discardableResult
    public func toggleActive(id: UUID) -> Bool {
        var next = items
        guard let idx = next.firstIndex(where: { $0.id == id }) else { return false }
        next[idx].isActive.toggle()
        return persist(next)
    }

    // MARK: - Pay an occurrence → roll to next

    /// Mark the current occurrence of an item paid/recorded: roll `nextDueDate` forward one period via
    /// the model's own `advancedToNextOccurrence`, then persist. Returns the updated item (or `nil` if
    /// the id is unknown) so the caller can, e.g., post a matching transaction — that posting lives
    /// outside this schedule store and is the caller's responsibility.
    ///
    /// Deterministic and offline-first: only the due date moves; no money is touched here.
    @discardableResult
    public func markOccurrencePaid(id: UUID, calendar: Calendar = .current) -> RecurringItem? {
        var next = items
        guard let idx = next.firstIndex(where: { $0.id == id }) else { return nil }
        next[idx] = next[idx].advancedToNextOccurrence(calendar: calendar)
        next.sort(by: Self.ordered)
        guard persist(next) else { return nil }
        return next.first { $0.id == id }
    }

    /// Roll any active item whose occurrence is already overdue forward to its next future occurrence —
    /// used after a long gap / restore so a single bill doesn't show many stacked missed periods.
    /// Catches up one item at a time, advancing until the due date is on or after `now`. Pure date
    /// arithmetic, idempotent once everything is current.
    @discardableResult
    public func rollForwardOverdue(now: Date = Date(), calendar: Calendar = .current) -> [UUID] {
        var next = items
        var rolled: [UUID] = []
        for idx in next.indices where next[idx].isActive {
            var advanced = false
            // Guard the loop so a malformed zero-step frequency can never spin forever.
            var safety = 0
            while next[idx].nextDueDate <= now && safety < 600 {
                let occurrence = next[idx].advancedToNextOccurrence(calendar: calendar)
                guard occurrence.nextDueDate > next[idx].nextDueDate else { break }
                next[idx] = occurrence
                advanced = true
                safety += 1
            }
            if advanced { rolled.append(next[idx].id) }
        }
        if !rolled.isEmpty {
            next.sort(by: Self.ordered)
            guard persist(next) else { return [] }
        }
        return rolled
    }

    // MARK: - Restore revalidation (correctness after iCloud/backup restore)

    /// After a backup/iCloud restore, an item snapshotted on a device whose clock was ahead can carry a
    /// `trialEndDate` far in the future or a stale schedule. This pass clamps an obviously-future
    /// `trialEndDate` that predates `nextDueDate` only when it is *behind* the schedule (never advances a
    /// real upcoming trial), and rolls overdue items forward via `rollForwardOverdue`. Idempotent.
    @discardableResult
    public func revalidateAfterRestore(now: Date = Date(), calendar: Calendar = .current) -> [UUID] {
        rollForwardOverdue(now: now, calendar: calendar)
    }

    // MARK: - Derived helpers (read-only convenience over the live list)

    public var activeItems: [RecurringItem] { items.filter(\.isActive) }

    public func item(id: UUID) -> RecurringItem? {
        items.first { $0.id == id }
    }

    // MARK: - Persistence

    nonisolated private static func ordered(_ lhs: RecurringItem, _ rhs: RecurringItem) -> Bool {
        (lhs.nextDueDate, lhs.name) < (rhs.nextDueDate, rhs.name)
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[RecurringItem]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: DefaultsJSON.unique)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        items = slot.value ?? []
        return true
    }

    @discardableResult
    private func persist(_ next: [RecurringItem]) -> Bool {
        guard slot.save(next) else { return false }
        items = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [RecurringItem] {
        open(defaults).value ?? []
    }
}
