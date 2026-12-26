// Advanced (#112): emit a "transaction landed" automation event when ingestion records a transaction.
import Foundation

/// A lightweight, **PII-conscious** record that a transaction was just ingested — the hook a power
/// user's Shortcuts automation can react to ("when a transaction lands, log it / notify me / append to
/// a sheet"). It carries only the coarse facts an automation needs to branch on; it never carries the
/// raw message, merchant, or balance, so exposing it to the Shortcuts layer leaks nothing sensitive.
///
/// Amount stays **integer minor units + currency** (never a Double), honoring the OMR 3-decimal rule;
/// `amountDecimalString` is the presentation-only conversion for an automation that wants a human value.
public struct TransactionLandedEvent: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    /// The id of the transaction that landed (so an automation can deep-link or fetch it).
    public let transactionId: UUID
    public let amountMinor: Int64
    public let currencyCode: String
    /// The transaction's real minor-unit scale, carried so the amount is never re-derived from the code
    /// alone. `Currency(code:)` defaults an unknown code to 2 decimals, which mis-scales a 3-decimal
    /// dinar not in `knownScales` by 1000x (ACC-18 / ING-26 / SYS-30); persisting the actual scale here
    /// keeps `amountDecimalString` correct for any currency.
    public let currencyScale: Int
    public let direction: TransactionDirection
    /// Coarse parse quality, so an automation can branch on "needs review".
    public let confidenceLevel: ConfidenceLevel
    /// When the event was emitted (ingestion time), in absolute time.
    public let occurredAt: Date

    public init(
        id: UUID = UUID(),
        transactionId: UUID,
        amountMinor: Int64,
        currencyCode: String,
        currencyScale: Int,
        direction: TransactionDirection,
        confidenceLevel: ConfidenceLevel,
        occurredAt: Date = Date()
    ) {
        self.id = id
        self.transactionId = transactionId
        self.amountMinor = amountMinor
        self.currencyCode = currencyCode
        self.currencyScale = currencyScale
        self.direction = direction
        self.confidenceLevel = confidenceLevel
        self.occurredAt = occurredAt
    }

    /// Build an event from a stored transaction.
    public init(transaction: Transaction, occurredAt: Date = Date()) {
        self.init(
            transactionId: transaction.id,
            amountMinor: transaction.amount.amountMinor,
            currencyCode: transaction.amount.currency.code,
            currencyScale: transaction.amount.currency.minorUnitScale,
            direction: transaction.direction,
            confidenceLevel: transaction.confidence.level,
            occurredAt: occurredAt
        )
    }

    /// Presentation-only decimal string for the amount (e.g. OMR `1250` → "1.250"). Reuses `Money` so
    /// the currency's scale is honored. Uses the persisted `currencyScale` — the transaction's real
    /// scale — never re-derived from the code, so an unknown 3-decimal currency is not mis-scaled.
    public var amountDecimalString: String {
        Money(
            amountMinor: amountMinor,
            currency: Currency(code: currencyCode, minorUnitScale: currencyScale)
        ).decimalString
    }

    // MARK: - Codable (migration-safe)

    private enum CodingKeys: String, CodingKey {
        case id, transactionId, amountMinor, currencyCode, currencyScale, direction, confidenceLevel, occurredAt
    }

    /// Custom `Decodable` so events persisted before `currencyScale` existed still decode: an absent
    /// scale falls back to the code table (`Currency(code:)`), matching the prior behavior for those
    /// older records while new events carry the transaction's real scale.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.transactionId = try container.decode(UUID.self, forKey: .transactionId)
        self.amountMinor = try container.decode(Int64.self, forKey: .amountMinor)
        let code = try container.decode(String.self, forKey: .currencyCode)
        self.currencyCode = code
        self.currencyScale = try container.decodeIfPresent(Int.self, forKey: .currencyScale)
            ?? Currency(code: code).minorUnitScale
        self.direction = try container.decode(TransactionDirection.self, forKey: .direction)
        self.confidenceLevel = try container.decode(ConfidenceLevel.self, forKey: .confidenceLevel)
        self.occurredAt = try container.decode(Date.self, forKey: .occurredAt)
    }
}

