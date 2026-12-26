// S17 — task 97: per-category custom icon + color override (pure model).
//
// Categories themselves are a fixed/seeded set (no DTO column), so a user's per-category icon/color
// choices are stored as a side map keyed by the category's UUID rather than mutating the `Category`
// model or the persistence layer. This keeps the change additive and offline-first: a missing entry
// means "use the app default for this category", and an override referencing a deleted category is
// simply ignored. The SF Symbol name + hex live here; the UI resolves them to image/`Color`.
import Foundation

/// A user's custom appearance for one category: an optional SF Symbol name and an optional accent hex
/// (sRGB, no alpha). Either may be `nil` to fall back to the app default while overriding only the other.
public struct CategoryAppearance: Codable, Equatable, Sendable {
    /// SF Symbol name, validated against `CategoryAppearance.iconChoices` on write so an arbitrary /
    /// missing symbol can never render a blank glyph.
    public var symbolName: String?
    /// Accent color hex (e.g. 0x1E6F4C). Same value light + dark; the UI applies it directly.
    public var colorHex: UInt32?

    public init(symbolName: String? = nil, colorHex: UInt32? = nil) {
        self.symbolName = symbolName
        self.colorHex = colorHex
    }

    /// Whether this override carries anything (an all-nil override is equivalent to no override).
    public var isEmpty: Bool { symbolName == nil && colorHex == nil }

    /// The curated set of SF Symbols offered in the picker — all guaranteed to exist on the deployment
    /// target, so a selection always renders. Finance-oriented, intentionally small.
    public static let iconChoices: [String] = [
        "cart", "fork.knife", "house", "car", "bag", "creditcard", "gift",
        "heart", "cross.case", "graduationcap", "airplane", "bus",
        "fuelpump", "bolt", "wifi", "phone", "tv", "gamecontroller",
        "dumbbell", "pawprint", "leaf", "wrench.and.screwdriver",
        "banknote", "building.columns", "briefcase", "star", "tag", "ellipsis.circle"
    ]

    /// The curated in-brand-friendly color palette offered in the picker (greens, plus a few muted,
    /// accessible accents so categories are still distinguishable at a glance). Hex, sRGB.
    public static let colorChoices: [UInt32] = [
        0x1E6F4C,   // brand green
        0x4A7C59,   // sage
        0x0F4733,   // pine
        0x9B7B2E,   // muted gold
        0x9B2D2E,   // Omani red
        0x2D5F9B,   // muted blue
        0x6B4E9B,   // muted purple
        0x5A5A5A    // graphite
    ]

    /// Clamp a write to the validated choices: drop a symbol that isn't in `iconChoices` rather than
    /// persisting one that might render blank. Color is free-form-safe (any UInt32 is a valid color).
    public func validated() -> CategoryAppearance {
        var copy = self
        if let s = symbolName, !Self.iconChoices.contains(s) { copy.symbolName = nil }
        return copy
    }
}

/// The full side map of per-category overrides, keyed by the category UUID's string form (so it encodes
/// to plain JSON). Empty overrides are pruned so the map only ever holds meaningful entries.
public struct CategoryAppearanceMap: Codable, Equatable, Sendable {
    public private(set) var overrides: [String: CategoryAppearance]

    public init(overrides: [String: CategoryAppearance] = [:]) {
        self.overrides = overrides
    }

    /// The override for `categoryId`, or `nil` when none is set.
    public func appearance(for categoryId: UUID) -> CategoryAppearance? {
        overrides[categoryId.uuidString]
    }

    /// Set (or, when empty/all-nil, clear) the override for `categoryId`. Validated before storing.
    public func setting(_ appearance: CategoryAppearance, for categoryId: UUID) -> CategoryAppearanceMap {
        var copy = overrides
        let validated = appearance.validated()
        if validated.isEmpty {
            copy.removeValue(forKey: categoryId.uuidString)
        } else {
            copy[categoryId.uuidString] = validated
        }
        return CategoryAppearanceMap(overrides: copy)
    }

    /// Remove the override for `categoryId`.
    public func clearing(_ categoryId: UUID) -> CategoryAppearanceMap {
        var copy = overrides
        copy.removeValue(forKey: categoryId.uuidString)
        return CategoryAppearanceMap(overrides: copy)
    }
}
