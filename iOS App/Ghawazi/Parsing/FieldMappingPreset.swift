// Advanced (#113): per-bank field-mapping presets — named, reusable capture maps that build a CustomTemplate.
import Foundation

/// A reusable, named **field map** for one bank/sender: which capture pattern pulls each field out of
/// that bank's messages. It is the power-user, bank-scoped counterpart to the one-off custom regex
/// editor (#108/CustomRegexEditorView) — author the mapping once per bank, then it produces a
/// `CustomTemplate` that the existing deterministic `ParsingEngine` runs unchanged. Stored on device,
/// deterministic, offline; no AI.
///
/// The amount pattern is the only required map (you cannot parse a transaction without an amount); the
/// rest are optional and fall back to the heuristic exactly as a `CustomTemplate` does.
public struct FieldMappingPreset: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    /// Display name, e.g. "Bank Muscat — debit card".
    public var name: String
    /// The bank/sender this preset is scoped to (e.g. "BankMuscat"). When set, the produced template is
    /// sender-gated to that bank; blank means content-matched (any sender).
    public var senderId: String?
    /// Required: capturing pattern (group 1) for the amount.
    public var amountPattern: String
    /// Optional capturing pattern (group 1) for the post-transaction balance.
    public var balancePattern: String?
    /// Optional capturing pattern (group 1) for the date plus the `DateFormatter` formats to try on it.
    public var datePattern: String?
    public var dateFormats: [String]?
    /// Optional direction keywords; whichever appears in a message sets that direction.
    public var debitKeyword: String?
    public var creditKeyword: String?
    /// Fallback direction when no keyword (and no in-message signal) resolves it.
    public var defaultDirection: TransactionDirection
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        senderId: String? = nil,
        amountPattern: String,
        balancePattern: String? = nil,
        datePattern: String? = nil,
        dateFormats: [String]? = nil,
        debitKeyword: String? = nil,
        creditKeyword: String? = nil,
        defaultDirection: TransactionDirection = .debit,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.senderId = senderId
        self.amountPattern = amountPattern
        self.balancePattern = balancePattern
        self.datePattern = datePattern
        self.dateFormats = dateFormats
        self.debitKeyword = debitKeyword
        self.creditKeyword = creditKeyword
        self.defaultDirection = defaultDirection
        self.createdAt = createdAt
    }

    public enum PresetError: Error, Equatable {
        case emptyAmountPattern
        case invalidRegex(field: String)
    }

    /// Validate the preset: amount required, every supplied pattern must compile. `nil` when buildable.
    public func validate() -> PresetError? {
        let amount = amountPattern.trimmingCharacters(in: .whitespaces)
        guard !amount.isEmpty else { return .emptyAmountPattern }
        for (field, pattern) in [("amount", amountPattern), ("balance", balancePattern ?? ""), ("date", datePattern ?? "")] {
            let trimmed = pattern.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if (try? NSRegularExpression(pattern: trimmed)) == nil { return .invalidRegex(field: field) }
        }
        return nil
    }

    public var isValid: Bool { validate() == nil }

    /// Build the `CustomTemplate` this preset describes — the bridge into the existing engine. Returns
    /// `nil` when invalid. The produced template carries the same fields as the hand-authored custom
    /// regex, so ingestion treats a preset-derived template identically.
    public func makeTemplate() -> CustomTemplate? {
        guard isValid else { return nil }
        return CustomTemplate(
            name: name.isEmpty ? (senderId ?? "Preset") : name,
            senderId: senderId?.trimmingCharacters(in: .whitespacesAndNewlines).nilWhenEmpty,
            amountPattern: amountPattern.trimmingCharacters(in: .whitespaces),
            balancePattern: balancePattern?.nilWhenEmpty,
            datePattern: datePattern?.nilWhenEmpty,
            dateFormats: (dateFormats?.isEmpty ?? true) ? nil : dateFormats,
            debitKeyword: debitKeyword?.nilWhenEmpty,
            creditKeyword: creditKeyword?.nilWhenEmpty,
            defaultDirection: defaultDirection
        )
    }

    /// Preview what this preset would extract from a sample message — reuses the exact `CustomTemplate`
    /// extraction the engine runs, so the editor's preview matches ingestion.
    public func testExtract(on sample: String) -> ParseResult? {
        makeTemplate()?.extract(rawMessage: sample, senderId: senderId?.nilWhenEmpty, source: .manual)
    }
}

/// Persists `FieldMappingPreset`s **on device only** (UserDefaults, JSON), mirroring `CustomTemplateStore`.
/// `@MainActor ObservableObject` for the advanced Settings UI plus a `nonisolated` static loader so the
/// background ingestion composition can fold preset-derived templates into the engine's template set.
@MainActor
public final class FieldMappingPresetStore: ObservableObject {

    @Published public private(set) var presets: [FieldMappingPreset]

    private var slot: DefaultsJSON.Slot<[FieldMappingPreset]>
    nonisolated public static let storageKey = "ghawazi.fieldMappingPresets"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.presets = slot.value ?? []
    }

    /// Newest first, so a freshly authored preset takes precedence on the next message.
    @discardableResult
    public func add(_ preset: FieldMappingPreset) -> Bool {
        var next = presets
        next.removeAll { $0.id == preset.id }
        next.insert(preset, at: 0)
        return persist(next)
    }

    public func remove(_ preset: FieldMappingPreset) {
        var next = presets
        next.removeAll { $0.id == preset.id }
        persist(next)
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[FieldMappingPreset]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: DefaultsJSON.unique)
    }

    var loadFailure: DefaultsJSON.Failure? { slot.failure }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        presets = slot.value ?? []
        return true
    }

    @discardableResult
    private func persist(_ next: [FieldMappingPreset]) -> Bool {
        guard slot.save(next) else { return false }
        presets = next
        return true
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [FieldMappingPreset] {
        open(defaults).value ?? []
    }

    /// The `CustomTemplate`s produced by every valid saved preset — the form the engine consumes. The
    /// background composition concatenates these with the user's hand-authored custom templates.
    nonisolated public static func templates(defaults: UserDefaults = .standard) -> [CustomTemplate] {
        load(defaults: defaults).compactMap { $0.makeTemplate() }
    }
}

private extension String {
    var nilWhenEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
