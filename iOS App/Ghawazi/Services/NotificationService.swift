// The Apple-plumbing layer for proactive alerts (items 54–60): requests notification permission
// LAZILY (only when the user enables their first alert), localizes an `AlertDecision` in the live
// locale (Arabic-first), and schedules it via UNUserNotificationCenter. All decision logic lives in
// the pure `NotificationDecisionEngine`; this type only bridges decisions to the OS.
//
// Offline-first: scheduling a local notification needs no network. Calm: nothing is requested or
// fired until the user opts in (see `NotificationPreferences`), permission is asked once, and a
// denied/undetermined state simply means we never schedule (no nagging, no crash).
import Foundation
import UserNotifications

/// The slice of `UNUserNotificationCenter` we use, abstracted so the scheduling/permission flow is
/// unit-testable without the real notification center (which a test host can't grant).
public protocol NotificationCenter: Sendable {
    /// Current authorization status (so we can avoid scheduling when not authorized).
    func authorizationStatus() async -> UNAuthorizationStatus
    /// Request authorization for the given options; returns whether it was granted.
    func requestAuthorization(options: UNAuthorizationOptions) async -> Bool
    /// Add a request; a thrown error is swallowed by callers (best-effort, never blocks ingestion).
    func add(_ request: UNNotificationRequest) async throws
    /// Cancel pending requests by identifier (used to de-dupe / clear stale digests).
    func removePending(identifiers: [String])
    /// SEC-348: drop EVERY pending and already-delivered notification. Used on sign-out / account deletion /
    /// stealth-on so scheduled alerts (and any banners still in Notification Center) can't leak the prior
    /// user's financial activity to whoever holds the device next.
    func removeAll()
}

/// Live adapter over the shared `UNUserNotificationCenter`.
public struct LiveNotificationCenter: NotificationCenter {
    public init() {}

    public func authorizationStatus() async -> UNAuthorizationStatus {
        guard !LocalAcceptancePolicy.isEnabled else { return .denied }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    public func requestAuthorization(options: UNAuthorizationOptions) async -> Bool {
        guard !LocalAcceptancePolicy.isEnabled else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: options)) ?? false
    }

    public func add(_ request: UNNotificationRequest) async throws {
        guard !LocalAcceptancePolicy.isEnabled else { return }
        try await UNUserNotificationCenter.current().add(request)
    }

    public func removePending(identifiers: [String]) {
        guard !LocalAcceptancePolicy.isEnabled else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    public func removeAll() {
        guard !LocalAcceptancePolicy.isEnabled else { return }
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }
}

/// Schedules proactive alerts. `@MainActor` so it can be held in `AppEnvironment` and read by SwiftUI,
/// mirroring the other services; all the OS work is async and off-loaded to the injected center.
@MainActor
public final class NotificationService: ObservableObject {

    private let center: any NotificationCenter
    /// Stateless, `Sendable` pure-logic engine — one shared value, not a per-instance allocation, and
    /// `nonisolated` so it needn't hop the `@MainActor` (PERF-279).
    private nonisolated static let engine = NotificationDecisionEngine()
    /// `UNUserNotificationCenter` exposes synchronous removal APIs that can wait indefinitely on its
    /// XPC service. A dedicated serial GCD queue bounds that blockage to one non-cooperative worker;
    /// Swift's cooperative executor remains available for unrelated async work.
    private nonisolated static let pendingRemovalQueue = DispatchQueue(
        label: "net.binjamshid.ghawazi.notification-removal",
        qos: .userInitiated
    )
    private let preferences: NotificationPreferences
    private let locale: Locale
    /// SEC-184/344 — whether stealth (hide-balances) mode is on. When it is, notification content is
    /// masked to neutral, amount-free copy so a banner on the lock screen never reveals a balance,
    /// amount, or merchant. Injectable for tests; defaults to the same key the Home eye + Settings use.
    private let isStealth: @Sendable () -> Bool
    /// Feature B PRIVACY — whether a transaction's account is hidden or its category is privacy-locked
    /// (`HiddenAccountStore`/`CategoryPrivacyLockStore`), independent of the global stealth preference.
    /// Injectable for tests; defaults to the real on-device stores' `nonisolated` accessors (safe from
    /// the background ingestion path with no live store instance).
    private let isSensitiveAccount: @Sendable (_ accountId: UUID, _ categoryId: UUID?) -> Bool

