// Local layout preferences apply to every user. Normalization restores mandatory destinations.
import Foundation

/// A configurable card on the Home dashboard.
///
/// UI-O — declaration order is `DashboardLayout.default`'s tile order (see below), an adopted-from-audit
/// ordering: whatsLeft, balance, today, owed, upcoming, safeToSpend, keyMetrics, insights, reviewQueue.
/// `.whatsLeft` sits first because it previously rendered unconditionally above every tile (HomeView's
/// old `whatsLeftCard` call site) — folding it into the tile system preserves that visual position.
public enum HomeTile: String, Codable, CaseIterable, Sendable {
    case whatsLeft     // NF-065 — "what's left this period" budgeting remainder (free; folded in by UI-O)
    case balance
    case today
    case owed          // UI-O — "What do I owe" (PROJECT_DESCRIPTION core Q3); renders nothing when nothing's owed
    case upcoming      // UI-O — next due bills + 14-day total; renders nothing when nothing's due soon
    case safeToSpend   // F16 — "safe to spend before payday" (free; gated only by having enough data)
    case keyMetrics    // pilot info-tiles: total spend / daily average / largest / count / concentration / projection
    case insights
    case reviewQueue   // EASE-004 — pending low-confidence review count (free; renders nothing when 0)
}

/// A root tab / navigation destination.
public enum NavDestination: String, Codable, CaseIterable, Sendable {
    case home
    case transactions
    case reports
    case accounts
    case settings
}

/// User dashboard layout: tile order + disabled tiles, tab order + disabled tabs.
public struct DashboardLayout: Codable, Equatable, Sendable {
    public var tileOrder: [HomeTile]
    public var disabledTiles: Set<HomeTile>
    public var tabOrder: [NavDestination]
    public var disabledTabs: Set<NavDestination>

    public init(
        tileOrder: [HomeTile] = HomeTile.allCases,
        disabledTiles: Set<HomeTile> = [],
        tabOrder: [NavDestination] = NavDestination.allCases,
        disabledTabs: Set<NavDestination> = []
    ) {
        self.tileOrder = tileOrder
        self.disabledTiles = disabledTiles
        self.tabOrder = tabOrder
        self.disabledTabs = disabledTabs
    }

    /// The calm default: every tile and tab, in declaration order, nothing disabled.
    public static let `default` = DashboardLayout()

    /// Tabs that must always stay reachable, so a user can never strand themselves with no way back to
    /// Settings (the editor + paywall live there) or Home.
    public static let mandatoryTabs: Set<NavDestination> = [.home, .settings]

    // MARK: - Effective (enabled, ordered) views

    /// Enabled tiles in their configured order. Operates on `normalized()` so a truncated/partial decode
    /// (a `tileOrder` missing cases) can never silently drop a tile — reconciliation re-appends it first.
    public var enabledTiles: [HomeTile] {
        let n = normalized()
        return n.tileOrder.filter { !n.disabledTiles.contains($0) }
    }

    /// Enabled tabs in their configured order. Mandatory tabs are always present. Operates on
    /// `normalized()` so a truncated `tabOrder` (one that omitted a mandatory tab entirely) can never
    /// strand the user without Settings/Home — reconciliation re-appends missing cases first.
    public var enabledTabs: [NavDestination] {
        let n = normalized()
        return n.tabOrder.filter { !n.disabledTabs.contains($0) || Self.mandatoryTabs.contains($0) }
    }

    // MARK: - Reconciliation (forward/backward compatible)

    /// Re-append any case missing from a decoded order, drop duplicates, and enforce the invariants:
    /// mandatory tabs are never disabled, and at least one tab always remains. A partial/corrupt or
    /// version-upgraded layout always yields the full, safe set.
    public func normalized() -> DashboardLayout {
        var copy = self
        copy.tileOrder = Self.reconcileOrder(self.tileOrder, all: HomeTile.allCases)
        copy.tabOrder = Self.reconcileOrder(self.tabOrder, all: NavDestination.allCases)
        // Mandatory tabs can never be disabled.
        copy.disabledTabs = self.disabledTabs.subtracting(Self.mandatoryTabs)
        // Drop any disabled entries that aren't real cases (defensive; Set<enum> already constrains this).
        copy.disabledTiles = self.disabledTiles.intersection(Set(HomeTile.allCases))
        return copy
    }

    /// De-duplicate `order`, keep only known cases, then append any case it omitted (declaration order).
    private static func reconcileOrder<T: CaseIterable & Hashable>(_ order: [T], all: [T]) -> [T] {
        let known = Set(all)
        var seen = Set<T>()
        var result: [T] = []
        for item in order where known.contains(item) && !seen.contains(item) {
            seen.insert(item)
            result.append(item)
        }
        for item in all where !seen.contains(item) {
            result.append(item)
        }
        return result
    }

    /// A deep link may reveal one hidden destination without altering saved preferences.
    public func tabsForSelection(_ destination: NavDestination) -> [NavDestination] {
        let tabs = enabledTabs
        return tabs.contains(destination) ? tabs : tabs + [destination]
    }

    // MARK: - Mutators (return a normalized copy)

    /// Enable/disable a tile.
    public func settingTile(_ tile: HomeTile, enabled: Bool) -> DashboardLayout {
        var copy = self
        if enabled { copy.disabledTiles.remove(tile) } else { copy.disabledTiles.insert(tile) }
        return copy.normalized()
    }

    /// Enable/disable a tab. Mandatory tabs cannot be disabled (the call is a no-op for them).
    public func settingTab(_ tab: NavDestination, enabled: Bool) -> DashboardLayout {
        var copy = self
        if enabled || Self.mandatoryTabs.contains(tab) {
            copy.disabledTabs.remove(tab)
        } else {
            copy.disabledTabs.insert(tab)
        }
        return copy.normalized()
    }
}
