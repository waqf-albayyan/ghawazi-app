// Report-a-wrong-parse, one tap (Task 101). Lets a user flag a stored transaction whose parse looks
// wrong, so the (opt-in, counts-only) telemetry learns the deterministic parser missed — WITHOUT
// sending anything off the device by itself.
//
// PRIVACY POSTURE
//  • Reporting a wrong parse is purely LOCAL: it records a counts-only correction in `Telemetry`
//    (which is itself opt-in and PII-free) and an on-device feedback marker. Nothing leaves the phone
//    unless the user has separately enabled the telemetry upload — and even then it is counts only.
//  • Deterministic-first: this feeds the parser-quality metrics that drive template tuning; it is not
//    an AI loop and never transmits the message text.
//
// The service is pure orchestration over injected dependencies (Telemetry + an on-device marker store),
// so it is unit-testable with fakes and callable from the transaction detail UI with one tap.
import Foundation

/// Records a user's "this parse is wrong" report for one stored transaction.
public final class ParseFeedbackService: @unchecked Sendable {

    nonisolated public static let reportedIdsKey = "ghawazi.privacy.reportedWrongParses"

    /// SH-040 — data minimization. The "reported wrong parse" id set is a permanent local record of
    /// which parses the user distrusted; left uncapped it grows forever and retains ids for rows that
    /// no longer exist. We bound it two ways:
    ///   1. a hard cap of `maxRetainedIds` newest ids (oldest evicted on insert), and
    ///   2. an explicit `prune(keeping:)` that drops ids whose transaction no longer exists.
    /// Both are additive; nothing is sent off-device.
    nonisolated public static let maxRetainedIds = 500

    private let telemetry: Telemetry
    private let defaults: UserDefaults
    private let maxRetainedIds: Int
    private let lock = NSLock()

    public init(telemetry: Telemetry, defaults: UserDefaults = .standard) {
        self.telemetry = telemetry
        self.defaults = defaults
        self.maxRetainedIds = Self.maxRetainedIds
    }

    /// Test/tuning seam: lets callers (and tests) set a smaller cap. Defaults preserve the existing
    /// `init` behavior, so no existing caller signature changes.
    public init(telemetry: Telemetry, defaults: UserDefaults = .standard, maxRetainedIds: Int) {
        self.telemetry = telemetry
        self.defaults = defaults
        self.maxRetainedIds = max(1, maxRetainedIds)
    }

    /// Whether this transaction has already been reported (so the UI can show a confirmed state and
    /// avoid double-counting the same report).
    public func isReported(_ transactionId: UUID) -> Bool {
        reportedIds().contains(transactionId)
    }

    /// Report `transaction`'s parse as wrong. Idempotent per transaction: a second tap on the same
    /// transaction does not record another correction. Records the correction bucketed by the parse's
    /// ORIGINAL confidence — so the confidence model learns whether it predicted the miss.
    /// Returns `true` if this call recorded a NEW report, `false` if it was already reported.
    @discardableResult
    public func report(_ transaction: Transaction) -> Bool {
        lock.lock()
        var order = readOrder()
        guard !order.contains(transaction.id) else { lock.unlock(); return false }
        order.append(transaction.id)               // newest-last
        capInPlace(&order)                          // SH-040: evict oldest beyond the cap
        writeOrder(order)
        lock.unlock()
        // Counts-only, opt-in, no PII (Telemetry no-ops when disabled).
        telemetry.recordCorrection(originalConfidence: transaction.confidence.level)
        return true
    }

    /// Undo a previously-filed report (e.g. mis-tap). Does not decrement telemetry — counters are
    /// monotonic by design — but clears the local marker so the UI returns to the un-reported state.
    public func unreport(_ transactionId: UUID) {
        lock.lock(); defer { lock.unlock() }
        var order = readOrder()
        order.removeAll { $0 == transactionId }
        writeOrder(order)
    }

    /// All transaction ids the user has reported as mis-parsed.
    public func reportedIds() -> Set<UUID> {
        lock.lock(); defer { lock.unlock() }
        return Set(readOrder())
    }

    /// Clear all markers (right-to-erasure). Idempotent.
    public func clear() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: Self.reportedIdsKey)
    }

    // MARK: - SH-040: pruning / cap

    /// SH-040 — drop any reported id whose transaction no longer exists. Pass the ids of the
    /// transactions still present in the store (e.g. `Set(store.allTransactions().map(\.id))`); every
    /// reported id NOT in `existingTransactionIds` is removed. Returns the number of ids pruned.
    /// Idempotent and order-preserving for the survivors.
    @discardableResult
    public func prune(keeping existingTransactionIds: Set<UUID>) -> Int {
        lock.lock(); defer { lock.unlock() }
        let order = readOrder()
        let survivors = order.filter { existingTransactionIds.contains($0) }
        let removed = order.count - survivors.count
        if removed > 0 { writeOrder(survivors) }
        return removed
    }

    /// SH-040 — convenience overload accepting the live transactions directly.
    @discardableResult
    public func prune<S: Sequence>(keepingTransactions transactions: S) -> Int where S.Element == Transaction {
        prune(keeping: Set(transactions.map(\.id)))
    }

    /// SH-040 — number of ids currently retained on-device. Lets the privacy/diagnostics surface show
    /// (and a caller decide to prune) the size of this minimization-relevant record.
    public func retainedCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return readOrder().count
    }

    /// SH-040 — force the retained set back under the cap (e.g. after lowering the cap). Returns the
    /// number of (oldest) ids evicted.
    @discardableResult
    public func enforceCap() -> Int {
        lock.lock(); defer { lock.unlock() }
        var order = readOrder()
        let before = order.count
        capInPlace(&order)
        let removed = before - order.count
        if removed > 0 { writeOrder(order) }
        return removed
    }

    // MARK: - Persistence (caller holds lock)

    /// Newest-last ordered list of reported ids. Reads the legacy unordered `[String]` payload as-is
    /// (order undefined but well-formed), de-duplicating defensively.
    private func readOrder() -> [UUID] {
        let raw = defaults.stringArray(forKey: Self.reportedIdsKey) ?? []
        var seen = Set<UUID>()
        var out: [UUID] = []
        for s in raw {
            guard let id = UUID(uuidString: s), seen.insert(id).inserted else { continue }
            out.append(id)
        }
        return out
    }

    private func writeOrder(_ order: [UUID]) {
        if order.isEmpty {
            defaults.removeObject(forKey: Self.reportedIdsKey)
        } else {
            defaults.set(order.map(\.uuidString), forKey: Self.reportedIdsKey)
        }
    }

    /// Drop the oldest ids so at most `maxRetainedIds` (newest-last) survive.
    private func capInPlace(_ order: inout [UUID]) {
        if order.count > maxRetainedIds {
            order.removeFirst(order.count - maxRetainedIds)
        }
    }
}
