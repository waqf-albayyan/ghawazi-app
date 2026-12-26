// Historical marker and window calculations only. Retired trials confer no access.
import Foundation
import Security

/// A trial window computed from an immutable start date.
public struct TrialState: Equatable, Sendable {
    public let start: Date

    /// Trial length: 7 days.
    public static let trialLength: TimeInterval = 7 * 24 * 60 * 60

    public init(start: Date) { self.start = start }

    public var end: Date { start.addingTimeInterval(Self.trialLength) }

    /// Active for the 7-day window beginning at `start`.
    ///
    /// S-11: `highWater` is the persisted monotonic high-water mark (`ClockHighWaterStore`, SEC-311).
    /// The window is evaluated against the LATER of `now` and the mark, so rolling the device clock
    /// back into the window can never revive an expired trial. `nil` (default) preserves the raw-clock
    /// behavior for callers that already pass a trusted `now` (e.g. `EntitlementCoordinator`).
    public func isActive(now: Date, highWater: Date? = nil) -> Bool {
        let trusted = highWater.map { max(now, $0) } ?? now
        return trusted >= start && trusted < end
    }

    /// Whole days remaining (rounded up), or 0 once expired / before it starts.
    ///
    /// SEC-08: counts calendar days from `now` to `end` via `Calendar` rather than dividing the
    /// elapsed interval by a fixed 86_400. Wall-clock days are not always 86_400 seconds (DST
    /// transitions), and a fixed divisor ignores local calendar-day boundaries, producing an
    /// off-by-one countdown near a day edge or across a DST change. `dateComponents([.day], …)`
    /// respects the current calendar. We take the ceiling of the remaining time so any partial
    /// day still reads as a full day of remaining trial.
    public func daysRemaining(now: Date, calendar: Calendar = .current) -> Int {
        guard isActive(now: now) else { return 0 }
        let whole = calendar.dateComponents([.day], from: now, to: end).day ?? 0
        // Ceiling: if any sub-day remainder exists past the last whole day, count it as another day.
        let remainderStart = calendar.date(byAdding: .day, value: whole, to: now) ?? now
        let hasRemainder = end > remainderStart
        return max(1, whole + (hasRemainder ? 1 : 0))
    }
}

/// Persists the immutable trial start. Implementations must never overwrite an existing start.
public protocol TrialStore: Sendable {
    /// The trial state, or `nil` if no trial has ever started on this device.
    func state(now: Date) -> TrialState?
    /// Start the trial if (and only if) one has never started. Idempotent: a second call is a no-op and
    /// returns the existing window. Returns the resulting state.
    @discardableResult
    func startIfNeeded(now: Date) -> TrialState
    /// Remove the marker. Used by tests/previews only — NOT by sign-out or erasure (that would re-grant
    /// a fresh trial and make deletion a farming vector).
    func clear()
}

/// In-memory store for tests/previews (no Keychain side effects). Honors immutability.
public final class InMemoryTrialStore: TrialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var start: Date?
    public init(start: Date? = nil) { self.start = start }
    public func state(now: Date) -> TrialState? {
        lock.lock(); defer { lock.unlock() }
        return start.map { TrialState(start: $0) }
    }
    @discardableResult
    public func startIfNeeded(now: Date) -> TrialState {
        lock.lock(); defer { lock.unlock() }
        if start == nil { start = now }
        return TrialState(start: start!)
    }
    public func clear() { lock.lock(); start = nil; lock.unlock() }
}

/// Keychain-backed trial store. Stores the start as an 8-byte big-endian epoch-seconds value under
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (device-only + backup-excluded), mirroring
/// `KeychainEntitlementCacheStore`. The marker survives app deletion, so a reinstall cannot restart it.
public struct KeychainTrialStore: TrialStore {
    private let service: String
    private let account: String

    public init(service: String = "net.albayyan.ghawazi.trial", account: String = "start") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // SH-002: force the modern data-protection keychain (never the legacy file-based one) so the
            // trial marker keeps consistent protection semantics with the other stores.
            kSecUseDataProtectionKeychain as String: true,
            // SH-003: explicitly never sync to iCloud Keychain (`…ThisDeviceOnly` already does); this also
            // preserves the anti-farm property — the marker must stay device-local.
            kSecAttrSynchronizable as String: false
        ]
    }

    public func state(now: Date) -> TrialState? {
        guard let start = loadStart() else { return nil }
        return TrialState(start: start)
    }

    @discardableResult
    public func startIfNeeded(now: Date) -> TrialState {
        if let existing = loadStart() { return TrialState(start: existing) }
        saveStart(now)
        return TrialState(start: now)
    }

    public func clear() { SecItemDelete(baseQuery as CFDictionary) }

    // MARK: - Keychain I/O

    private func loadStart() -> Date? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 8 else { return nil }
        // loadUnaligned: Data's buffer carries no alignment guarantee, and load(as:) would trap on a
        // misaligned base. (In practice SecItemCopyMatching's CFData is aligned, but this is correct.)
        let epoch = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        return Date(timeIntervalSince1970: TimeInterval(UInt64(bigEndian: epoch)))
    }

    private func saveStart(_ date: Date) {
        var epoch = UInt64(max(0, date.timeIntervalSince1970)).bigEndian
        let data = Data(bytes: &epoch, count: 8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery.merge(attributes) { _, new in new }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
        // Note: an existing item is intentionally NOT updated by `startIfNeeded` (immutability is the
        // anti-farm property); this update path only runs when adding the first-ever marker.
    }
}