    public init(
        center: any NotificationCenter = LiveNotificationCenter(),
        preferences: NotificationPreferences,
        locale: Locale = .current,
        isStealth: @escaping @Sendable () -> Bool = { UserDefaults.standard.bool(forKey: StealthGate.stealthDefaultsKey) },
        isSensitiveAccount: @escaping @Sendable (_ accountId: UUID, _ categoryId: UUID?) -> Bool = { accountId, categoryId in
            if HiddenAccountStore.persistedHiddenIds().contains(accountId) { return true }
            if let categoryId, CategoryPrivacyLockStore.persistedLockedIds().contains(categoryId) { return true }
            return false
        }
    ) {
        self.center = center
        self.preferences = preferences
        self.locale = locale
        self.isStealth = isStealth
        self.isSensitiveAccount = isSensitiveAccount
    }

    // MARK: - Permission (requested lazily)

    /// Ensure we have notification permission, requesting it ONCE if still undetermined. Returns whether
    /// we are authorized afterwards. Call this from the toggle's `onChange` the moment the user enables
    /// their first alert — never at launch — so the OS prompt appears in context. A denied state returns
    /// `false` and we simply never schedule (the Settings footer points the user to system settings).
    @discardableResult
    public func ensurePermission() async -> Bool {
        switch await center.authorizationStatus() {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            // Provisional (quiet) authorization keeps it calm: alerts arrive silently in Notification
            // Center first, and the user can promote them — no loud interruption on opt-in.
            return await center.requestAuthorization(options: [.alert, .sound, .badge, .provisional])
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Scheduling

    /// Localize and immediately schedule a decided alert (trigger `nil` = deliver now). Best-effort:
    /// gated on the per-kind opt-in and on authorization; a not-authorized or opted-out state is a
    /// silent no-op so the caller (often the background ingestion path) never has to branch.
    public func schedule(_ decision: AlertDecision, at trigger: UNNotificationTrigger? = nil) async {
        guard isEnabled(decision.kind), await ensurePermission() else { return }
        let content = makeContent(for: decision)
        let request = UNNotificationRequest(identifier: decision.id, content: content, trigger: trigger)
        try? await center.add(request)
    }

    /// Schedule several decisions (e.g. a multi-currency digest, or several planned-payment reminders).
    ///
    /// PERF-253/317: coalesce the batch instead of scheduling each item individually. The prior code
    /// looped `await schedule(decision)`, which for N decisions repeated the per-kind gate AND the
    /// `ensurePermission()` OS round-trip N times. Here we (1) drop opted-out kinds, (2) dedupe by `id`
    /// — the scheduler's stable de-dupe key — so a re-forwarded batch never enqueues the same alert
    /// twice, then (3) check permission ONCE for the whole batch before touching the OS.
    /// `UNUserNotificationCenter` has no batch-add API, so the individual `add`s remain, but the
    /// expensive gating is now paid once per batch rather than once per decision.
    public func schedule(_ decisions: [AlertDecision], at trigger: UNNotificationTrigger? = nil) async {
        // Gate + dedupe up front, preserving first-seen order, before any OS work.
        var seen = Set<String>()
        let requests: [UNNotificationRequest] = decisions.compactMap { decision in
            guard isEnabled(decision.kind), seen.insert(decision.id).inserted else { return nil }
            let content = makeContent(for: decision)
            return UNNotificationRequest(identifier: decision.id, content: content, trigger: trigger)
        }
        guard !requests.isEmpty, await ensurePermission() else { return }
        for request in requests { try? await center.add(request) }
    }

    /// Cancel any pending requests for the given decisions (e.g. clear an outdated digest before
    /// scheduling a fresh one).
    public func cancel(_ identifiers: [String]) async {
        guard !identifiers.isEmpty else { return }
        // iOS 27's notification XPC service can take an unbounded synchronous wait here (observed on a
        // fresh simulator as well as an existing one). Keep the ordering guarantee — callers still wait
        // for stale requests to be removed before adding replacements — without pinning the main actor
        // or occupying Swift's cooperative executor while the OS service responds.
        let center = self.center
        await withCheckedContinuation { continuation in
            Self.pendingRemovalQueue.async {
                center.removePending(identifiers: identifiers)
                continuation.resume()
            }
        }
    }

    /// SEC-348: clear ALL scheduled and delivered notifications. Call this on sign-out, account deletion,
    /// and when stealth (hide-balances) mode is turned on, so previously scheduled alerts — planned-payment
    /// reminders, digests, salary/large-transaction nudges — can't fire (or linger in Notification Center)
    /// and reveal the prior user's financial activity to whoever holds the device next. Also resets the
    /// in-memory digest bookkeeping so the next recompute starts from a clean slate.
    public func clearAll() {
        center.removeAll()
        lastDigestIds.removeAll()
    }

    // MARK: - Convenience hooks (wire these from ingestion / scene changes)

    /// Per-transaction evaluation after a successful ingest: large-transaction, unusual-spend, salary,
    /// and (Feature B) the background parse-outcome notification. `history` is the user's recent
    /// same-currency debits (excluding `tx`); pass the resolved `expectedSalary`/`largeThreshold` from
    /// preferences. All are independently gated.
    ///
    /// **Feature B — successful/needs-review parse notifications.** Fires only for `source ==
    /// .shortcutsSMS` (the automatic background-ingestion path — the product's headline, premium
    /// `.autoInput` convenience): a high-confidence parse gets the "recorded" notification; a
    /// low-confidence one gets the distinct "needs review" notification instead. Deliberately NOT for
    /// manual entry or bulk imports (CSV/statement/email) — the user is already looking at the app for
    /// those, so a notification would just be noise/a storm; callers for those paths should not pass
    /// `.shortcutsSMS` here (the default matches the one production call site, `ForwardMessageIntent`).
    /// `accountName`/`categoryName` are optional, caller-resolved display strings (nil degrades to a
    /// generic "your account" / no-category body rather than failing to notify at all).
    public func evaluateIngested(
        _ tx: Transaction,
        history: [Transaction],
        largeThreshold: Money?,
        expectedSalary: Money?,
        source: ImportSource = .shortcutsSMS,
        accountName: String? = nil,
        categoryName: String? = nil
    ) async {
        // PERF-317: collect this transaction's decisions and schedule them as ONE coalesced batch, so a
        // single ingest pays one permission check instead of one per decision (was up to three).
        var decisions: [AlertDecision] = []
        if let threshold = largeThreshold ?? preferences.largeThreshold(in: tx.amount.currency),
           let decision = Self.engine.largeTransaction(for: tx, threshold: threshold) {
            decisions.append(decision)
        }
        if let decision = Self.engine.unusualSpend(for: tx, history: history) {
            decisions.append(decision)
        }
        if let decision = Self.engine.salaryReceived(for: tx, expected: expectedSalary) {
            decisions.append(decision)
        }
        if source == .shortcutsSMS {
            let sensitive = isSensitiveAccount(tx.accountId, tx.categoryId)
            switch tx.confidence.level {
            case .high:
                decisions.append(Self.engine.transactionParsed(
                    for: tx, accountName: accountName, categoryName: categoryName, isSensitive: sensitive))
            case .low:
                decisions.append(Self.engine.parseNeedsReview(for: tx, isSensitive: sensitive))
            case .medium:
                break   // accepted quietly, inspectable in-app — no notification (product principle).
            }
        }
        await schedule(decisions)
    }

    /// Alert that a re-forwarded message was detected as a duplicate and safely skipped.
    public func notifyDuplicateSkipped(_ tx: Transaction) async {
        await schedule(Self.engine.duplicateDetected(skipped: tx))
    }

    /// A single gentle review-queue nudge.
    public func notifyReviewQueue(pendingCount: Int) async {
        if let decision = Self.engine.reviewQueueNudge(pendingCount: pendingCount) { await schedule(decision) }
    }

    /// Bank-balance-supersedes-ledger (2026-07-31) — the OPTIONAL push counterpart to the persistent
    /// in-app `BalanceAdjustmentAlert` banner (`BalanceAdjustmentAlertStore`), which is the REQUIRED,
    /// always-shown surface for this warning. This push is opt-in like every other alert kind
    /// (`untrackedBalanceChange`), so a caller (the composition root) can fire it right after recording
    /// the alert without duplicating the eligibility/confidence/account checks — those already happened
    /// in `BankBalanceReconciler`/`IngestionService` before the alert was ever created.
    public func notifyUntrackedBalanceChange(_ alert: BalanceAdjustmentAlert, accountName: String, isSensitive: Bool = false) async {
        await schedule(Self.engine.untrackedBalanceChange(
            accountName: accountName, delta: alert.delta, moneyArrived: alert.moneyArrived,
            messageDate: alert.messageDate, isSensitive: isSensitive
        ))
    }

    /// Schedule reminders for planned payments due soon.
    public func scheduleReminders(_ payments: [NotificationDecisionEngine.PlannedPayment], now: Date = Date()) async {
        // SYS-01: fire each reminder AT the due date (09:00, Gulf calendar), not immediately. The prior
        // code passed the default `trigger = nil`, so every in-window reminder delivered the instant it was
        // scheduled. We pair each decision back to its payment by id and attach a calendar trigger; a
        // reminder whose fire time is already past (e.g. due earlier today) falls back to immediate.
        let decisions = Self.engine.plannedPaymentReminders(payments: payments, now: now)
        await cancel(decisions.map(\.id))   // recompute cleanly; never double-fire a rescheduled reminder
        let byId = Dictionary(payments.map { ("planned.\($0.id)", $0) }, uniquingKeysWith: { a, _ in a })
        for decision in decisions {
            let trigger = byId[decision.id].flatMap { Self.dueDateTrigger(for: $0.dueDate, now: now) }
            await schedule(decision, at: trigger)
        }
    }

    /// SYS-01: a one-shot calendar trigger at 09:00 (Gulf calendar) on `dueDate`. Returns `nil` when that
    /// moment is already in the past, so a same-day/overdue reminder still delivers immediately.
    static func dueDateTrigger(for dueDate: Date, now: Date) -> UNNotificationTrigger? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .current
        let day = calendar.startOfDay(for: dueDate)
        guard let fireAt = calendar.date(byAdding: DateComponents(hour: 9), to: day), fireAt > now else { return nil }
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireAt)
        return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
    }