/// Persists the most-recent landed events on device (UserDefaults, JSON), capped to a small ring so it
/// never grows unbounded. The Shortcuts automation reads the latest via `TransactionLandedIntent`.
/// Both the foreground UI and the background ingestion path write here, so an automation sees events
/// regardless of which path ingested the transaction. Deterministic, offline; nothing leaves the device.
@MainActor
public final class TransactionLandedEventStore: ObservableObject {

    @Published public private(set) var events: [TransactionLandedEvent]

    private var slot: DefaultsJSON.Slot<[TransactionLandedEvent]>
    private var defaults: UserDefaults { slot.defaults }
    nonisolated public static let storageKey = "ghawazi.landedEvents"
    /// Whether the user has opted this automation hook on (advanced Settings). Default OFF — emitting
    /// is only worth the write when an automation actually consumes it.
    nonisolated public static let enabledKey = "ghawazi.landedEvents.enabled"
    /// Keep at most this many events.
    nonisolated public static let ringSize = 50
    /// Serializes the `emit` read-modify-write so the foreground UI and background ingestion path can't
    /// interleave their `load → insert → trim → set` and lose an event (last-write-wins over a stale
    /// read). A plain `NSLock` is enough — the critical section is a single UserDefaults round-trip.
    nonisolated private static let emitLock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.events = slot.value ?? []
    }

    public var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
            guard defaults.object(forKey: Self.enabledKey) as? Bool == newValue else {
                DefaultsJSON.report(DefaultsJSON.Failure.writeDenied, key: Self.enabledKey)
                return
            }
            objectWillChange.send()
        }
    }

    /// The most recent event, or nil. Surfaced to the automation layer.
    public var latest: TransactionLandedEvent? { events.first }

    @discardableResult
    public func clear() -> Bool {
        // Reject an intervening background event rather than clearing an unseen revision.
        Self.emitLock.lock()
        let saved = slot.save(nil)
        Self.emitLock.unlock()
        guard saved else { return false }
        events = []
        return true
    }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload() else { return false }
        events = slot.value ?? []
        return true
    }

    // MARK: - Nonisolated emit (background ingestion + foreground)

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [TransactionLandedEvent] {
        open(defaults).value ?? []
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[TransactionLandedEvent]> {
        DefaultsJSON.Slot(storageKey, in: defaults) { events in
            guard events.count <= ringSize,
                  events.allSatisfy({ Currency.scaleRange.contains($0.currencyScale) }) else {
                throw DefaultsJSON.Failure.incompatible
            }
        }
    }

    nonisolated public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// Record one landed event WITHOUT a live instance — the least-invasive wiring for the background
    /// `IngestionService` save path. No-op when the hook is disabled. Newest first, ring-capped. Thread-
    /// safe: the `load → insert → trim → set` sequence runs under `emitLock`, so concurrent foreground +
    /// background writers can't interleave and drop an event (ING-27).
    @discardableResult
    nonisolated public static func emit(_ event: TransactionLandedEvent, defaults: UserDefaults = .standard) -> Bool {
        guard isEnabled(defaults: defaults) else { return false }
        emitLock.lock()
        defer { emitLock.unlock() }
        var slot = open(defaults)
        guard slot.failure == nil else { return false }
        var events = slot.value ?? []
        events.insert(event, at: 0)
        if events.count > ringSize { events = Array(events.prefix(ringSize)) }
        return slot.save(events)
    }

    /// Convenience: emit from a just-saved transaction.
    @discardableResult
    nonisolated public static func emit(transaction: Transaction, at date: Date = Date(),
                                        defaults: UserDefaults = .standard) -> Bool {
        emit(TransactionLandedEvent(transaction: transaction, occurredAt: date), defaults: defaults)
    }
}
