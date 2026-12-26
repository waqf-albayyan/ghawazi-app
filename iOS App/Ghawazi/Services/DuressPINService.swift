// Decoy / duress PIN (Task 103). A second, separate PIN that, when entered at the lock screen, opens
// a SAFE "decoy" view of the app instead of the real data — for coercion ("show me your finance app")
// scenarios common to a money app.
//
// THREAT MODEL & DESIGN
//  • Two PINs: the REAL PIN unlocks normally; the DURESS PIN resolves to `.duress`, which the UI maps
//    to a decoy mode (empty/sample data, sensitive accounts hidden, balances stealthed). The duress
//    outcome looks identical to a normal unlock — no error, no tell.
//  • PINs are never stored in the clear. We store a salted, slow-KDF (PBKDF2-HMAC-SHA256) hash in the
//    Keychain (`WhenUnlockedThisDeviceOnly`, backup-excluded — like `KeychainEntitlementCacheStore`),
//    so a backup/plist edit can neither read nor forge them, and a forensic Keychain dump can't cheaply
//    brute-force the small numeric keyspace (SH-032). Hashing is abstracted behind `PINHasher` so the
//    state machine is fully unit-testable with a deterministic fake.
//  • The duress PIN must DIFFER from the real PIN (a coincidence would make duress unreachable).
//  • This is a confidentiality convenience layered on top of `AppLockService`'s biometric gate, not a
//    replacement for it. Constant-time comparison avoids leaking which PIN matched via timing.
//
// All persistence is injected (`PINStore`), so tests run with an in-memory store and no Keychain.
import Foundation
import CryptoKit
import CommonCrypto
import Security

// MARK: - Outcome

/// The result of evaluating an entered PIN against the configured PINs.
public enum PINUnlockResult: Equatable, Sendable {
    /// The real PIN: unlock to the genuine app.
    case real
    /// The duress/decoy PIN: open the safe decoy view (no tell to an observer).
    case duress
    /// Neither PIN matched.
    case incorrect
}

/// SH-015: the outcome of a *rate-limited* PIN-pad attempt (`attemptUnlock`). Distinct from the pure
/// `PINUnlockResult` so callers see when an entry was refused for lockout vs. genuinely wrong.
public enum PINAttemptResult: Equatable, Sendable {
    /// A PIN matched — carries the `.real`/`.duress` outcome to route the UI.
    case resolved(PINUnlockResult)
    /// Wrong PIN. `failures` is the running consecutive count; `lockoutRemaining` (>0) is the backoff now
    /// imposed before the next attempt is allowed.
    case incorrect(failures: Int, lockoutRemaining: TimeInterval)
    /// The pad is in a cool-down — input was refused without spending a guess. `remaining` is the seconds
    /// left before another attempt is permitted.
    case lockedOut(remaining: TimeInterval)
}

// MARK: - Hashing abstraction

/// Hashes a PIN with a salt. Abstracted so the service is testable without real crypto.
public protocol PINHasher: Sendable {
    func hash(pin: String, salt: Data) -> Data
}

/// Real salted SHA-256 hasher. SHA-256 over `salt ‖ pin` — paired with a short numeric PIN this is a
/// confidentiality measure for a local-only secret, not a password KDF; the Keychain's device-only
/// class is the primary protection.
///
/// SH-032: this single-round hasher is no longer the production default (a ≤6-digit space falls in
/// seconds under SHA-256 speed if the Keychain is forensically dumped). It is retained for tests and
/// for explicit opt-in; production uses `PBKDF2PINHasher`.
public struct SHA256PINHasher: PINHasher {
    public init() {}
    public func hash(pin: String, salt: Data) -> Data {
        var input = salt
        input.append(Data(pin.utf8))
        return Data(SHA256.hash(data: input))
    }
}

/// SH-032: slow KDF hasher (PBKDF2-HMAC-SHA256) for the decoy/real PIN. A short numeric PIN under a
/// single SHA-256 is brute-forceable in seconds on a forensically-dumped device, which would reveal
/// *whether* a duress PIN exists and *what* it is — defeating the deniability the feature promises. A
/// tunable work factor makes each guess expensive, raising a full ≤6-digit sweep from seconds to hours.
/// Mirrors `BackupService`'s PBKDF2 use; the work factor is deliberately high since hashing runs once
/// per PIN entry, not per transaction.
public struct PBKDF2PINHasher: PINHasher {
    /// PBKDF2 rounds. Aligned with the at-rest-secret guidance already used by the backup path; high
    /// enough to make a per-guess cost meaningful for a tiny numeric keyspace, low enough to keep a
    /// single lock-screen entry imperceptible.
    public static let iterations = 210_000

