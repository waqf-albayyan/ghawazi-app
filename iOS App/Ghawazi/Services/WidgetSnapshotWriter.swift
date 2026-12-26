// FB1-60 — app-side glue that computes the dashboard figures and publishes the widget snapshot.
//
// Use the same balance and spending services as Home. Tier is legacy snapshot metadata only.
import Foundation
import WidgetKit

public enum WidgetSnapshotWriter {
    // A lock/duress mask must win over computations already running in this process.
    // Hold the lock only for publication, never during the ledger scan.
    private final class Publication: @unchecked Sendable {
        private let lock = NSLock()
        private var revision = 0

        func begin() -> Int {
            lock.withLock {
                revision &+= 1
                return revision
            }
        }

        func write(_ snapshot: WidgetSnapshot, request: Int) -> Bool {
            lock.withLock {
                guard request == revision, !Task.isCancelled else { return false }
                return WidgetSnapshotStore.write(snapshot)
            }
        }

        func mask(_ snapshot: WidgetSnapshot) {
            lock.withLock {
                revision &+= 1
                if !WidgetSnapshotStore.write(snapshot) { WidgetSnapshotStore.removeSnapshotFile() }
            }
        }
    }

    private static let publication = Publication()

    /// The intent already committed its transaction. A failure here must never turn that
    /// success into a retryable insert, or overwrite the widget with a fabricated zero.
    @MainActor static func refreshAfterIntent(accounts: any AccountRepository, transactions: any TransactionRepository) async {
        let lock = KeychainAppLockEnabledStore()
        guard case .value(false) = lock.loadDetailed() else { return }
        let identity = transactions as? any BalanceCheckpointIdentitySource
        let before = await identity?.checkpointIdentity()
        let loadedAccounts = try? await accounts.fetchAll()
        let history = try? await transactions.fetchAll()
        let anchors = try? LedgerReadFiles.balanceSnapshots()
        let after = await identity?.checkpointIdentity()
        guard case .value(false) = lock.loadDetailed() else { return }
        let hidden = UserDefaults.standard.bool(forKey: HomeViewModel.balanceHiddenDefaultsKey)
        if hidden { publishDecoyMask(); return }
        guard let loadedAccounts, before?.storeUUID == after?.storeUUID,
              before?.epoch == after?.epoch, (after?.epoch ?? 0) >= 0 else { return }
        let scope = BalanceScope.combinedAll
        write(scope: scope, scopeLabel: scope.displayLabel(accounts: loadedAccounts),
              accounts: loadedAccounts, transactions: history, snapshots: anchors, isBalanceHidden: false)
    }

    /// Compute balance + today's spend for `scope` and publish the snapshot, then reload the widget
    /// timelines. Pure inputs, so it's safe to call off the main actor.
    ///
    /// SH-028 — when `decoyActive` is true (the lock screen resolved a `.duress` PIN / the app entered
    /// decoy mode) we publish a fully masked snapshot instead of the real figures, so the Home-Screen
    /// widget can't leak real balances/spend under coercion. This is additive: the default `false`
    /// preserves the existing publish path.
    ///
    /// Tier is compatibility metadata for earlier widgets.
    public static func write(
        scope: BalanceScope,
        scopeLabel: String,
        accounts: [Account]?,
        transactions: [Transaction]?,
        snapshots: [BalanceSnapshot]?,
        isBalanceHidden: Bool,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,
        decoyActive: Bool = false,
        resolvedTier: Tier? = nil
    ) {
        // SH-028: under decoy/duress, never compute or publish real figures — emit the masked snapshot
        // and return. Keeping the short-circuit BEFORE the BalanceService/HomeViewModel calls means the
        // real `amountMinor` never reaches the App-Group plist the widget reads.
        guard !decoyActive, !isBalanceHidden else {
            publishDecoyMask(resolvedTier: resolvedTier, now: now, calendar: calendar)
            return
        }
        guard let accounts, let transactions, let snapshots, !Task.isCancelled else { return }

        let request = publication.begin()
        let currencies = Dictionary(scope.resolve(against: accounts).map { ($0.id, $0.currency) },
                                    uniquingKeysWith: { first, _ in first })
        let balance = BalanceService().balance(
            for: scope, accounts: accounts, transactions: transactions, snapshots: snapshots)
        let today = HomeViewModel.todaySpend(
            transactions: transactions.filter {
                $0.status == .posted && $0.linkedTransferId == nil && currencies[$0.accountId] == $0.amount.currency
            }, now: now, calendar: calendar,
            transferCategoryIds: transferCategoryIds())
        publish(request: request, balance: balance, today: today, scopeLabel: scopeLabel, isBalanceHidden: isBalanceHidden,
                now: now, calendar: calendar, resolvedTier: resolvedTier)
    }

