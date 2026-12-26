// Local layout persistence. Home cards apply to all tiers; saved tab preferences survive tier changes.
import Foundation

@MainActor
public final class DashboardLayoutStore: ObservableObject {

    @Published public private(set) var layout: DashboardLayout

    private let defaults: UserDefaults
    nonisolated static let storageKey = "ghawazi.dashboardLayout"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.layout = Self.load(defaults: defaults)
    }

    // MARK: - Mutators (persist a normalized layout)

    public func setTile(_ tile: HomeTile, enabled: Bool) {
        layout = layout.settingTile(tile, enabled: enabled)
        persist()
    }

    public func setTab(_ tab: NavDestination, enabled: Bool) {
        layout = layout.settingTab(tab, enabled: enabled)
        persist()
    }

    public func moveTiles(fromOffsets: IndexSet, toOffset: Int) {
        var order = layout.tileOrder
        order.move(fromOffsets: fromOffsets, toOffset: toOffset)
        layout.tileOrder = order
        layout = layout.normalized()
        persist()
    }

    public func moveTabs(fromOffsets: IndexSet, toOffset: Int) {
        var order = layout.tabOrder
        order.move(fromOffsets: fromOffsets, toOffset: toOffset)
        layout.tabOrder = order
        layout = layout.normalized()
        persist()
    }

    public func reset() {
        layout = .default
        persist()
    }

    /// Reset Home cards while preserving saved tab preferences.
    public func resetHomeCards() {
        layout.tileOrder = DashboardLayout.default.tileOrder
        layout.disabledTiles = DashboardLayout.default.disabledTiles
        persist()
    }

    private func persist() {
        // J2-12: a failed encode used to fall back to `Data()`, which decodes as neither valid JSON nor
        // `.default` — it silently WIPED the user's saved premium layout. Skip the write entirely instead;
        // the in-memory `layout` (already updated by the caller) stays correct for this session, and the
        // next successful `persist()` catches it up.
        guard let data = try? JSONEncoder().encode(layout) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    /// Read the saved layout without a live instance. Returns a normalized `.default` on missing/corrupt
    /// data so a tile/tab is never silently lost.
    nonisolated public static func load(defaults: UserDefaults = .standard) -> DashboardLayout {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(DashboardLayout.self, from: data) else {
            return .default
        }
        return decoded.normalized()
    }
}