    private let iterations: Int
    public init(iterations: Int = PBKDF2PINHasher.iterations) { self.iterations = iterations }

    public func hash(pin: String, salt: Data) -> Data {
        let pinBytes = Array(pin.utf8).map { Int8(bitPattern: $0) }
        let saltBytes = [UInt8](salt)
        var derived = [UInt8](repeating: 0, count: 32)   // 256-bit output
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            pinBytes, pinBytes.count,
            saltBytes, saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            UInt32(iterations),
            &derived, derived.count
        )
        precondition(Int(status) == kCCSuccess, "PBKDF2 PIN derivation failed (status \(status))")
        return Data(derived)
    }
}

// MARK: - Stored record

/// The persisted PIN configuration: per-PIN salt + hash. Never holds a plaintext PIN.
public struct DuressPINRecord: Codable, Equatable, Sendable {
    public let realSalt: Data
    public let realHash: Data
    /// nil until a duress PIN is set (the feature is opt-in and separate).
    public let duressSalt: Data?
    public let duressHash: Data?

    public init(realSalt: Data, realHash: Data, duressSalt: Data? = nil, duressHash: Data? = nil) {
        self.realSalt = realSalt
        self.realHash = realHash
        self.duressSalt = duressSalt
        self.duressHash = duressHash
    }

    public var hasDuressPIN: Bool { duressSalt != nil && duressHash != nil }
}

// MARK: - Store abstraction

/// Persists the `DuressPINRecord`. Keychain-backed in production; in-memory in tests.
public protocol PINStore: Sendable {
    func load() -> DuressPINRecord?
    func save(_ record: DuressPINRecord)
    func clear()
}

/// In-memory store for tests/previews (no Keychain side effects).
public final class InMemoryPINStore: PINStore, @unchecked Sendable {
    private let lock = NSLock()
    private var record: DuressPINRecord?
    public init(_ initial: DuressPINRecord? = nil) { record = initial }
    public func load() -> DuressPINRecord? { lock.lock(); defer { lock.unlock() }; return record }
    public func save(_ record: DuressPINRecord) { lock.lock(); self.record = record; lock.unlock() }
    public func clear() { lock.lock(); record = nil; lock.unlock() }
}

/// Keychain-backed PIN store (mirrors `KeychainEntitlementCacheStore`): JSON in a generic-password
/// item.
///
/// SH-033 / SEC-051: the item's protection is expressed via a `SecAccessControl` object
/// (`kSecAttrAccessControl`) rather than a bare `kSecAttrAccessible` value — the two are mutually
/// exclusive, so `kSecAttrAccessible` is dropped. The access-control object still pins the
/// `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` class (not AfterFirstUnlock): device-local,
/// backup-excluded, and readable ONLY while the device is unlocked — the PIN is never needed by the
/// locked background ingestion path (only the auth token / entitlement cache need that), so it must not
/// be readable after first unlock on a powered-on stolen device.
///
/// SEC-051 access-control BINDING — the intended end state is to bind this item to `.userPresence` (NOT
/// `.biometryCurrentSet`). `.biometryCurrentSet` invalidates the item on any biometric re-enroll, which
/// would silently lock the user out of their OWN duress unlock — itself a duress "tell" (the pad would
/// visibly stop working after a Face ID change). `.userPresence` survives re-enroll and admits the device
/// passcode as a fallback, so the duress pad keeps evaluating. However, `.userPresence` makes every
/// `SecItemCopyMatching` on this item require an interactive authentication context. `load()` here has no
/// `LAContext` to thread in, and `evaluate(_:)` reads the record on EVERY pad entry — so binding
/// `.userPresence` today would surface a system auth sheet per attempt, which both breaks the silent
/// duress pad and is itself a tell. Completing the presence binding therefore requires threading a
/// pre-authenticated `LAContext` (from `AppLockService`'s biometric gate) into `PINStore.load()` — a
/// cross-file change tracked as a follow-up. Until then this uses an accessibility-only access-control
/// object (empty flags): same at-rest class as before, now via the `SecAccessControl` API so the presence
/// flag can be layered in without changing the storage query shape.
public struct KeychainPINStore: PINStore {
    private let service: String
    private let account: String

