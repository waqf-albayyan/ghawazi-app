// Privacy-respecting metrics: parsing accuracy, crash rate, and confidence-quality ratio.
//
// v0.11.2-alpha. During the private TestFlight (Stage 11) we need to *observe* how well the
// deterministic parser is doing in the wild, how stable the app is, and whether the confidence model
// is trustworthy — WITHOUT collecting anything sensitive.
//
// PRIVACY POSTURE (matches PROJECT_DESCRIPTION's trust pillar)
//  • **Counts only.** Telemetry stores integer counters — never message text, amounts, merchants,
//    accounts, dates, or any identifier. The snapshot type literally cannot hold PII.
//  • **Opt-in.** Disabled by default; every `record*` call is a no-op until the user enables it.
//  • **Local.** Counters live in UserDefaults; nothing leaves the device *here*. The separately-consented
//    upload of the counts-only `snapshot()` lives in `TelemetryUploader` (A6), gated on this same opt-in.
//
// WHAT IT MEASURES
//  • **Parsing accuracy (field proxy).** True accuracy is measured offline against the fixture corpus
//    (see docs/parsing-accuracy.md) — in the field there is no ground truth. So we proxy it with the
//    *recognition rate* (did we parse it at all) and the *correction rate* (did the user fix a stored
//    parse). `fieldAccuracyEstimate = 1 − correctionRate`.
//  • **Crash rate.** Crashes per session, via a persisted "clean exit" flag — no third-party SDK.
//  • **Confidence-quality ratio.** Of HIGH-confidence parses, the fraction the user did NOT correct.
//    A trustworthy "accept quietly" band keeps this near 1.
import Foundation

// MARK: - Snapshot (counts only — the whole privacy surface)

/// An immutable copy of the counters. `Codable` so a consented uploader could serialize it later;
/// every field is a non-negative count, so this can never carry personal data.
public struct TelemetrySnapshot: Codable, Equatable, Sendable {
    public var messagesRecognized = 0     // parser produced a transaction
    public var messagesUnrecognized = 0   // parser returned nil (unknown sender / OTP / non-transaction)
    public var knownSenderUnparsed = 0    // drift: a KNOWN bank's message we couldn't parse (⊆ unrecognized)
    public var duplicatesSkipped = 0      // re-forwarded / already ingested
    public var storedHigh = 0
    public var storedMedium = 0
    public var storedLow = 0
    public var correctedHigh = 0          // user edited a parse that had been HIGH confidence
    public var correctedMedium = 0
    public var correctedLow = 0
    public var sessions = 0
    public var crashes = 0

    public init() {}

    /// SEC-144 — **compile-time PII guard.** Binding every stored property into an `[Int]` literal makes
    /// the file fail to compile if any field is ever changed to a non-`Int` type (e.g. a `String` merchant
    /// or a `Date`). This is the whole privacy surface of telemetry: the snapshot can *only* ever hold
    /// integer counters, so it can never carry message text, amounts, identifiers, or any personal data.
    /// Never called at runtime — its sole purpose is to be type-checked. Keep this list in sync with the
    /// stored properties above; a new field must be an `Int` counter and appear here, or the build breaks.
    private static func _integerCountersOnly(_ s: TelemetrySnapshot) {
        let _: [Int] = [
            s.messagesRecognized, s.messagesUnrecognized, s.knownSenderUnparsed, s.duplicatesSkipped,
            s.storedHigh, s.storedMedium, s.storedLow,
            s.correctedHigh, s.correctedMedium, s.correctedLow,
            s.sessions, s.crashes,
        ]
    }

    public var totalMessages: Int { messagesRecognized + messagesUnrecognized }
    public var totalStored: Int { storedHigh + storedMedium + storedLow }
    public var totalCorrected: Int { correctedHigh + correctedMedium + correctedLow }

    public var metrics: TelemetryMetrics { TelemetryMetrics(self) }