    /// PF-I — analytic-row overload for callers that already hold the lightweight PERF-31 projection
    /// (`RootTabView`'s coalesced foreground refresh) instead of full `[Transaction]` domain models, so
    /// publishing the widget snapshot never forces a second full-column fetch. Same decoy short-circuit
    /// and identical balance/today-spend arithmetic as the `transactions:` overload above (via the shared
    /// `BalanceService`/`HomeViewModel` row-based overloads) — `ForegroundFetchProjectionTests` pins the
    /// two as producing identical `WidgetSnapshot`s from equivalent data.
    public static func write(
        scope: BalanceScope,
        scopeLabel: String,
        accounts: [Account]?,
        rows: [TransactionAnalyticRow]?,
        snapshots: [BalanceSnapshot]?,
        isBalanceHidden: Bool,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar,
        decoyActive: Bool = false,
        resolvedTier: Tier? = nil
    ) {
        guard !decoyActive, !isBalanceHidden else {
            publishDecoyMask(resolvedTier: resolvedTier, now: now, calendar: calendar)
            return
        }
        guard let accounts, let rows, let snapshots, !Task.isCancelled else { return }

        let request = publication.begin()
        let currencies = Dictionary(scope.resolve(against: accounts).map { ($0.id, $0.currency) },
                                    uniquingKeysWith: { first, _ in first })
        let balance = BalanceService().balance(
            for: scope, accounts: accounts, rows: rows, snapshots: snapshots)
        let today = HomeViewModel.todaySpend(
            rows: rows.filter {
                $0.status == .posted && currencies[$0.accountId] == $0.amount.currency
            }, now: now, calendar: calendar, transferCategoryIds: transferCategoryIds())
        publish(request: request, balance: balance, today: today, scopeLabel: scopeLabel, isBalanceHidden: isBalanceHidden,
                now: now, calendar: calendar, resolvedTier: resolvedTier)
    }

    /// J2-05 (addendum) — `HomeViewModel.todaySpend` takes a `transferCategoryIds` param so "today's
    /// spend" excludes transfer-category legs (ATM/CDM withdrawals, account-to-account moves), matching
    /// HomeView's own card. The widget must apply the SAME exclusion or its "today" figure silently
    /// disagrees with the app's. Categories are the app-wide static catalog (not per-user data, see
    /// `HomeView`'s identical `Set(categories.filter { $0.direction == .transfer }.map(\.id))`), so it's
    /// computed here directly rather than threading a new parameter through every call site.
    private static func transferCategoryIds() -> Set<UUID> {
        Set(SampleData.categories.filter { $0.direction == .transfer }.map(\.id))
    }

    /// Shared tail of both `write` overloads: build the `WidgetSnapshot` from already-computed
    /// balance/today-spend figures and publish it. Keeping this one place is what guarantees the
    /// `transactions:` and `rows:` overloads can never drift on the snapshot's shape.
    private static func publish(
        request: Int,
        balance: BalanceResult,
        today: TodaySpend,
        scopeLabel: String,
        isBalanceHidden: Bool,
        now: Date,
        calendar: Calendar,
        resolvedTier: Tier?
    ) {
        let snapshot = WidgetSnapshot(
            balance: balance.totals.map(money),
            todaySpend: today.totals.map(money),
            todayCount: today.count,
            scopeLabel: scopeLabel,
            isBalanceHidden: isBalanceHidden,
            tierRaw: (resolvedTier ?? .free).rawValue,
            updatedAt: now,
            // J5-09 — the calendar `todaySpend`/`todayCount` were actually bucketed against (Asia/Muscat),
            // so the widget's own midnight-rollover check can agree with the app instead of using
            // `Calendar.current` and disagreeing on "today" for any device off UTC+4.
            reportTimeZoneIdentifier: calendar.timeZone.identifier
        )
        guard publication.write(snapshot, request: request) else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// SH-028 — publish a masked/zeroed snapshot and reload the widget timelines. Call this when the app
    /// enters decoy/duress mode (and on every snapshot refresh while it stays engaged) so the Home-Screen
    /// widget shows no real figures. `isBalanceHidden` is forced on so even the masked structure renders
    /// as hidden, and amounts are emptied (not just visually blurred) — there's no real `amountMinor` in
    /// the plist to recover.
    public static func publishDecoyMask(
        scopeLabel: String = "",
        resolvedTier: Tier? = nil,
        now: Date = Date(),
        calendar: Calendar = ReportingService.reportCalendar
    ) {
        let snapshot = WidgetSnapshot(
            balance: [],
            todaySpend: [],
            todayCount: 0,
            scopeLabel: "",
            isBalanceHidden: true,
            // Preserve the wire format without retaining an account label or financial figures.
            tierRaw: (resolvedTier ?? .free).rawValue,
            updatedAt: now,
            reportTimeZoneIdentifier: calendar.timeZone.identifier   // J5-09
        )
        // J5-12: `write` now reports success. A FAILED mask write is the dangerous case — it means
        // whatever real snapshot was on disk before is STILL there, and `reloadAllTimelines()` below would
        // render it. Fall back to removing the snapshot file outright so the widget has nothing to read
        // (safe placeholder) rather than stale real figures under decoy/lock.
        publication.mask(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }

    private static func money(_ m: Money) -> WidgetMoney {
        WidgetMoney(amountMinor: m.amountMinor, currencyCode: m.currency.code, scale: m.currency.minorUnitScale)
    }
}