    public init(service: String = "net.albayyan.ghawazi.duresspin", account: String = "pins") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // SH-002: force the modern data-protection keychain (never the legacy file-based one, which
            // has different protection semantics and no access-group scoping).
            kSecUseDataProtectionKeychain as String: true,
            // SH-003: explicitly never sync to iCloud Keychain. `…ThisDeviceOnly` already blocks sync;
            // this is belt-and-suspenders that survives a future accessibility-class change.
            kSecAttrSynchronizable as String: false
        ]
    }

    public func load() -> DuressPINRecord? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return nil }
            return try? JSONDecoder().decode(DuressPINRecord.self, from: data)
        case errSecInteractionNotAllowed:
            // SEC-051: the item is (or will be) access-control-gated, and it was read in a context where
            // interaction isn't allowed (e.g. the device is locked / no authentication UI available).
            // Surface a controlled miss rather than trapping — the pad simply treats the record as
            // "not readable right now" and reports `.incorrect`, never a crash or a distinguishable error.
            return nil
        default:
            return nil
        }
    }

    public func save(_ record: DuressPINRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        // SH-033 / SEC-051: express protection via a `SecAccessControl` object passed as
        // `kSecAttrAccessControl` instead of a bare `kSecAttrAccessible` value (the two are mutually
        // exclusive). Flags are empty for now — the object still pins `…WhenUnlockedThisDeviceOnly`, so
        // the at-rest class is unchanged, but the storage path is now access-control-shaped so a
        // `.userPresence` flag can be layered in once `load()` can be handed a pre-authenticated
        // `LAContext` (see the type doc — that is the tracked cross-file follow-up). `.biometryCurrentSet`
        // is deliberately NOT used: it would void the duress unlock on a biometric re-enroll.
        var acError: Unmanaged<CFError>?
        guard let accessControl = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [],
            &acError
        ) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessControl as String: accessControl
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

// MARK: - SH-015: PIN-pad lockout & escalating backoff

/// SH-015: the persisted brute-force state for the on-lock-screen PIN pad — distinct from the biometric
/// `unlock()` boolean (audit #2). Holds the count of *consecutive* wrong PIN entries and, once a backoff
/// threshold is crossed, the wall-clock instant at which the next attempt is permitted. Survives relaunch
/// (a force-quit must not reset the counter), so it lives in the same device-only Keychain as the PINs.
public struct PINAttemptState: Codable, Equatable, Sendable {
    /// Consecutive `.incorrect` evaluations since the last successful unlock.
    public var consecutiveFailures: Int
    /// Wall-clock instant before which the pad is locked out; `nil` once cleared / never backed off.
    public var lockedUntil: Date?

    public init(consecutiveFailures: Int = 0, lockedUntil: Date? = nil) {
        self.consecutiveFailures = consecutiveFailures
        self.lockedUntil = lockedUntil
    }

    public static let zero = PINAttemptState()
}

/// SH-015: pure policy mapping a consecutive-failure count → the backoff that applies. No I/O and no
/// clock of its own (the `now:` is injected, mirroring `AppLockGracePolicy`), so it is fully unit-testable.
///
/// Tuning: the first few misses are free (fat-finger tolerance), then an escalating delay kicks in, and
/// after a hard ceiling the pad is locked out for a long cool-down. A short numeric PIN space means even a
/// modest per-attempt delay turns an online brute-force from seconds into days.
public enum PINLockoutPolicy {
    /// Misses allowed before any delay (typos shouldn't punish a legitimate user).
    public static let freeAttempts = 3
    /// Consecutive failures at which the pad enters the long hard lockout.
    public static let hardLockoutThreshold = 8
    /// Cool-down once the hard-lockout threshold is reached.
    public static let hardLockoutDuration: TimeInterval = 15 * 60