    /// A short, PII-free summary suitable for a debug screen or log line.
    public func report() -> String {
        let m = metrics
        func pct(_ v: Double?) -> String { v.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a" }
        return """
        Ghawazi telemetry (privacy-respecting — counts only):
          messages:             \(totalMessages)  (recognized \(messagesRecognized), unrecognized \(messagesUnrecognized), dupes \(duplicatesSkipped))
          recognition rate:     \(pct(m.recognitionRate))
          field-accuracy est.:  \(pct(m.fieldAccuracyEstimate))  (1 − corrections/stored; n=\(totalStored))
          confidence quality:   \(pct(m.confidenceQuality))  (high-confidence accepted; n=\(storedHigh))
          drift (known→unread): \(knownSenderUnparsed)  (\(pct(m.driftRate)) of messages)
          sessions / crashes:   \(sessions) / \(crashes)
          crash rate:           \(pct(m.crashRate))  (SEC-153: SDK-free proxy — a foreground force-quit also counts here, so a nonzero value is not necessarily instability)
        """
    }
}

// MARK: - Metrics (pure, derived from a snapshot)

/// The three Stage-11 metrics (plus the supporting recognition rate), each `nil` when there is no
/// denominator yet so a fresh install never reports a misleading 0/0.
public struct TelemetryMetrics: Equatable, Sendable {
    /// Of messages handed to the parser, the fraction it recognised.
    public let recognitionRate: Double?
    /// Of stored parses, the fraction the user later corrected (a wrong-parse proxy).
    public let correctionRate: Double?
    /// Field accuracy estimate = 1 − correctionRate. A proxy, not ground truth.
    public let fieldAccuracyEstimate: Double?
    /// Crashes per session.
    public let crashRate: Double?
    /// Of HIGH-confidence parses, the fraction accepted (not corrected). Near 1 ⇒ "accept quietly"
    /// is trustworthy; a low value means the high band is over-confident.
    public let confidenceQuality: Double?
    /// Of all messages seen, the fraction that were **drift** — a known bank's message we couldn't
    /// parse. Elevated drift is the pilot's cue to re-tune templates against real samples (v0.12.2).
    public let driftRate: Double?

    public init(_ s: TelemetrySnapshot) {
        recognitionRate = Self.ratio(s.messagesRecognized, s.totalMessages)
        let correction = Self.ratio(s.totalCorrected, s.totalStored)
        correctionRate = correction
        fieldAccuracyEstimate = correction.map { 1 - $0 }
        crashRate = Self.ratio(s.crashes, s.sessions)
        confidenceQuality = s.storedHigh == 0
            ? nil
            : Double(s.storedHigh - s.correctedHigh) / Double(s.storedHigh)
        driftRate = Self.ratio(s.knownSenderUnparsed, s.totalMessages)
    }

    private static func ratio(_ num: Int, _ den: Int) -> Double? {
        den == 0 ? nil : Double(num) / Double(den)
    }
}

// MARK: - Recorder

/// Records the counters and detects crashes. `@unchecked Sendable`: its only state is a `UserDefaults`
/// (thread-safe) guarded by a lock for read-modify-write increments, so it is safe to share across the
/// UI and the background ingestion path (both point at the same suite → one shared tally).
public final class Telemetry: @unchecked Sendable {

    public static let enabledKey = "ghawazi.telemetry.enabled"
    private static let dirtyKey = "ghawazi.telemetry.sessionDirty"
    private static let prefix = "ghawazi.telemetry."

    private enum Counter: String, CaseIterable {
        case messagesRecognized, messagesUnrecognized, knownSenderUnparsed, duplicatesSkipped
        case storedHigh, storedMedium, storedLow
        case correctedHigh, correctedMedium, correctedLow
        case sessions, crashes
        var key: String { Telemetry.prefix + rawValue }
    }

    private let defaults: UserDefaults
    private let lock = NSLock()

    /// SEC-151 — **decoy (duress) hard-gate.** Returns `true` while the app is displaying the isolated
    /// decoy scope (a `.duress` PIN unlock, see `DecoyScope`/`RootTabView`). Coerced-unlock activity must
    /// never be recorded or later uploaded, so this closure gates every capture path and the upload-consent
    /// property to a hard no-op — regardless of the user's telemetry opt-in. It reads external shell state
    /// so entering/leaving the decoy flips it live without reconstructing `Telemetry`. Defaults to
    /// `{ false }` to stay source-compatible with call sites that don't (yet) thread the decoy signal; the
    /// host shell injects the live signal so no counters accrue and no snapshot ships under duress.
    private let decoyActive: @Sendable () -> Bool

    public init(defaults: UserDefaults = .standard,
                decoyActive: @escaping @Sendable () -> Bool = { false }) {
        self.defaults = defaults
        self.decoyActive = decoyActive
    }

    // MARK: Opt-in

    /// Telemetry is OFF until the user explicitly enables it (privacy-first).
    public var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }

    /// SEC-151 — whether recording/upload is permitted right now: the opt-in must be on AND the decoy scope
    /// must NOT be active. Kept distinct from `isEnabled` (the persisted user preference the Settings toggle
    /// reflects) so activating the decoy suppresses capture WITHOUT wiping the real tally or flipping the
    /// stored opt-in — `setEnabled(false)`'s consent-off `reset()` must not fire merely because a coercer
    /// unlocked the decoy. Every capture path and `uploadConsentGranted` funnel through this.
    private var captureActive: Bool { isEnabled && !decoyActive() }

