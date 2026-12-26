// Local-only persistence for user-taught custom templates (v0.7.9).
import Foundation

/// Stores the user's learned `CustomTemplate`s **on device only** (UserDefaults, JSON). Observable so
/// the test-drive UI updates when one is added; also exposes a `nonisolated` loader for the background
/// ingestion path, which has no live instance. Nothing here ever leaves the device.
@MainActor
public final class CustomTemplateStore: ObservableObject {

    @Published public private(set) var templates: [CustomTemplate]

    private var slot: DefaultsJSON.Slot<[CustomTemplate]>
    nonisolated static let storageKey = "ghawazi.customTemplates"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.templates = slot.value ?? []
    }

    /// Newest first, so a freshly taught template takes precedence on the next message.
    @discardableResult
    public func add(_ template: CustomTemplate) -> Bool {
        // SEC-334/335: never persist a template with an oversized or catastrophic-backtracking pattern —
        // it would run on every incoming message. An unsafe pattern is silently dropped at the boundary.
        guard template.hasSafePatterns else { return false }
        var next = templates
        next.removeAll { $0.id == template.id }
        next.insert(template, at: 0)
        return persist(next)
    }

    public func remove(_ template: CustomTemplate) {
        var next = templates
        next.removeAll { $0.id == template.id }
        persist(next)
    }

    @discardableResult
    public func removeAll() -> Bool {
        return persist([])
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[CustomTemplate]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: DefaultsJSON.unique)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        templates = slot.value ?? []
        return true
    }

    @discardableResult
    private func persist(_ next: [CustomTemplate]) -> Bool {
        guard slot.save(next) else { return false }
        templates = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [CustomTemplate] {
        open(defaults).value ?? []
    }
}
