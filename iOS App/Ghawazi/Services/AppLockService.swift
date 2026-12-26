// Face ID re-entry lock when the app is reopened, when enabled.
//
// v0.10.1-alpha. An optional protection: when the user enables it, the app locks every time it leaves
// the foreground and requires Face ID / Touch ID (with device-passcode fallback) before content shows
// again — including on a cold launch. Off by default, so users who never opt in are never prompted.
//
// The biometric call is abstracted behind `BiometricAuthenticator` so the lock state machine is fully
// unit-testable without a device. `LABiometricAuthenticator` is the real LocalAuthentication-backed
// implementation; tests inject a fake. SEC-031: the "enabled" preference persists in the Keychain (so a
// UserDefaults wipe can't clear the lock); it is mirrored to UserDefaults only for legacy compatibility.
import Foundation
import LocalAuthentication
import UIKit   // E-10: UIApplication.protectedDataDidBecomeAvailableNotification

// MARK: - Authenticator abstraction

/// SEC-020: three-way result of probing whether authentication can run *right now*, so the lock can tell
/// a genuinely-unconfigured device (fall open, else the user is stranded) apart from a transient error
/// such as biometry lockout (stay locked — falling open there would silently bypass the lock).
public enum BiometricAvailability: Sendable {
    /// Face ID / Touch ID / passcode can be evaluated now.
    case available
    /// Nothing to authenticate against (no passcode set, biometry not enrolled) — enabling would strand.
    case unavailable
    /// A transient/other error prevented evaluation (e.g. biometry lockout). Treat as "keep locked".
    case error
}

/// Performs the actual biometric/passcode prompt. Abstracted so `AppLockService` can be tested with a
/// deterministic fake (no Secure Enclave, no UI).
public protocol BiometricAuthenticator: Sendable {
    /// Whether the device can evaluate biometrics or the device passcode right now. Used to refuse
    /// enabling the lock on a device with nothing configured (which would lock the user out).
    func canEvaluate() -> Bool
    /// SEC-020: richer probe distinguishing "unavailable" from a transient "error". Defaulted from
    /// `canEvaluate()` so existing fakes keep compiling; the real authenticator inspects the `LAError`.
    func availability() -> BiometricAvailability
    /// SEC-017/018: an opaque fingerprint of the current biometric enrollment (`evaluatedPolicyDomainState`).
    /// Changes when a fingerprint/face is added, removed, or re-enrolled. `nil` when unavailable or on a
    /// passcode-only device. Defaulted to `nil` so fakes without biometrics don't force a re-auth.
    func currentDomainState() -> Data?
    /// Prompt the user and resolve to `true` on success. Never throws — any failure/cancel is `false`.
    func authenticate(reason: String) async -> Bool
}

public extension BiometricAuthenticator {
    func availability() -> BiometricAvailability { canEvaluate() ? .available : .unavailable }
    func currentDomainState() -> Data? { nil }
}

/// Real authenticator backed by `LocalAuthentication`. Uses `.deviceOwnerAuthentication` so the user
/// can fall back to the device passcode when Face ID fails or is unavailable.
public struct LABiometricAuthenticator: BiometricAuthenticator {
    public init() {}

    public func canEvaluate() -> Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    public func availability() -> BiometricAvailability {
        let context = LAContext()
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) { return .available }
        // SEC-020: map the failure. Only a genuinely-unconfigured device counts as `.unavailable`
        // (nothing to auth against); everything else — notably biometry lockout — is a transient
        // `.error` the caller must treat as "keep locked", never "fall open".
        switch LAError.Code(rawValue: error?.code ?? -999) {
        case .passcodeNotSet, .biometryNotEnrolled, .biometryNotAvailable:
            return .unavailable
        default:
            return .error
        }
    }

    public func currentDomainState() -> Data? {
        let context = LAContext()
        // `evaluatedPolicyDomainState` is only populated after a canEvaluatePolicy call, and is only
        // non-nil for the biometrics policy (it tracks the enrolled Face/Touch ID set).
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.evaluatedPolicyDomainState
    }

    public func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        // SH-020: pin the reuse window to 0 so iOS never silently reuses a recent device-unlock and
        // skips the prompt — every reopen forces a fresh Face ID / passcode, honoring the lock's promise.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false   // user cancelled, too many attempts, etc. — stay locked
        }
    }
}