    /// Set the opt-in flag. **SH-044: consent-off means data-gone.** Turning telemetry OFF mid-run also
    /// `reset()`s every persisted counter and the session/crash dirty flag, so withdrawing consent wipes
    /// the local tally immediately rather than leaving stale counts until the next clean exit or a full
    /// account wipe. (Previously `setEnabled(false)` only flipped the flag; the counters survived.)
    /// Idempotent: disabling when already disabled just re-clears (already-empty) state.
    public func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: Self.enabledKey)
        if !on { reset() }
    }

    // MARK: Upload consent (AC-082 — local/opt-in posture, no upload without live consent)

    /// Whether the *upload* of the counts-only snapshot is permitted right now. Identical to `isEnabled`
    /// today (the single telemetry opt-in gates both local recording and the consented upload), but named
    /// distinctly so the upload path (`TelemetryUploader` / `AppEnvironment.uploadTelemetryIfNeeded`) reads
    /// as an explicit consent check rather than reusing the recording flag by coincidence. If a future
    /// build ever splits "record locally" from "share diagnostics", this is the property the uploader must
    /// honour — and the App Privacy label / `PrivacyInfo.xcprivacy` manifest must then add Diagnostics/Usage
    /// Data (AC-002/AC-080). As long as this stays gated on the opt-in (default OFF), the shipped build
    /// uploads nothing without explicit, withdrawable consent and the existing label holds.
    ///
    /// SEC-151: also forced OFF while the decoy scope is active (`captureActive`), so a coerced-unlock
    /// session can never serialize or ship a snapshot even if a real tally already existed.
    public var uploadConsentGranted: Bool { captureActive }

    /// A snapshot to upload, or `nil` when upload consent is not currently granted. Defense-in-depth for
    /// AC-082: even if a caller forgets to gate on consent, this returns `nil` while disabled, so the
    /// counts-only body can never be serialized for transport without live consent. Local `snapshot()`
    /// (for a debug screen) is unchanged and still returns the zeroed snapshot when disabled.
    public func snapshotForUpload() -> TelemetrySnapshot? {
        guard uploadConsentGranted else { return nil }
        return snapshot()
    }

    // MARK: Recording (all no-ops while disabled)

    public func recordParse(recognized: Bool) {
        increment(recognized ? .messagesRecognized : .messagesUnrecognized)
    }

    /// Record **drift**: a message from a KNOWN bank sender that we failed to parse. Counted in
    /// addition to the `.unrecognized` tally (it is a subset), so the pilot can see how much of the
    /// unparsed traffic is real-bank format drift versus genuine non-bank messages.
    public func recordKnownSenderUnparsed() {
        increment(.knownSenderUnparsed)
    }

    /// Record that a parsed transaction was stored, bucketed by its confidence band.
    public func recordStored(confidence level: ConfidenceLevel) {
        increment(storedCounter(level))
    }

    /// Record that the user corrected a stored transaction, bucketed by the parse's ORIGINAL
    /// confidence (so we learn whether the confidence model predicted the miss).
    public func recordCorrection(originalConfidence level: ConfidenceLevel) {
        increment(correctedCounter(level))
    }

    /// Map an ingestion outcome to the right counters in one call — the intake choke point.
    public func record(ingestion outcome: IngestionService.Outcome) {
        record(ingestion: [outcome])
    }

    /// Batch variant (PERF-29): map a burst of ingestion outcomes to their counter deltas, then
    /// apply them all under a SINGLE lock acquisition and a single read-modify-write per counter.
    ///
    /// A CSV import or a flood of forwarded messages bumps up to two counters per row; recording
    /// them one-at-a-time pays a lock + two `UserDefaults` read-modify-writes per row. Coalescing the
    /// whole burst into one `[Counter: Int]` delta map and flushing once collapses that to a single
    /// lock and one write per distinct counter — far less synchronization and plist churn on the hot
    /// ingestion path. A no-op while telemetry is disabled (same as the per-call recorders).
    public func record(ingestion outcomes: [IngestionService.Outcome]) {
        guard captureActive, !outcomes.isEmpty else { return }   // SEC-151: no-op under decoy
        var deltas: [Counter: Int] = [:]
        for outcome in outcomes {
            switch outcome {
            case .stored(let tx), .storedForReview(let tx, _):
                deltas[.messagesRecognized, default: 0] += 1
                deltas[storedCounter(tx.confidence.level), default: 0] += 1
            case .duplicate:
                deltas[.duplicatesSkipped, default: 0] += 1
            case .unrecognized:
                deltas[.messagesUnrecognized, default: 0] += 1
            }
        }
        apply(deltas)
    }

    // MARK: Sessions & crash detection

    /// Call once per launch. Counts a session and detects a crash: if the previous session never
    /// reached `endSessionCleanly()`, the persisted "dirty" flag is still set, so we count a crash.
    /// (Force-quitting from the foreground is rare and counts as a crash — a standard limitation of
    /// SDK-free crash proxies; backgrounding first avoids it.)
    ///
    /// SEC-159 — **crash detection is counts-only and captures NOTHING sensitive.** There is no
    /// third-party crash-report provider (no Crashlytics/Sentry/Bugsnag, no MetricKit diagnostic, no
    /// signal/exception handler) anywhere in the app, so no stack, no message text, no amounts, and no
    /// Keychain contents are ever captured or transmitted. The only crash signal is the boolean dirty
    /// flag here plus the integer `crashes` counter, and the whole telemetry surface is the counts-only
    /// `TelemetrySnapshot` (enforced PII-free at compile time by SEC-144's `_integerCountersOnly`). If a
    /// real crash-report SDK is ever added, it MUST scrub raw messages/amounts/Keychain before send.
    public func beginSession() {
        guard captureActive else { return }   // SEC-151: no session/crash counting under decoy
        lock.lock(); defer { lock.unlock() }
        if defaults.bool(forKey: Self.dirtyKey) { rawIncrement(.crashes) }
        defaults.set(true, forKey: Self.dirtyKey)
        rawIncrement(.sessions)
    }

    /// Mark a clean exit (call when the app backgrounds). Clears the dirty flag even when telemetry is
    /// disabled, so enabling it mid-run can't inherit a stale flag and fabricate a crash.
    public func endSessionCleanly() {
        lock.lock(); defer { lock.unlock() }
        defaults.set(false, forKey: Self.dirtyKey)
    }

    // MARK: Observe

    public func snapshot() -> TelemetrySnapshot {
        lock.lock(); defer { lock.unlock() }
        var s = TelemetrySnapshot()
        s.messagesRecognized   = read(.messagesRecognized)
        s.messagesUnrecognized = read(.messagesUnrecognized)
        s.knownSenderUnparsed  = read(.knownSenderUnparsed)
        s.duplicatesSkipped    = read(.duplicatesSkipped)
        s.storedHigh           = read(.storedHigh)
        s.storedMedium         = read(.storedMedium)
        s.storedLow            = read(.storedLow)
        s.correctedHigh        = read(.correctedHigh)
        s.correctedMedium      = read(.correctedMedium)
        s.correctedLow         = read(.correctedLow)
        s.sessions             = read(.sessions)
        s.crashes              = read(.crashes)
        return s
    }

    public func metrics() -> TelemetryMetrics { snapshot().metrics }

    /// Clear every counter and the dirty flag (e.g. a "reset metrics" debug action). Leaves the
    /// enabled preference untouched.
    public func reset() {
        lock.lock(); defer { lock.unlock() }
        for counter in Counter.allCases { defaults.removeObject(forKey: counter.key) }
        defaults.removeObject(forKey: Self.dirtyKey)
    }

    // MARK: Internals

    private func storedCounter(_ level: ConfidenceLevel) -> Counter {
        switch level {
        case .high:   return .storedHigh
        case .medium: return .storedMedium
        case .low:    return .storedLow
        }
    }
    private func correctedCounter(_ level: ConfidenceLevel) -> Counter {
        switch level {
        case .high:   return .correctedHigh
        case .medium: return .correctedMedium
        case .low:    return .correctedLow
        }
    }

    private func increment(_ counter: Counter) {
        guard captureActive else { return }   // SEC-151: no-op under decoy
        lock.lock(); defer { lock.unlock() }
        rawIncrement(counter)
    }

    /// Apply a batch of counter deltas under one lock acquisition: one read-modify-write per distinct
    /// counter instead of one per event (PERF-29). Caller has already gated on `isEnabled`.
    private func apply(_ deltas: [Counter: Int]) {
        guard !deltas.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        for (counter, delta) in deltas where delta != 0 {
            defaults.set(defaults.integer(forKey: counter.key) + delta, forKey: counter.key)
        }
    }

    /// Caller must hold `lock`.
    private func rawIncrement(_ counter: Counter) {
        defaults.set(defaults.integer(forKey: counter.key) + 1, forKey: counter.key)
    }

    private func read(_ counter: Counter) -> Int { defaults.integer(forKey: counter.key) }
}