    /// The escalating per-attempt delay (seconds) for a given consecutive-failure count, before the hard
    /// ceiling. Doubles each step past the free window: 4→5s, 5→10s, 6→20s, 7→40s.
    public static func backoffDelay(forFailures failures: Int) -> TimeInterval {
        guard failures > freeAttempts else { return 0 }
        if failures >= hardLockoutThreshold { return hardLockoutDuration }
        let step = failures - freeAttempts            // 1, 2, 3, …
        return 5 * pow(2, Double(step - 1))           // 5, 10, 20, 40
    }

    /// The instant the *next* attempt becomes permitted given a just-incremented failure count, or `nil`
    /// when no backoff applies yet. `from` is the moment of the failing attempt.
    public static func lockedUntil(forFailures failures: Int, from: Date) -> Date? {
        let delay = backoffDelay(forFailures: failures)
        return delay > 0 ? from.addingTimeInterval(delay) : nil
    }

    /// Whether the pad is currently locked out (in cool-down) at `now`.
    public static func isLockedOut(_ state: PINAttemptState, now: Date) -> Bool {
        guard let until = state.lockedUntil else { return false }
        return now < until
    }

    /// Remaining cool-down (seconds, never negative) at `now`; 0 when not locked out.
    public static func remainingLockout(_ state: PINAttemptState, now: Date) -> TimeInterval {
        guard let until = state.lockedUntil else { return 0 }
        return max(0, until.timeIntervalSince(now))
    }
}

/// SH-015: persists the `PINAttemptState`. Keychain-backed (device-only) in production so a force-quit or
/// relaunch can't wipe the counter; in-memory in tests.
public protocol PINAttemptStore: Sendable {
    func loadAttempts() -> PINAttemptState
    func saveAttempts(_ state: PINAttemptState)
    func clearAttempts()
}

/// In-memory attempt store for tests/previews.
public final class InMemoryPINAttemptStore: PINAttemptStore, @unchecked Sendable {
    private let lock = NSLock()
    private var state: PINAttemptState
    public init(_ initial: PINAttemptState = .zero) { state = initial }
    public func loadAttempts() -> PINAttemptState { lock.lock(); defer { lock.unlock() }; return state }
    public func saveAttempts(_ s: PINAttemptState) { lock.lock(); state = s; lock.unlock() }
    public func clearAttempts() { lock.lock(); state = .zero; lock.unlock() }
}

/// SH-015: Keychain-backed attempt store, same posture as `KeychainPINStore`
/// (`WhenUnlockedThisDeviceOnly`, data-protection keychain, never synced). Stored under a separate account
/// so it can be cleared independently of the PINs.
public struct KeychainPINAttemptStore: PINAttemptStore {
    private let service: String
    private let account: String

