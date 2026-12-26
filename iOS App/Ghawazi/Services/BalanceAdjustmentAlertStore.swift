// Feature "bank balance supersedes ledger" (founder requirement, 2026-07-31): "make sure account
// balance in SMS and in the app are in sync and let SMS value supersede but warn the user that an
// untracked transaction has affected the balance."
//
// `BalanceLedger` already lets a bank-stated balance become the account's anchor (the newest-dated
// message always wins — see `BalanceLedger.reconcile`). What was missing is the WARNING half: when the
// bank's number disagrees with what Ghawazi's own ledger expected, that gap is by definition spending the
// app never saw, and silently swallowing it into the anchor would hide that from the user. This store
// holds each detected gap as an explicit, auditable, dismissible record — never a silent overwrite.
//
// Same at-rest posture as `BalanceLedgerStore`/`BalanceHistoryStore` (SH-038): balances are the single
// most sensitive numbers in the app, so this lives in a file-protected, backup-excluded JSON file in
// Application Support, not `UserDefaults`.
import Foundation

/// One detected "the bank's stated balance disagrees with what Ghawazi's ledger expected" event —
/// evidence of a transaction the app never tracked. See `BankBalanceReconciler.evaluate` for how this is
/// derived.
public struct BalanceAdjustmentAlert: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let accountId: UUID
    /// Signed delta = the bank's stated balance − the balance Ghawazi's ledger expected, in minor units
    /// of `currencyCode`. Positive ⇒ money arrived the app never tracked; negative ⇒ money left the app
    /// never tracked. Never compared/mixed across currencies (see `BankBalanceReconciler.evaluate`).
    public let deltaMinor: Int64
    public let currencyCode: String
    /// The new (bank-stated) balance the account was adjusted to — the figure that now wins.
    public let newBalanceMinor: Int64
    /// The MESSAGE's own date (never ingestion/arrival time) — when the bank actually reported this,
    /// so the warning can honestly say "as of <this date>" rather than "just now".
    public let messageDate: Date
    /// When Ghawazi detected the gap (ingestion time) — distinct from `messageDate` for a late-forwarded
    /// message.
    public let detectedAt: Date
    public var isDismissed: Bool

    public init(
        id: UUID = UUID(),
        accountId: UUID,
        deltaMinor: Int64,
        currencyCode: String,
        newBalanceMinor: Int64,
        messageDate: Date,
        detectedAt: Date = Date(),
        isDismissed: Bool = false
    ) {
        self.id = id
        self.accountId = accountId
        self.deltaMinor = deltaMinor
        self.currencyCode = currencyCode
        self.newBalanceMinor = newBalanceMinor
        self.messageDate = messageDate
        self.detectedAt = detectedAt
        self.isDismissed = isDismissed
    }

    public var currency: Currency { Currency(code: currencyCode) }
    /// The magnitude of the untracked movement, always non-negative — pair with `moneyArrived` for the
    /// direction when presenting ("an untracked transaction of 12.500 OMR has left your account").
    public var delta: Money { Money(amountMinor: abs(deltaMinor), currency: currency) }
    public var newBalance: Money { Money(amountMinor: newBalanceMinor, currency: currency) }
    /// `true` when money ARRIVED that the app never tracked (a positive gap); `false` ⇒ money LEFT.
    public var moneyArrived: Bool { deltaMinor > 0 }
}

/// File-protected, backup-excluded persistence for a small, bounded, dismissible ring of adjustment
/// alerts. Mirrors `BalanceHistoryStore`'s shape (`load`/`save`/`append`) and at-rest posture.
public enum BalanceAdjustmentAlertStore {

    /// Bounded ring — a working set of recent warnings, not a permanent ledger (the permanent record of
    /// the correction lives in `BalanceHistoryStore`, which `IngestionService` also appends to).
    public static let maxEntries = 50

    /// `…/Application Support/Ghawazi/balance-adjustment-alerts.json` in the app container.
    nonisolated public static var defaultFileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("balance-adjustment-alerts.json")
    }

    public static func load(fileURL: URL = defaultFileURL) -> [BalanceAdjustmentAlert] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([BalanceAdjustmentAlert].self, from: data) else {
            return []
        }
        return decoded
    }

    public static func save(_ alerts: [BalanceAdjustmentAlert], fileURL: URL = defaultFileURL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(alerts) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// Serializes the load → append → save compound so a burst of background ingests can't lose a
    /// concurrent append (mirrors `BalanceHistoryStore.appendLock`).
    nonisolated(unsafe) private static let appendLock = NSLock()

    /// Append one alert and persist, bounding the ring to `maxEntries` (oldest ages out first).
    /// Idempotent by construction from the caller's side: `IngestionService` only ever calls this once
    /// per genuinely NEW stored transaction (the dedupe ledger guarantees a re-ingested message never
    /// reaches this call a second time), so a re-forwarded SMS never produces a second warning.
    public static func append(_ alert: BalanceAdjustmentAlert, fileURL: URL = defaultFileURL) {
        appendLock.lock(); defer { appendLock.unlock() }
        var alerts = load(fileURL: fileURL)
        alerts.append(alert)
        if alerts.count > maxEntries { alerts.removeFirst(alerts.count - maxEntries) }
        save(alerts, fileURL: fileURL)
    }

    /// Undismissed alerts, newest-detected first — what the Home banner renders.
    public static func active(fileURL: URL = defaultFileURL) -> [BalanceAdjustmentAlert] {
        load(fileURL: fileURL).filter { !$0.isDismissed }.sorted { $0.detectedAt > $1.detectedAt }
    }

    /// Mark one alert dismissed. Persistent — the banner stays gone across relaunches ("persistent,
    /// dismissible" per the product requirement), not just for the current session.
    public static func dismiss(_ id: UUID, fileURL: URL = defaultFileURL) {
        appendLock.lock(); defer { appendLock.unlock() }
        var alerts = load(fileURL: fileURL)
        guard let index = alerts.firstIndex(where: { $0.id == id }) else { return }
        alerts[index].isDismissed = true
        save(alerts, fileURL: fileURL)
    }

    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
