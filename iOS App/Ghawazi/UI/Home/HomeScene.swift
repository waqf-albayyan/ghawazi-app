import Foundation

/// All Home instances in one process display the same illustration, even after a tab rebuild.
@MainActor
final class HomeScene {
    static let current = HomeScene(
        defaults: .standard,
        isPreview: ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    )
    static let defaultsKey = "ghawazi.home.lastScene"
    private static let names = [
        "NizwaFort", "SharqiyaSands", "WadiShab", "JabalAkhdar",
        "SurLighthouse", "DhofarKhareef", "MuscatHarbour"
    ]

    let name: String
    private var pendingDefaults: UserDefaults?

    init(defaults: UserDefaults, isPreview: Bool = false) {
        let previous = defaults.string(forKey: Self.defaultsKey).flatMap { Self.names.firstIndex(of: $0) }
        name = Self.names[previous.map { ($0 + 1) % Self.names.count } ?? 0]
        pendingDefaults = isPreview ? nil : defaults
    }

    /// Preparing Home in the background must not consume a scene.
    func recordAppearance(isVisible: Bool) {
        guard isVisible, let defaults = pendingDefaults else { return }
        pendingDefaults = nil
        defaults.set(name, forKey: Self.defaultsKey)
    }
}