// MARK: - Biometric enrollment baseline (SEC-018)

/// Persists the biometric-enrollment fingerprint baseline across launches. Keychain-backed so a jailbreak
/// can't trivially clear it from the app sandbox, and device-local (never synced). Injectable for tests.
public protocol DomainStateBaselineStore: Sendable {
    func load() -> Data?
    func save(_ state: Data?)
    func clear()
}

/// Keychain-backed baseline store (mirrors `KeychainPINStore`): the raw domain-state blob in a
/// generic-password item, `…WhenUnlockedThisDeviceOnly`, never synced.
public struct KeychainDomainStateStore: DomainStateBaselineStore {
    private let service: String
    private let account: String

    public init(service: String = "net.albayyan.ghawazi.applock", account: String = "biometricDomainState") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false
        ]
    }

    public func load() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return data
    }

    public func save(_ state: Data?) {
        guard let state else { clear(); return }
        let attributes: [String: Any] = [
            kSecValueData as String: state,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    public func clear() { SecItemDelete(baseQuery as CFDictionary) }
}

// MARK: - App-lock enabled flag store (SEC-031)

/// SEC-031: persists the app-lock "enabled" preference. Backed by the Keychain by default so the flag
/// survives a wipe of `UserDefaults` — clearing plaintext defaults must NOT silently drop the lock and
/// hand an attacker an unlocked app. Injectable so the AppLock test suites can supply an in-memory store
/// (they can't be edited to know about the Keychain). `nil` means "never persisted" — the service then
/// migrates any legacy value found in `UserDefaults`.
public protocol AppLockEnabledStore: Sendable {
    func load() -> Bool?
    func save(_ enabled: Bool)
    /// E-10 — must be a protocol REQUIREMENT (not just an extension method): `enabledStore` is held as an
    /// existential (`any AppLockEnabledStore`), and a non-requirement extension method called through an
    /// existential always resolves to the extension's default implementation, never a conformer's override.
    /// Making it a requirement puts it in the witness table so `KeychainAppLockEnabledStore` and test fakes
    /// actually get dispatched.
    func loadDetailed() -> AppLockEnabledLoadResult
}

/// E-10 — three-way read result distinguishing "never persisted" from "temporarily UNREADABLE" (e.g. the
/// device hasn't been unlocked since boot, so a `WhenUnlockedThisDeviceOnly` Keychain item can't be read
/// yet). Plain `load() -> Bool?` collapses BOTH into `nil`, which is fine for most callers but was the
/// exact bug at `AppLockService.init`: a locked cold-start background launch would read `nil`, treat it as
/// "never persisted", fall back to the (possibly stale/false) legacy `UserDefaults` mirror, and could start
/// the lock fail-OPEN.
public enum AppLockEnabledLoadResult: Sendable, Equatable {
    case value(Bool)
    case notFound
    case inaccessible
}

public extension AppLockEnabledStore {
    /// Default: derive the three-way result from the existing `load()` — can't distinguish inaccessible
    /// from not-found, so it never reports `.inaccessible`. Matches every pre-E-10 conformer/fake exactly
    /// (in-memory test doubles have nothing that can be "temporarily unreadable").
    func loadDetailed() -> AppLockEnabledLoadResult {
        load().map(AppLockEnabledLoadResult.value) ?? .notFound
    }
}

/// Keychain-backed enabled-flag store (mirrors `KeychainDomainStateStore`): a single byte in a
/// generic-password item, `…WhenUnlockedThisDeviceOnly`, never synced.
public struct KeychainAppLockEnabledStore: AppLockEnabledStore {
    private let service: String
    private let account: String

    public init(service: String = "net.albayyan.ghawazi.applock", account: String = "enabled") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false
        ]
    }

    public func load() -> Bool? {
        if case .value(let value) = loadDetailed() { return value }
        return nil
    }

    /// E-10 — the real three-way read: distinguishes `errSecItemNotFound` (never persisted — safe to
    /// migrate the legacy default) from `errSecInteractionNotAllowed` (the item exists but can't be read
    /// RIGHT NOW because the device hasn't been unlocked since boot) from a genuine stored value.
    public func loadDetailed() -> AppLockEnabledLoadResult {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let first = data.first else { return .notFound }
            return .value(first != 0)
        case errSecItemNotFound:
            return .notFound
        case errSecInteractionNotAllowed:
            return .inaccessible
        default:
            return .notFound
        }
    }

    public func save(_ enabled: Bool) {
        let attributes: [String: Any] = [
            kSecValueData as String: Data([enabled ? 1 : 0]),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}

// MARK: - Service

/// Drives the app-lock state machine and persists the on/off preference.
///
/// State: `isEnabled` (persisted) and `isLocked` (transient). A cold launch with the feature on starts
/// **locked**; leaving the foreground re-arms the lock; a successful prompt clears it. All UI wiring
/// (scene-phase handling, the lock screen) lives in `RootTabView` — this type holds only the logic.
@MainActor
final class AppLockService: ObservableObject {
    /// UserDefaults key for the "require Face ID on reopen" preference.
    nonisolated static let enabledDefaultsKey = "ghawazi.appLock.enabled"

    /// SH-017 — UserDefaults key for the opt-in in-session inactivity timeout (minutes). `0` (default)
    /// means the foreground inactivity re-lock is OFF; any positive value arms it.
    nonisolated static let inactivityMinutesDefaultsKey = "ghawazi.appLock.inactivityMinutes"

    /// True while the lock screen must be shown and content withheld.
    @Published private(set) var isLocked: Bool

    /// Whether the lock is enabled. Persists on change; turning it off clears any active lock so the
    /// user is never stranded behind a lock they just disabled.
    @Published private(set) var isEnabled: Bool

    /// SH-017 — opt-in foreground inactivity timeout in minutes. `0` disables the in-session re-lock
    /// (default). When > 0 and the lock is enabled, `shouldLockForInactivity(now:)` reports `true` once
    /// the gap since the last recorded interaction reaches this many minutes, so the UI can re-arm the
    /// lock on an idle, still-foregrounded app. Persists on change.
    @Published private(set) var inactivityMinutes: Int

    /// SH-017 — timestamp of the most recent user interaction this foreground session. `nil` until the
    /// first `noteActivity()`; transient by design (a fresh launch is handled by cold-launch locking).
    private(set) var lastActivityAt: Date?

    private let authenticator: BiometricAuthenticator
    private let defaults: UserDefaults
    private let baselineStore: DomainStateBaselineStore
    private let enabledStore: AppLockEnabledStore
    /// E-10 — observer token for the re-read-on-unlock correction (removed in `deinit`).
    private var protectedDataObserver: NSObjectProtocol?

    init(
        authenticator: BiometricAuthenticator = LABiometricAuthenticator(),
        defaults: UserDefaults = .standard,
        baselineStore: DomainStateBaselineStore = KeychainDomainStateStore(),
        enabledStore: AppLockEnabledStore = KeychainAppLockEnabledStore()
    ) {
        self.authenticator = authenticator
        self.defaults = defaults
        self.baselineStore = baselineStore
        self.enabledStore = enabledStore
        // SEC-031: the Keychain is authoritative for the enabled flag so wiping UserDefaults can't clear
        // it. On first launch after this change the Keychain is empty (`.notFound`) — migrate any legacy
        // value from UserDefaults, then persist it so the Keychain becomes authoritative from here on.
        //
        // E-10: a THIRD outcome, `.inaccessible` (the item exists but the device hasn't been unlocked
        // since boot, so a `WhenUnlockedThisDeviceOnly` read fails with `errSecInteractionNotAllowed`), is
        // handled distinctly from `.notFound`. Previously both collapsed to `nil` and fell through to the
        // legacy `UserDefaults` mirror — which could read `false` even though the Keychain-authoritative
        // preference is actually `true`, letting the lock fail OPEN on a locked cold-start background
        // launch. We do NOT know the real preference yet in that case, so we default to the SAFE state
        // (locked) and correct it once protected data becomes available (see the observer below) rather
        // than guessing — and, critically, never call `enabledStore.save(...)` here (that write would also
        // fail while inaccessible, and would risk persisting a wrong guess).
        let enabled: Bool
        switch enabledStore.loadDetailed() {
        case .value(let stored):
            enabled = stored
        case .notFound:
            enabled = defaults.bool(forKey: Self.enabledDefaultsKey)
            enabledStore.save(enabled)
        case .inaccessible:
            enabled = true
        }
        self.isEnabled = enabled
        // S1 / SEC-020: start locked when the lock is enabled UNLESS authentication is genuinely
        // unavailable (no passcode/biometry configured) — starting locked there would strand the user,
        // since `unlock()` could never succeed. A *transient* `.error` (e.g. biometry lockout) is NOT a
        // reason to fall open: we stay locked and let `unlock()` retry once the error clears. Only the
        // `.unavailable` case (nothing to authenticate against) falls open.
        self.isLocked = enabled && authenticator.availability() != .unavailable
        // SH-017: read the persisted inactivity window; clamp negatives to 0 (off) defensively.
        self.inactivityMinutes = max(0, defaults.integer(forKey: Self.inactivityMinutesDefaultsKey))

        // E-10: correct the safe-default guess once protected data is actually available (first unlock).
        // `[weak self]` because the notification center retains the closure for the observer's lifetime.
        // Foundation-qualified: the app declares its own `protocol NotificationCenter` (NotificationService.swift).
        let store = enabledStore
        protectedDataObserver = Foundation.NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard case .value(let stored) = store.loadDetailed() else { return }
            Task { @MainActor [weak self] in
                guard let self, stored != self.isEnabled else { return }
                self.isEnabled = stored
                if !stored { self.isLocked = false }   // a corrected "actually disabled" clears the guess-armed lock
            }
        }
    }

    deinit {
        if let protectedDataObserver { Foundation.NotificationCenter.default.removeObserver(protectedDataObserver) }
    }

    // MARK: - SEC-017/018: biometric-enrollment change detection

    /// SEC-017: `true` when the biometric enrollment fingerprint has changed since the last successful
    /// unlock (a fingerprint/face added, removed, or re-enrolled). Used to deny the grace-window skip and
    /// force a full re-auth. `false` on the first run (no baseline yet) or on passcode-only devices
    /// (`currentDomainState()` is `nil`), so it never spuriously re-prompts.
    var biometricEnrollmentChanged: Bool {
        guard let baseline = baselineStore.load(), let current = authenticator.currentDomainState() else {
            return false
        }
        return baseline != current
    }

    /// SEC-018: record the current enrollment fingerprint as the new baseline. Called after every
    /// successful unlock so a later change is detectable across launches.
    private func captureEnrollmentBaseline() {
        baselineStore.save(authenticator.currentDomainState())
    }

    /// Whether the device can actually evaluate biometrics/passcode (gates enabling).
    var canUseBiometrics: Bool { authenticator.canEvaluate() }

    /// SEC-021: the current three-way biometric availability, exposed so the lock UI can decide whether to
    /// auto-drive a Face ID / passcode prompt. When this is `.error` (e.g. biometry lockout after too many
    /// failed Face ID attempts) the UI must NOT fire a doomed auto-prompt — it routes the user to the PIN
    /// pad (when a PIN is configured) or leaves the manual Unlock button (which still reaches the device
    /// passcode via `deviceOwnerAuthentication`) instead of a dead-end auto-prompt loop.
    var biometricAvailability: BiometricAvailability { authenticator.availability() }

    /// Enable the lock. Refuses (returns `false`, stays off) when the device has no biometrics/passcode
    /// configured, since enabling then would lock the user out with no way back in.
    @discardableResult
    func enable() -> Bool {
        guard authenticator.canEvaluate() else { return false }
        setEnabled(true)
        isLocked = true   // arming the lock engages it immediately, matching cold-launch (see init)
        return true
    }

    /// Disable the lock and clear any active lock.
    func disable() { setEnabled(false) }

    private func setEnabled(_ value: Bool) {
        isEnabled = value
        // SEC-031: persist to the Keychain (authoritative). Keep mirroring to UserDefaults so any legacy
        // reader of `enabledDefaultsKey` stays consistent, but the Keychain is the source of truth on read.
        enabledStore.save(value)
        defaults.set(value, forKey: Self.enabledDefaultsKey)
        if !value {
            isLocked = false
            baselineStore.clear()   // SEC-018: drop the enrollment baseline when the lock is turned off
        }
    }

    /// Re-arm the lock when the app leaves the foreground. No-op when disabled. Callers invoke this on
    /// the `.background` scene phase only — never on `.inactive`, because the system biometric prompt
    /// itself drives the app inactive and re-locking there would loop.
    func lock() {
        guard isEnabled else { return }
        isLocked = true
    }

    /// Called only after the PIN service resolved a real credential. The duress
    /// path keeps the underlying lock engaged and shows only the decoy.
    func didVerifyRealPIN() {
        isLocked = false
        noteActivity()
    }

    /// Prompt for Face ID / passcode and unlock on success. Safe to call when already unlocked or when
    /// disabled (resolves immediately). Returns `true` once unlocked, `false` if it stayed locked.
    @discardableResult
    func unlock(reason: String = "Unlock Ghawazi") async -> Bool {
        guard isEnabled else { isLocked = false; return true }
        guard isLocked else { return true }
        let success = await authenticator.authenticate(reason: reason)
        if success {
            isLocked = false
            // SEC-018: refresh the enrollment baseline on every successful unlock so a subsequent
            // fingerprint/face change is detectable and forces a re-auth next time.
            captureEnrollmentBaseline()
        }
        return success
    }

    // MARK: - SH-017: in-session inactivity timeout (opt-in)

    /// Whether the in-session inactivity re-lock is armed: the feature is on AND a positive window is set.
    var isInactivityTimeoutEnabled: Bool { isEnabled && inactivityMinutes > 0 }

    /// Set the opt-in inactivity window. `0` (or negative, clamped) turns the foreground re-lock OFF.
    /// Persists immediately and resets the activity clock so a freshly-changed window starts cleanly.
    func setInactivityMinutes(_ minutes: Int, now: Date = Date()) {
        let clamped = max(0, minutes)
        inactivityMinutes = clamped
        defaults.set(clamped, forKey: Self.inactivityMinutesDefaultsKey)
        // SEC-21: seed the activity clock when arming (window > 0) so the timeout starts counting from
        // the moment it's enabled. Without this seed, an unlocked user who turns the timeout on and then
        // goes idle without any further interaction would never re-lock (`shouldLockForInactivity`
        // returns `false` while `lastActivityAt == nil`). Clear it when disarming.
        lastActivityAt = clamped > 0 ? now : nil
    }

    /// Record a user interaction (tap/scroll/scene-active). Call from the UI activity hook. Cheap and
    /// idempotent. No-op when the inactivity timeout isn't armed, so there's zero cost when it's off.
    func noteActivity(at now: Date = Date()) {
        guard isInactivityTimeoutEnabled else { return }
        lastActivityAt = now
    }

    /// Pure check the UI can poll on a timer: re-lock iff the inactivity timeout is armed, the app is
    /// currently unlocked, an interaction has been recorded, and the gap since it reaches the window.
    /// Headless-testable — no timers, no UIKit. Returns `false` when disabled or never-interacted.
    func shouldLockForInactivity(now: Date = Date()) -> Bool {
        guard isInactivityTimeoutEnabled, !isLocked, let lastActivityAt else { return false }
        return now.timeIntervalSince(lastActivityAt) >= TimeInterval(inactivityMinutes) * 60
    }

    /// Re-arm the lock for inactivity if the window has elapsed. Convenience the UI's idle timer can call
    /// directly; returns `true` when it actually locked. Clears the activity clock so re-entry is clean.
    @discardableResult
    func lockIfInactive(now: Date = Date()) -> Bool {
        guard shouldLockForInactivity(now: now) else { return false }
        isLocked = true
        lastActivityAt = nil
        return true
    }
}