    public init(service: String = "net.albayyan.ghawazi.duresspin", account: String = "attempts") {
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

    public func loadAttempts() -> PINAttemptState {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let state = try? JSONDecoder().decode(PINAttemptState.self, from: data) else { return .zero }
        return state
    }

    public func saveAttempts(_ state: PINAttemptState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    public func clearAttempts() { SecItemDelete(baseQuery as CFDictionary) }
}

// MARK: - Errors

public enum DuressPINError: Error, Equatable, Sendable {
    /// A PIN below the minimum length policy.
    case tooShort
    /// SH-022: a trivially-guessable PIN (all-same or a straight ascending/descending run) was rejected.
    case tooWeak
    /// The duress PIN equals the real PIN (which would make duress unreachable).
    case duplicatesRealPIN
    /// A duress PIN was requested but no real PIN is configured yet.
    case noRealPIN
}

// MARK: - Service

/// Configures and evaluates the real + duress PINs. Pure logic over an injected `PINStore` + `PINHasher`,
/// so it is fully unit-testable. `@unchecked Sendable`: its only mutable state lives behind the store.
public final class DuressPINService: @unchecked Sendable {

    /// Minimum PIN length. SH-022: raised to 6 — a 4-digit space (≤10k) is trivially brute-forced once a
    /// PIN pad exists, so 6 digits is the floor; the UI can still encourage longer.
    public static let minLength = 6

    private let store: any PINStore
    private let hasher: any PINHasher
    /// SH-015: persisted brute-force counter for the PIN pad. Separate from `store` so it survives
    /// relaunch but can be reset independently of the PINs.
    private let attempts: any PINAttemptStore
    /// SEC-360: serializes the attempt-counter read-modify-write. The store locks each individual
    /// `load`/`save`, but the compound load→increment→save in `attemptUnlock` is not atomic on its own:
    /// two concurrent entries could both read the same failure count, both write `count+1`, and lose an
    /// increment — slowing lockout escalation into a brute-force window. This lock makes the whole
    /// counter transaction atomic so no lost update can weaken the lockout.
    private let attemptLock = NSLock()

    public init(
        store: any PINStore = KeychainPINStore(),
        hasher: any PINHasher = PBKDF2PINHasher(),
        attempts: any PINAttemptStore = KeychainPINAttemptStore()
    ) {
        self.store = store
        self.hasher = hasher
        self.attempts = attempts
    }

    /// Whether a real PIN has been configured (i.e. the PIN lock is in use).
    public var isPINSet: Bool { store.load() != nil }

    /// Whether a separate duress/decoy PIN has been configured.
    public var isDuressSet: Bool { store.load()?.hasDuressPIN ?? false }

    /// Set (or replace) the REAL PIN. Preserves any existing duress PIN as long as it still differs.
    public func setRealPIN(_ pin: String) throws {
        try validateLength(pin)
        let existing = store.load()
        // If a duress PIN exists and the new real PIN would collide with it, refuse.
        if let existing, existing.hasDuressPIN, matches(pin, salt: existing.duressSalt!, hash: existing.duressHash!) {
            throw DuressPINError.duplicatesRealPIN
        }
        let salt = Self.randomSalt()
        let hash = hasher.hash(pin: pin, salt: salt)
        store.save(DuressPINRecord(
            realSalt: salt, realHash: hash,
            duressSalt: existing?.duressSalt, duressHash: existing?.duressHash
        ))
    }

    /// Set (or replace) the DURESS/decoy PIN. Requires a real PIN first, and must differ from it.
    public func setDuressPIN(_ pin: String) throws {
        try validateLength(pin)
        guard let existing = store.load() else { throw DuressPINError.noRealPIN }
        if matches(pin, salt: existing.realSalt, hash: existing.realHash) {
            throw DuressPINError.duplicatesRealPIN
        }
        let salt = Self.randomSalt()
        let hash = hasher.hash(pin: pin, salt: salt)
        store.save(DuressPINRecord(
            realSalt: existing.realSalt, realHash: existing.realHash,
            duressSalt: salt, duressHash: hash
        ))
    }

    /// Remove ONLY the duress PIN (keep the real one).
    public func clearDuressPIN() {
        guard let existing = store.load() else { return }
        store.save(DuressPINRecord(realSalt: existing.realSalt, realHash: existing.realHash))
    }

    /// Remove both PINs entirely (disables PIN unlock).
    public func clearAll() { store.clear() }

    /// Evaluate an entered PIN. Real PIN → `.real`; duress PIN → `.duress`; otherwise `.incorrect`.
    /// Both branches are checked so the comparison work is the same regardless of which (if any) matched.
    ///
    /// SEC-09: real deliberately wins ties. The setters guarantee real ≠ duress, but defense-in-depth
    /// guards against a record written outside these setters (or a hash collision) where the duress
    /// credential is identical to the real one: in that degenerate case the duress branch is ignored
    /// entirely, so a coerced entry never resolves to a duress config that is actually unreachable.
    public func evaluate(_ pin: String) -> PINUnlockResult {
        guard let record = store.load() else { return .incorrect }
        let isReal = matches(pin, salt: record.realSalt, hash: record.realHash)
        // Ignore a duress credential that collides with the real one (same salt+hash): it can never be
        // reached distinctly, so treating it as valid duress would only mask the misconfiguration.
        let duressCollidesWithReal = record.hasDuressPIN
            && record.duressSalt == record.realSalt
            && record.duressHash == record.realHash
        let isDuress = record.hasDuressPIN
            && !duressCollidesWithReal
            && matches(pin, salt: record.duressSalt!, hash: record.duressHash!)
        if isReal { return .real }
        if isDuress { return .duress }
        return .incorrect
    }

    // MARK: - SH-015: lockout-aware evaluation

    /// SH-015: the persisted brute-force state for the PIN pad.
    public var attemptState: PINAttemptState { attempts.loadAttempts() }

    /// Whether the pad is currently in a backoff/lockout cool-down (the UI should withhold input and show
    /// `lockoutRemaining`).
    public func isLockedOut(now: Date = Date()) -> Bool {
        PINLockoutPolicy.isLockedOut(attempts.loadAttempts(), now: now)
    }

    /// Remaining cool-down in seconds (0 when not locked out) for a countdown label.
    public func lockoutRemaining(now: Date = Date()) -> TimeInterval {
        PINLockoutPolicy.remainingLockout(attempts.loadAttempts(), now: now)
    }

    /// SH-015: evaluate a PIN entered at the pad, applying the escalating lockout. While a backoff window
    /// is active this refuses without consulting the PINs (returns `.lockedOut`, leaving the counter
    /// untouched). A correct PIN (`.real`/`.duress`) resets the counter; each `.incorrect` increments it
    /// and arms the next escalating delay. The pure `evaluate(_:)` is unchanged for callers that don't
    /// want rate-limiting.
    public func attemptUnlock(_ pin: String, now: Date = Date()) -> PINAttemptResult {
        // SEC-360: hold the lock across the whole load→evaluate→save so concurrent entries can't
        // interleave and lose a failure increment (which would slow lockout escalation).
        attemptLock.lock()
        defer { attemptLock.unlock() }

        var state = attempts.loadAttempts()

        // In cool-down: refuse without spending a guess so a wrong entry can't reset/extend the timer.
        if PINLockoutPolicy.isLockedOut(state, now: now) {
            return .lockedOut(remaining: PINLockoutPolicy.remainingLockout(state, now: now))
        }

        let result = evaluate(pin)
        switch result {
        case .real, .duress:
            // Inline the clear (rather than calling `resetAttempts()`) to avoid re-acquiring `attemptLock`.
            attempts.clearAttempts()
            return .resolved(result)
        case .incorrect:
            state.consecutiveFailures += 1
            state.lockedUntil = PINLockoutPolicy.lockedUntil(forFailures: state.consecutiveFailures, from: now)
            attempts.saveAttempts(state)
            let remaining = PINLockoutPolicy.remainingLockout(state, now: now)
            return .incorrect(failures: state.consecutiveFailures, lockoutRemaining: remaining)
        }
    }

    /// Clear the brute-force counter (e.g. after a successful biometric unlock, or when the user resets
    /// their PIN). Independent of the PINs themselves.
    public func resetAttempts() {
        // SEC-360: same lock as `attemptUnlock` so a concurrent reset can't race a failure write.
        attemptLock.lock()
        defer { attemptLock.unlock() }
        attempts.clearAttempts()
    }

    // MARK: - Internals

    private func validateLength(_ pin: String) throws {
        guard pin.count >= Self.minLength else { throw DuressPINError.tooShort }
        guard !Self.isWeakPIN(pin) else { throw DuressPINError.tooWeak }
    }

    /// SH-022: reject the trivially-guessable PINs first tried in a brute-force — all-identical digits
    /// (`000000`) and straight ascending/descending runs (`123456`, `654321`).
    ///
    /// SEC-10: the PIN space is numeric everywhere in this service (hashing, keyspace assumptions, the
    /// UI mask). A non-numeric PIN (e.g. `abc123`) previously slipped past the run check — which only
    /// ran when every character was a digit — and was accepted as "strong". Reject any non-digit PIN
    /// outright so a mixed/alphanumeric string can never bypass the weak-shape screen.
    static func isWeakPIN(_ pin: String) -> Bool {
        let digits = Array(pin)
        guard digits.count >= 2 else { return false }
        // Numeric-only: treat any non-digit character as weak (routes through `.tooWeak`).
        let scalars = digits.compactMap { $0.wholeNumberValue }
        guard scalars.count == digits.count else { return true }
        // All the same digit.
        if Set(scalars).count == 1 { return true }
        // A strictly ascending or descending consecutive run.
        let diffs = zip(scalars, scalars.dropFirst()).map { $1 - $0 }
        if diffs.allSatisfy({ $0 == 1 }) || diffs.allSatisfy({ $0 == -1 }) { return true }
        return false
    }

    private func matches(_ pin: String, salt: Data, hash: Data) -> Bool {
        Self.constantTimeEquals(hasher.hash(pin: pin, salt: salt), hash)
    }

    /// Constant-time comparison so a timing side channel can't reveal a partial PIN/hash match.
    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    static func randomSalt() -> Data {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }
}
