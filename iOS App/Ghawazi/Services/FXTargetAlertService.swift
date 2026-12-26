// FX-rate target alert: tell the user when a pair crosses a rate they're watching.
import Foundation

/// A rate the user is watching: "alert me when 1 `base` is worth `target` `quote` or better".
///
/// `direction` says which side of the target matters — someone buying `quote` wants the rate to RISE
/// (more quote per base); someone selling wants it to FALL. Stored as integer micros (rate × 1e6) so the
/// crossing test is exact integer comparison, never `Double`. Offline-first: evaluated against whatever
/// rate the user last entered or refreshed.
public struct FXTargetAlert: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let base: String
    public let quote: String
    /// Target rate × 1e6.
    public let targetMicros: Int64
    public let direction: Direction
    public var isEnabled: Bool
    /// Set when the alert last fired, so the UI can show "triggered" and avoid re-nagging until reset.
    public var lastTriggeredAt: Date?
    public let createdAt: Date

    public enum Direction: String, Codable, Sendable {
        /// Fire when the live rate is at or ABOVE the target (good for buying `quote`).
        case atOrAbove
        /// Fire when the live rate is at or BELOW the target (good for selling `quote`).
        case atOrBelow
    }

    public init(
        id: UUID = UUID(),
        base: String,
        quote: String,
        targetMicros: Int64,
        direction: Direction,
        isEnabled: Bool = true,
        lastTriggeredAt: Date? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.base = base.uppercased()
        self.quote = quote.uppercased()
        self.targetMicros = targetMicros
        self.direction = direction
        self.isEnabled = isEnabled
        self.lastTriggeredAt = lastTriggeredAt
        self.createdAt = createdAt
    }

    public var pairKey: String { "\(base)/\(quote)" }
    public var targetRate: Double { Double(targetMicros) / Double(ExchangeRate.microsPerUnit) }

    /// Build from a decimal target string; returns `nil` for malformed/non-positive input.
    public init?(base: String, quote: String, decimalTarget: String, direction: Direction, createdAt: Date = Date()) {
        guard let micros = ExchangeRate.parseMicros(decimalTarget), micros > 0 else { return nil }
        self.init(id: UUID(), base: base, quote: quote, targetMicros: micros, direction: direction, createdAt: createdAt)
    }

    /// Whether `rateMicros` satisfies this alert's condition.
    public func isMet(by rateMicros: Int64) -> Bool {
        switch direction {
        case .atOrAbove: return rateMicros >= targetMicros
        case .atOrBelow: return rateMicros <= targetMicros
        }
    }

    /// FX-06: re-arm / hysteresis. An alert that already fired (`lastTriggeredAt != nil`) must NOT
    /// re-fire while the rate stays continuously on the met side — that is what caused duplicate
    /// notifications on every evaluation pass. It re-arms only once the rate crosses back to the
    /// unmet side (`isMet == false`), at which point `lastTriggeredAt` should be cleared (see
    /// `reArmed(by:)`). Returns whether this alert should raise a *fresh* notification for `rateMicros`.
    public func shouldNotify(for rateMicros: Int64) -> Bool {
        guard isEnabled, isMet(by: rateMicros) else { return false }
        return lastTriggeredAt == nil   // already-triggered + still met ⇒ suppressed until re-armed
    }

    /// FX-06: returns a copy re-armed when the rate has crossed back to the unmet side, clearing
    /// `lastTriggeredAt` so a subsequent crossing can notify again. No-op when still met or never fired.
    public func reArmed(by rateMicros: Int64) -> FXTargetAlert {
        guard lastTriggeredAt != nil, !isMet(by: rateMicros) else { return self }
        var copy = self
        copy.lastTriggeredAt = nil
        return copy
    }
}

/// Evaluates target alerts against the FX book. Pure & Sendable — the host decides whether to actually
/// post a local notification (deferred capability, see deferReason); this only decides WHICH alerts are
/// currently met, so the decision is unit-testable with no UNUserNotificationCenter.
public struct FXTargetAlertService: Sendable {

    public init() {}

    /// The subset of `alerts` that are enabled and should raise a *fresh* notification for the freshest
    /// rate in `book` (using `resolvedRate` so an inverse-only pair still evaluates). Each result carries
    /// the rate that met it.
    ///
    /// FX-06: uses `shouldNotify` (re-arm/hysteresis) rather than raw `isMet`, so an alert that already
    /// fired and remains continuously met is suppressed until it re-arms — no more per-pass re-nagging.
    /// The host is expected to stamp `lastTriggeredAt` when it acts on a returned alert, and to re-arm
    /// (`reArmed(by:)`) when the rate crosses back. For a single call that maintains this state
    /// automatically (recommended), use `evaluate(alerts:book:now:)` below.
    public func met(alerts: [FXTargetAlert], book: FXRateBook, now: Date = Date()) -> [TriggeredAlert] {
        var out: [TriggeredAlert] = []
        for alert in alerts where alert.isEnabled {
            guard let rate = book.resolvedRate(base: alert.base, quote: alert.quote, asOf: now) else { continue }
            if alert.shouldNotify(for: rate.rateMicros) {
                out.append(TriggeredAlert(alert: alert, rate: rate))
            }
        }
        return out
    }

    /// FX-06: single-call evaluation that also maintains re-arm state, so the host can't forget to
    /// stamp/reset. Returns the freshly-triggered alerts *and* an updated `alerts` array with
    /// `lastTriggeredAt` stamped on those that fired now and cleared on those that crossed back to the
    /// unmet side. The host should persist `updatedAlerts` and notify only for `triggered`.
    ///
    /// Because state is threaded through the alert array (not per-launch), an alert fires once per
    /// crossing: it will not re-fire until the rate leaves and re-enters the met side.
    public func evaluate(
        alerts: [FXTargetAlert],
        book: FXRateBook,
        now: Date = Date()
    ) -> (triggered: [TriggeredAlert], updatedAlerts: [FXTargetAlert]) {
        var triggered: [TriggeredAlert] = []
        var updated: [FXTargetAlert] = []
        updated.reserveCapacity(alerts.count)
        for alert in alerts {
            guard alert.isEnabled,
                  let rate = book.resolvedRate(base: alert.base, quote: alert.quote, asOf: now) else {
                updated.append(alert)
                continue
            }
            if alert.shouldNotify(for: rate.rateMicros) {
                var fired = alert
                fired.lastTriggeredAt = now          // arm: suppress until the rate re-crosses
                updated.append(fired)
                triggered.append(TriggeredAlert(alert: fired, rate: rate))
            } else {
                updated.append(alert.reArmed(by: rate.rateMicros))   // clear once back on the unmet side
            }
        }
        return (triggered, updated)
    }

    public struct TriggeredAlert: Hashable, Sendable, Identifiable {
        public let alert: FXTargetAlert
        public let rate: ExchangeRate
        public var id: UUID { alert.id }
    }
}

/// UserDefaults persistence for the user's watch list (mirrors `FXRateStore`).
public enum FXTargetAlertStore {
    public static let defaultsKey = "ghawazi.fxTargetAlerts"

    public static func load(defaults: UserDefaults = .standard) -> [FXTargetAlert] {
        guard let data = defaults.data(forKey: defaultsKey),
              let alerts = try? JSONDecoder().decode([FXTargetAlert].self, from: data) else { return [] }
        return alerts
    }

    public static func save(_ alerts: [FXTargetAlert], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(alerts) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}
