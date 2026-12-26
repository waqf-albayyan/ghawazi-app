// Contextual help tips (#128): a small bilingual tip model + a "seen tips" store so a tip is shown once
// and then dismissed for good. Deterministic, offline, no AI. Mirrors the `FeatureFlags` / `DriftCapture`
// storage idiom — an `@MainActor ObservableObject` for the UI plus a `nonisolated` accessor for callers
// that have no live instance.
import Foundation
import Combine

/// A single inline help tip — a short bilingual hint anchored to a screen. `id` is a stable slug used as
/// the dismissal key, so renaming copy never re-shows a dismissed tip and a tip survives translation.
public struct ContextualTip: Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    /// SF Symbol shown beside the text — flat, monochrome (brand discipline).
    public let systemImage: String
    public let title: LocalizedText
    public let message: LocalizedText

    public init(id: String, systemImage: String, title: LocalizedText, message: LocalizedText) {
        self.id = id
        self.systemImage = systemImage
        self.title = title
        self.message = message
    }
}

/// The bundled set of contextual tips, addressable by slug so each screen can pull its own.
public enum ContextualTips {

    public static let reviewQueue = ContextualTip(
        id: "tip.reviewQueue",
        systemImage: "checkmark.seal",
        title: LocalizedText(en: "Why review?", ar: "لماذا المراجعة؟"),
        message: LocalizedText(
            en: "These transactions were read with low confidence. Confirm the right ones and correct the rest — your corrections improve future reading.",
            ar: "قُرئت هذه المعاملات بثقة منخفضة. أكّد الصحيحة وصحّح الباقي — تصحيحاتك تحسّن القراءة لاحقًا.")
    )

    public static let testParser = ContextualTip(
        id: "tip.testParser",
        systemImage: "text.magnifyingglass",
        title: LocalizedText(en: "Teach a new format", ar: "علّم صيغة جديدة"),
        message: LocalizedText(
            en: "Paste a bank message to see what Ghawazi reads. Nothing is saved to your transactions — it's a safe place to teach new formats.",
            ar: "الصق رسالة بنكية لترى ما يقرأه غوازي. لا شيء يُحفظ في معاملاتك — إنه مكان آمن لتعليم صيغ جديدة.")
    )

    public static let manualEntry = ContextualTip(
        id: "tip.manualEntry",
        systemImage: "square.and.pencil",
        title: LocalizedText(en: "Manual entry always works", ar: "الإدخال اليدوي يعمل دائمًا"),
        message: LocalizedText(
            en: "You can add any transaction by hand, even offline. Automatic reading is a convenience on top — never a requirement.",
            ar: "يمكنك إضافة أي معاملة يدويًا، حتى دون اتصال. القراءة التلقائية ميزة إضافية — وليست شرطًا أبدًا.")
    )

    public static let all: [ContextualTip] = [reviewQueue, testParser, manualEntry]
}

/// Tracks which tips the user has dismissed, so each is shown once then stays hidden. Backed by a plain
/// `[String]` array of slugs in UserDefaults (small, non-sensitive UI state — no Keychain needed); the
/// in-memory representation is a `Set` and load de-dupes, so ordering/duplicates in the stored array are
/// harmless. A `nonisolated` accessor lets a leaf view query "should I show this?" without holding the
/// observable instance.
@MainActor
public final class SeenTipsStore: ObservableObject {

    /// Shared instance so every inline tip AND the "Show tips again" reset in Help operate on the SAME
    /// observable state. Each screen previously made its own `SeenTipsStore()` with an independent
    /// in-memory `dismissed` set, so resetting from Help cleared only that one copy and the already-alive
    /// tip views stayed hidden ("Show hints again" appeared to do nothing). One shared object fixes it.
    @MainActor public static let shared = SeenTipsStore()

    /// Published so a SwiftUI tip view recomputes its visibility the instant a tip is dismissed.
    @Published public private(set) var dismissed: Set<String>

    private let defaults: UserDefaults
    nonisolated public static let storageKey = "ghawazi.help.dismissedTips"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.dismissed = Self.loadDismissed(defaults: defaults)
    }

    /// Whether `tip` should currently be shown (i.e. not yet dismissed).
    public func shouldShow(_ tip: ContextualTip) -> Bool { !dismissed.contains(tip.id) }

    /// Permanently dismiss `tip`. Idempotent.
    public func dismiss(_ tip: ContextualTip) {
        guard !dismissed.contains(tip.id) else { return }
        dismissed.insert(tip.id)
        persist()
    }

    /// Re-show every tip (e.g. a "reset tips" affordance in the help center).
    public func resetAll() {
        guard !dismissed.isEmpty else { return }
        dismissed.removeAll()
        persist()
    }

    private func persist() {
        defaults.set(Array(dismissed), forKey: Self.storageKey)
    }

    // MARK: - Nonisolated read (for callers with no live instance)

    /// Load the dismissed-slug set from disk without an instance. Tolerant of a missing/garbled value.
    nonisolated public static func loadDismissed(defaults: UserDefaults = .standard) -> Set<String> {
        guard let array = defaults.array(forKey: storageKey) as? [String] else { return [] }
        return Set(array)
    }

    /// Whether a tip slug has been dismissed, off the main actor.
    nonisolated public static func isDismissed(_ tipID: String, defaults: UserDefaults = .standard) -> Bool {
        loadDismissed(defaults: defaults).contains(tipID)
    }
}