    /// Last-scheduled digest ids, keyed by period scope (`digest.<cadence>.<periodToken>`), so a recompute
    /// of the same period can cancel *every* line it previously scheduled — not only the ids present in the
    /// fresh set. See `scheduleDigest` (SYS-02).
    private var lastDigestIds: [String: [String]] = [:]

    /// Build and schedule the spend digest for the window of debits passed (e.g. yesterday's, or the
    /// just-closed week's). Cancels the prior digest for the same period first so a recompute never
    /// double-fires — and never leaves a stale line for a currency that dropped out this period.
    public func scheduleDigest(debits: [Transaction], periodToken: String) async {
        let decisions = Self.engine.spendDigest(debits: debits, cadence: preferences.digestCadence, periodToken: periodToken)
        let scope = "digest.\(preferences.digestCadence.rawValue).\(periodToken)"
        let freshIds = decisions.map(\.id)
        let predecessor = digestReplacementTails[scope]
        digestReplacementSequence &+= 1
        let token = digestReplacementSequence
        let replacement = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { return }
            await self.replaceDigest(decisions: decisions, scope: scope, freshIds: freshIds)
        }
        digestReplacementTails[scope] = replacement
        digestReplacementTokens[scope] = token
        await replacement.value
        if digestReplacementTokens[scope] == token {
            digestReplacementTails[scope] = nil
            digestReplacementTokens[scope] = nil
        }
    }

    /// The complete cancel → bookkeeping → add transaction for one digest scope. Callers chain these
    /// per scope, so a newer recompute cannot read stale ids or overtake an in-flight replacement while
    /// the OS cancellation call is suspended.
    private func replaceDigest(decisions: [AlertDecision], scope: String, freshIds: [String]) async {
        // SYS-02: cancel the union of what we scheduled last time for this period and the new set. Cancelling
        // only `freshIds` would leave a stale pending digest for a currency the user no longer spent in this
        // period (its id isn't in the recomputed set), so that outdated line would still fire.
        let stale = lastDigestIds[scope] ?? []
        await cancel(Array(Set(stale).union(freshIds)))
        lastDigestIds[scope] = freshIds
        await schedule(decisions)
    }

    /// Per-scope promise tails serialize digest replacement across suspension points. The token map lets
    /// a completed task clean up only if no newer replacement has already installed a successor.
    private var digestReplacementTails: [String: Task<Void, Never>] = [:]
    private var digestReplacementTokens: [String: UInt64] = [:]
    private var digestReplacementSequence: UInt64 = 0

    // MARK: - Private

    private func isEnabled(_ kind: AlertKind) -> Bool {
        switch kind {
        case .largeTransaction:       return preferences.largeTransactionEnabled
        case .unusualSpend:           return preferences.unusualSpendEnabled
        case .salaryReceived:         return preferences.salaryReceivedEnabled
        case .plannedPaymentReminder: return preferences.plannedPaymentEnabled
        case .reviewQueueNudge:       return preferences.reviewQueueEnabled
        case .duplicateDetected:      return preferences.duplicateEnabled
        // The per-message "needs review" alert shares the backlog-nudge toggle (same underlying concern).
        case .parseNeedsReview:       return preferences.reviewQueueEnabled
        case .transactionParsed:      return preferences.transactionParsedEnabled
        case .untrackedBalanceChange: return preferences.untrackedBalanceEnabled
        case .spendDigest:            return preferences.digestCadence != .off
        }
    }

    func makeContent(for decision: AlertDecision) -> UNMutableNotificationContent {   // internal for tests (SEC-184/344)
        let content = UNMutableNotificationContent()
        // SEC-184/344: under stealth, never render the amount/merchant arguments — emit neutral copy so a
        // lock-screen banner reveals nothing. The tap still opens the app to the relevant surface.
        // PRIVACY (Feature B): `decision.isSensitive` masks a SPECIFIC decision the same way regardless of
        // the global stealth preference — set when the transaction it's about belongs to a hidden account
        // or a privacy-locked category (see `AlertDecision.isSensitive`'s doc comment).
        if isStealth() || decision.isSensitive {
            content.title = localized("notif.masked.title")
            content.body = localized("notif.masked.body")
        } else if Self.hidesPreviewAmount(decision.kind) {
            // SEC-349: an upcoming-payment reminder carries the due amount in its body, which iOS renders in
            // a lock-screen preview whenever the device's "Show Previews" setting isn't "Never". Even with
            // stealth OFF, that leaks the amount on a locked device. Keep the reminder actionable but
            // amount-free on the lock screen: show the neutral "tap to view" body and stash the pre-rendered
            // amount in `userInfo` (never surfaced by the OS) so the in-app tap handler can reveal it behind
            // the device unlock. The title stays as the decision's own copy.
            content.title = localized(decision.titleKey)
            content.body = localized("notif.masked.body")
            if let amount = decision.bodyArguments.last {
                content.userInfo["hiddenAmount"] = amount
            }
        } else {
            content.title = localized(decision.titleKey)
            content.body = localizedBody(decision.bodyKey, arguments: decision.bodyArguments)
        }
        content.sound = .default
        // The category id lets the app react to a tap deterministically (e.g. open Review for a nudge).
        content.categoryIdentifier = decision.kind.rawValue
        return content
    }

    /// SEC-349: kinds whose body would otherwise print a money amount into a lock-screen preview. For these
    /// we suppress the amount from the visible body (see `makeContent`) and reveal it only inside the app.
    private static func hidesPreviewAmount(_ kind: AlertKind) -> Bool {
        kind == .plannedPaymentReminder
    }

    /// Resolve a key in the SERVICE's locale (Arabic-first when the user's locale is Arabic), not just
    /// the process default, mirroring how `UpgradePrompt`/`Category` localize.
    private func localized(_ key: String) -> String {
        String(localized: String.LocalizationValue(key), locale: locale)
    }

    private func localizedBody(_ key: String, arguments: [String]) -> String {
        let format = localized(key)
        guard !arguments.isEmpty else { return format }
        // SYS-06: `String(format:arguments:)` reads past the argument list when the localized template's
        // placeholder count doesn't match `arguments.count` (a translation dropping/adding a `%@`, or a
        // stray `%` in a bad translation) — undefined behavior that can crash or emit garbage. Only apply
        // the format when the counts agree; otherwise fall back to a safe, non-crashing join. Argument
        // strings themselves are safe here because they're substituted for `%@`/`%n$@`, never parsed as
        // format specifiers, so a merchant name containing `%` can't corrupt output.
        guard Self.placeholderCount(in: format) == arguments.count else {
            return arguments.joined(separator: " · ")
        }
        return String(format: format, locale: locale, arguments: arguments)
    }

    /// Count the `%@`/`%n$@` string placeholders in a localized format template, skipping escaped `%%`.
    /// Used to detect a template whose specifier count diverges from the supplied argument count before
    /// handing them to `String(format:)`, which otherwise reads past the argument list.
    static func placeholderCount(in format: String) -> Int {
        var count = 0
        let scalars = Array(format.unicodeScalars)
        var i = 0
        while i < scalars.count {
            guard scalars[i] == "%" else { i += 1; continue }
            var j = i + 1
            // `%%` is a literal percent, not a placeholder.
            if j < scalars.count, scalars[j] == "%" { i = j + 1; continue }
            // Optional positional prefix `n$` (e.g. `%1$@`).
            while j < scalars.count, scalars[j] >= "0", scalars[j] <= "9" { j += 1 }
            if j < scalars.count, scalars[j] == "$" { j += 1 }
            // We only emit `%@` string specifiers from the engine; count those.
            if j < scalars.count, scalars[j] == "@" { count += 1 }
            i = j + 1
        }
        return count
    }
}
