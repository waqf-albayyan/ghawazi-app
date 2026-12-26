// SEC-281 — Auditable, individually-revocable consent ledger.
//
// The app's privacy toggles (cloud AI, telemetry, maps enrichment, raw-message retention, cloud sync)
// each live in their own subsystem behind a dedicated `UserDefaults` flag. That is correct for *reading*
// consent at the point of use, but it leaves the user with no single, auditable place to see WHAT they
// have consented to, WHEN each grant/revocation happened, and to revoke any one of them INDEPENDENTLY.
//
// `ConsentLedger` is that single surface. It does not invent a parallel consent state: every kind maps to
// the SAME canonical `UserDefaults` key the governing subsystem already reads, so a revoke here flips the
// exact flag `CloudAIClient`/`Telemetry`/`DriftCapture`/maps enrichment/sync check — the revocation is real
// and effective without any of those subsystems needing to know the ledger exists. On top of that it keeps
// an append-only, on-device audit trail of grant/revoke events with timestamps.
//
// PRIVACY POSTURE (matches PROJECT_DESCRIPTION's trust pillar)
//  • **Consent state only.** An event is `(kind, granted, at)` — a stable enum case, a boolean, and a
//    timestamp. It cannot hold message text, amounts, merchants, accounts, or any identifier.
//  • **Offline-first.** State and trail live in `UserDefaults`; nothing here ever touches the network.
//  • **Individually revocable.** Each kind is granted/revoked on its own; there is no all-or-nothing gate.
import Foundation

// MARK: - Consent kinds

/// The distinct things a user can consent to, each mapping to the canonical flag its subsystem reads.
/// `rawValue` is the stable audit-trail identity — never rename a case's raw value (it would orphan the
/// recorded history); add new cases instead.
public enum ConsentKind: String, CaseIterable, Codable, Sendable {
    /// Off-device cloud AI (send merchant/amount to the AI edge functions). SEC-12.
    case ai
    /// Diagnostics/usage telemetry (counts-only local recording + consented upload).
    case telemetry
    /// Maps/location enrichment of transactions.
    case maps
    /// Retaining raw bank-message text ON THIS DEVICE so the parser can self-heal from drift.
    ///
    /// Despite the raw value, this is **device-local retention, not sharing** — it governs
    /// `DriftCapture.retainRawMessagesKey`. The raw value is the persisted audit-trail identity and can
    /// never be renamed without orphaning recorded history, so the misleading spelling stays; the UI copy
    /// ("Keep raw messages") and this comment carry the real meaning. For the genuinely off-device
    /// template/pattern share, see `.templateShare` below.
    case trainingShare
    /// Cloud sync of the encrypted ledger across the user's devices.
    case cloudSync
    /// SEC-282 — the "Help improve Ghawazi" share: anonymized parsing **templates/patterns** uploaded to
    /// the `share-template` function (`TrainingShareService`), and the server-authoritative
    /// `profiles.improve_opt_in` flag that keeps a forwarded email's anonymized STRUCTURE after parsing.
    ///
    /// This is a DISTINCT consent from `.trainingShare`: that one is device-local retention, this one is
    /// actual egress. They previously collapsed onto the same key, so the consent dashboard governed a
    /// different setting than its label implied while the share flag itself was invisible and unledgered.
    case templateShare

    /// The canonical `UserDefaults` key the governing subsystem reads for this consent. Revoking through
    /// the ledger writes this key, so the subsystem's own gate sees the change with no coupling to here.
    public var defaultsKey: String {
        switch self {
        case .ai:            return "ghawazi.aiCloudConsent"              // CloudAIClient (SEC-12)
        case .telemetry:     return "ghawazi.telemetry.enabled"          // Telemetry.enabledKey
        case .maps:          return "ghawazi.mapsEnrichment"             // FeatureFlags.mapsEnrichment
        case .trainingShare: return "ghawazi.privacy.retainRawMessages"  // DriftCapture.retainRawMessagesKey
        case .cloudSync:     return "ghawazi.sync.cloudConsent"          // ledger-owned; sync reads it too
        case .templateShare: return "ghawazi.shareTrainingData"          // FeatureFlags.shareTrainingDataKey
        }
    }

    /// The effective consent when the key has never been written. Everything is opt-IN (default `false`),
    /// with one opt-OUT exception:
    ///  • `.trainingShare` — raw-message retention, mirroring `DriftCapture.isConsented`'s "absent ⇒
    ///    retained" rule. Device-local, never uploaded.
    ///  • `.templateShare` — "Help improve Ghawazi" — FIX-3(b)/(d): this is the coordinated flip the
    ///    header note anticipated. `FeatureFlags.shareTrainingData`'s shipped default moved from `true`
    ///    to `false` because default-ON contradicted the product's opt-in privacy claim (the "What
    ///    leaves my phone" screen advertised an egress row the user never actually agreed to). This value
    ///    MUST keep tracking that flag — see `testTemplateShareDefaultMatchesFeatureFlag` — or the consent
    ///    dashboard shows a state the governing subsystem doesn't actually hold.
    public var defaultGranted: Bool {
        switch self {
        case .trainingShare: return true
        case .templateShare, .ai, .telemetry, .maps, .cloudSync: return false
        }
    }
}

// MARK: - Audit event

/// One entry in the append-only trail: which consent, granted or revoked, and when. `Codable` so the
/// trail persists; deliberately carries nothing beyond consent state (no PII surface).
public struct ConsentEvent: Codable, Equatable, Sendable {
    public let kind: ConsentKind
    public let granted: Bool
    public let at: Date

