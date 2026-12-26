// S17 — task 97: on-device persistence for per-category icon/color overrides.
//
// Mirrors `DashboardLayoutStore`: a @MainActor ObservableObject over UserDefaults+JSON. Holds the user's
// per-category appearance overrides as a side map (categories are a fixed/seeded set with no DTO column).
// A corrupt/missing decode yields an empty map, so a category simply renders with its app default. The
// `nonisolated static` reader lets nonisolated row-building paths resolve an override without a live
// instance.
import Foundation

@MainActor
public final class CategoryAppearanceStore: ObservableObject {

    @Published public private(set) var map: CategoryAppearanceMap

    private var slot: DefaultsJSON.Slot<CategoryAppearanceMap>
    nonisolated static let storageKey = "ghawazi.categoryAppearance"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.map = slot.value ?? CategoryAppearanceMap()
    }

    /// The override for `categoryId`, or `nil`.
    public func appearance(for categoryId: UUID) -> CategoryAppearance? {
        map.appearance(for: categoryId)
    }

    /// Set/replace the override for `categoryId` (an empty override clears it). Persists.
    @discardableResult
    public func set(_ appearance: CategoryAppearance, for categoryId: UUID) -> Bool {
        return persist(map.setting(appearance, for: categoryId))
    }

    /// Remove the override for `categoryId`. Persists.
    @discardableResult
    public func clear(_ categoryId: UUID) -> Bool {
        return persist(map.clearing(categoryId))
    }

    /// S21 — drop every category-appearance override back to the defaults. Persists, and refreshes the
    /// live `@Published map` so the UI reverts immediately (not only on the next launch).
    @discardableResult
    public func reset() -> Bool {
        return persist(CategoryAppearanceMap())
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<CategoryAppearanceMap> {
        DefaultsJSON.Slot(storageKey, in: defaults)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        map = slot.value ?? CategoryAppearanceMap()
        return true
    }

    @discardableResult
    private func persist(_ next: CategoryAppearanceMap) -> Bool {
        guard slot.save(next) else { return false }
        map = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> CategoryAppearanceMap {
        open(defaults).value ?? CategoryAppearanceMap()
    }
}