    public init(kind: ConsentKind, granted: Bool, at: Date) {
        self.kind = kind
        self.granted = granted
        self.at = at
    }
}

// MARK: - Ledger

/// Records and governs per-consent state with an on-device audit trail. `@unchecked Sendable`: its only
/// state is a `UserDefaults` (thread-safe) guarded by a lock for the read-modify-write on the trail, so it
/// is safe to share across the UI and any background consent check.
public final class ConsentLedger: @unchecked Sendable {

    /// The append-only trail lives under one key as a JSON array, newest last.
    private static let trailKey = "ghawazi.consent.auditTrail"

    /// Cap on retained events so a user who toggles repeatedly can never grow the trail without bound.
    /// The most recent `maxEvents` are kept; older ones are pruned. Ample for a real audit history.
    private static let maxEvents = 500

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let now: @Sendable () -> Date

    public init(defaults: UserDefaults = .standard,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    // MARK: State

    /// Whether `kind` is currently granted. Reads the canonical governing key, honoring the opt-in/opt-out
    /// default when the key has never been written.
    public func isGranted(_ kind: ConsentKind) -> Bool {
        defaults.object(forKey: kind.defaultsKey) == nil
            ? kind.defaultGranted
            : defaults.bool(forKey: kind.defaultsKey)
    }

    /// A read-only view of every consent's current state.
    public func snapshot() -> [ConsentKind: Bool] {
        var out: [ConsentKind: Bool] = [:]
        for kind in ConsentKind.allCases { out[kind] = isGranted(kind) }
        return out
    }

    /// Grant or revoke one consent, independently of all others. Writes the canonical governing key (so the
    /// owning subsystem's gate honors it immediately) and appends a timestamped audit event — but ONLY when
    /// the effective state actually changes, so the trail records real transitions rather than idempotent
    /// re-taps of an already-on/already-off toggle.
    public func setGranted(_ kind: ConsentKind, _ granted: Bool) {
        lock.lock(); defer { lock.unlock() }
        let current = isGranted(kind)
        defaults.set(granted, forKey: kind.defaultsKey)
        guard current != granted else { return }
        append(ConsentEvent(kind: kind, granted: granted, at: now()))
    }

    /// Record a consent change that the owning subsystem's OWN control already wrote to `defaultsKey`.
    ///
    /// Some consents are surfaced by an `@AppStorage`-backed toggle that writes the canonical key directly
    /// (e.g. "Help improve Ghawazi" → `FeatureFlags.shareTrainingData`). By the time such a toggle's
    /// `onChange` fires, `isGranted` already returns the NEW value, so `setGranted` would observe no
    /// transition and silently drop the audit event — the toggle would stay unledgered. This compares
    /// against the last *recorded* state instead (falling back to `defaultGranted` when the trail is
    /// empty), so an externally-written flip is recorded exactly once and a re-tap that lands on the same
    /// value is not duplicated.
    ///
    /// The key is re-written for idempotence: if a caller invokes this WITHOUT having written it, the
    /// ledger still leaves state and trail agreeing.
    ///
    /// The "already recorded?" comparison is against the last TRAIL entry, not `kind.defaultGranted`: a
    /// trail with no prior entry for `kind` is "never recorded", not "recorded at the default", so the
    /// very first external change is always logged even when it happens to match the default — only a
    /// later call repeating an already-LOGGED value is deduplicated.
    public func recordExternalChange(_ kind: ConsentKind, _ granted: Bool) {
        lock.lock(); defer { lock.unlock() }
        let lastRecorded = readTrail().last { $0.kind == kind }?.granted
        defaults.set(granted, forKey: kind.defaultsKey)
        guard lastRecorded != granted else { return }
        append(ConsentEvent(kind: kind, granted: granted, at: now()))
    }

    /// Convenience: grant one consent.
    public func grant(_ kind: ConsentKind) { setGranted(kind, true) }

    /// Convenience: revoke one consent.
    public func revoke(_ kind: ConsentKind) { setGranted(kind, false) }

    // MARK: Audit trail

    /// The full trail, oldest first. Empty on a fresh install (no consent has been changed yet).
    public func allEvents() -> [ConsentEvent] {
        lock.lock(); defer { lock.unlock() }
        return readTrail()
    }

    /// The trail for a single consent, oldest first.
    public func events(for kind: ConsentKind) -> [ConsentEvent] {
        allEvents().filter { $0.kind == kind }
    }

    /// The most recent recorded change for `kind`, or `nil` if it has never been changed from its default.
    public func lastEvent(for kind: ConsentKind) -> ConsentEvent? {
        events(for: kind).last
    }

    /// Erase the recorded history. State (the governing flags) is untouched — this only clears the trail,
    /// e.g. as part of a full account/data wipe. Not exposed as an everyday action.
    public func clearAuditTrail() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: Self.trailKey)
    }

    // MARK: Internals

    /// Caller must hold `lock`.
    private func readTrail() -> [ConsentEvent] {
        guard let data = defaults.data(forKey: Self.trailKey),
              let events = try? JSONDecoder().decode([ConsentEvent].self, from: data)
        else { return [] }
        return events
    }

    /// Caller must hold `lock`. Appends and prunes to the newest `maxEvents`.
    private func append(_ event: ConsentEvent) {
        var events = readTrail()
        events.append(event)
        if events.count > Self.maxEvents {
            events.removeFirst(events.count - Self.maxEvents)
        }
        guard let data = try? JSONEncoder().encode(events) else { return }
        defaults.set(data, forKey: Self.trailKey)
    }
}
