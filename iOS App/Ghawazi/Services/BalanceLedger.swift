// Running-balance memory used to corroborate a parse: does prior_balance ± amount equal the new balance?
import Foundation

/// Remembers the last known balance per account so a freshly parsed transaction can be **reconciled**
/// against it (v0.13.7): if `prior_balance ∓ amount == the message's stated new balance`, the amount and
/// direction are almost certainly correct — a wrong amount would not reconcile — so the parse is boosted
/// to high confidence and auto-accepted. A *mismatch* is treated as weak evidence (an unseen transaction
/// from another channel also breaks the chain), so it never lowers confidence — reconciliation only ever
/// *raises* it. Pure value type, `Codable` so a host can persist it across launches (the chain is only
/// useful if it survives relaunches). Same-currency only; out-of-order (older) messages don't reconcile
/// and don't overwrite a newer known balance.
public struct BalanceLedger: Codable, Sendable, Equatable {

    /// The last known balance for one account.
    struct Entry: Codable, Equatable {
        var balanceMinor: Int64
        var currencyCode: String
        var date: Date
    }

    /// Aggregate per-account "last known balance" — what `knownBalance(accountId:)`/`snapshots()`/the
    /// balance display and projections read. Unaffected by the JI-16 per-reference chain below: every
    /// account keeps exactly one anchor here, by its own real `accountId`, as before.
    private var entries: [UUID: Entry] = [:]

    /// JI-16 — a SEPARATE chain, keyed by `refKey(accountId:accountRef:)`, used only to decide whether a
    /// message's stated balance *corroborates* its own prior. Several distinct real cards/senders that
    /// all resolve to ONE shared `accountId` (the unmapped "inbox" — JI-09) previously shared a single
    /// `entries` chain, so one card's balance falsely corroborated another's. Scoping the corroboration
    /// check to `(accountId, accountRef)` — while `entries` keeps tracking the plain per-account anchor
    /// for display — fixes that without changing `knownBalance`/`snapshots` behavior for any account.
    private var refEntries: [String: Entry] = [:]

    public init() {}

    // MARK: - Codable (additive: `refEntries` may be absent in a ledger persisted before JI-16)

    private enum CodingKeys: String, CodingKey {
        case entries, refEntries
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.entries = try c.decodeIfPresent([UUID: Entry].self, forKey: .entries) ?? [:]
        self.refEntries = try c.decodeIfPresent([String: Entry].self, forKey: .refEntries) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(entries, forKey: .entries)
        try c.encode(refEntries, forKey: .refEntries)
    }

    /// JI-16: the chain key for a reconciliation check — `accountId` alone when no reference is known
    /// (unchanged behavior for a message with no card/account ref), else `accountId` scoped by the
    /// normalized reference, so two different refs sharing one `accountId` never corroborate each other.
    private static func refKey(accountId: UUID, accountRef: String?) -> String {
        guard let trimmed = accountRef?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return accountId.uuidString
        }
        return "\(accountId.uuidString)#\(trimmed.lowercased())"
    }

    /// Reconcile a parsed transaction against the running balance **and** update that balance.
    /// Returns `true` when it reconciles, `false` when it contradicts a known prior balance, and `nil`
    /// when there is no basis to judge (no parsed balance, currency mismatch, out-of-order, or a first
    /// message with no prior to check against). Only `true` should drive a confidence boost.
    ///
    /// **First message per chain (JI-16, was ACC-26).** A single message that states both amount and new
    /// balance is internally self-consistent — the only `prior` consistent with it is `parsedBalance −
    /// delta` — but that is NOT independent evidence: nothing outside the message itself corroborates it, so
    /// treating message one as `true` let a possibly-misread amount sail straight past review. We seed the
    /// chain with the back-computed prior and return `nil` (no boost, no penalty); the chain then corroborates
    /// genuinely from message two onward, when a *later* message's stated balance is checked against a prior
    /// that message did not itself supply.
    ///
    /// **`accountRef` (JI-16)** scopes the corroboration chain — see `refKey`. Omit it (or pass `nil`) for
    /// exactly the pre-JI-16 behavior on any account whose messages carry no reference.
    public mutating func reconcile(
        accountId: UUID,
        amount: Money,
        direction: TransactionDirection,
        parsedBalance: Money?,
        date: Date,
        accountRef: String? = nil
    ) -> Bool? {
        // No stated balance, or a currency we can't compare against the amount → nothing to reconcile.
        guard let parsedBalance, parsedBalance.currency.code == amount.currency.code else { return nil }

        let delta = direction.signedMinor(amount.amountMinor)

        // Always advance the AGGREGATE per-account anchor to the newest known value (never let an older
        // message overwrite a newer balance) — this is what `knownBalance`/`snapshots` read, unaffected by
        // the per-reference corroboration chain below.
        if let priorAggregate = entries[accountId] {
            if priorAggregate.date <= date {
                entries[accountId] = Entry(balanceMinor: parsedBalance.amountMinor,
                                           currencyCode: parsedBalance.currency.code, date: date)
            }
        } else {
            entries[accountId] = Entry(balanceMinor: parsedBalance.amountMinor,
                                       currencyCode: parsedBalance.currency.code, date: date)
        }

        let key = Self.refKey(accountId: accountId, accountRef: accountRef)
        let prior = refEntries[key]

        // First message on this chain: back-compute the implied prior and seed it, but do NOT
        // self-corroborate (JI-16) — return `nil` so this parse gets no confidence boost. The next
        // message on the same chain now has a real, message-external prior to reconcile against.
        guard let prior else {
            refEntries[key] = Entry(balanceMinor: parsedBalance.amountMinor,
                                    currencyCode: parsedBalance.currency.code, date: date)
            return nil
        }

        // Always advance the chain to the newest known value (never let an older message overwrite a
        // newer one). Done first so every code path below keeps the chain current.
        if prior.date <= date {
            refEntries[key] = Entry(balanceMinor: parsedBalance.amountMinor,
                                    currencyCode: parsedBalance.currency.code, date: date)
        }

        // Reconcile only against a same-currency prior that is not newer than this message.
        guard prior.currencyCode == amount.currency.code, prior.date <= date else { return nil }

        return prior.balanceMinor + delta == parsedBalance.amountMinor
    }

    /// FB1-33 — record a balance the **user** asserted ("yes, my real balance is X") as the authoritative
    /// anchor for an account, dated `date` (typically now). Unlike `reconcile`, this is not message-driven
    /// and always overwrites: the user is the source of truth here, so later transactions re-anchor from
    /// this figure. Same-currency math downstream still applies.
    public mutating func userConfirm(accountId: UUID, balance: Money, date: Date) {
        entries[accountId] = Entry(balanceMinor: balance.amountMinor,
                                   currencyCode: balance.currency.code, date: date)
    }

    // MARK: - NF-047 — manual balance adjustment / reconcile entry

    /// NF-047 — a **user-initiated** correction: "set this account to `target` as of `date`", returning the
    /// signed adjustment delta (`target − previous known balance`, or `target` itself when there is no prior
    /// anchor) so the caller can record an audit note ("adjusted by −12.500 OMR on …") without inventing a
    /// fake transaction. Distinct from FB1-33's prompt-driven `userConfirm`: this is the explicit manual
    /// reconcile entry. Writes the same authoritative anchor `userConfirm` does (re-anchoring later math) and
    /// is currency-safe — when a prior anchor exists in a *different* currency we cannot compute a meaningful
    /// delta, so we return `nil` for the delta but still re-anchor to the new figure.
    ///
    /// Deterministic, free, offline — pure value mutation, no AI, manual entry always works.
    @discardableResult
    public mutating func applyManualAdjustment(accountId: UUID, target: Money, date: Date) -> Money? {
        let prior = entries[accountId]
        userConfirm(accountId: accountId, balance: target, date: date)
        guard let prior else { return target }                       // no anchor ⇒ whole figure is the delta
        guard prior.currencyCode == target.currency.code else { return nil }  // cross-currency ⇒ no delta
        return Money(amountMinor: target.amountMinor - prior.balanceMinor, currency: target.currency)
    }

    /// The date of the last known balance for an account, if any (used to judge anchor staleness).
    public func knownBalanceDate(accountId: UUID) -> Date? { entries[accountId]?.date }

    /// The last known balance for an account (for tests / a future balance display).
    public func knownBalance(accountId: UUID) -> Money? {
        guard let entry = entries[accountId] else { return nil }
        return Money(amountMinor: entry.balanceMinor, currency: Currency(code: entry.currencyCode))
    }

    /// Expose the last-known per-account balances as `BalanceSnapshot`s so the balance display can anchor
    /// on the bank's stated balance plus transactions dated after it, instead of a zero-start running
    /// total (INF#43). `source` is provenance only here — the ledger doesn't track the channel and balance
    /// math ignores it. (The ledger stores only the code, so an unknown 3-decimal currency would re-derive
    /// its scale; the launch currencies are all in `Currency.knownScales`.)
    public func snapshots() -> [BalanceSnapshot] {
        entries.map { accountId, entry in
            BalanceSnapshot(
                accountId: accountId,
                balance: Money(amountMinor: entry.balanceMinor, currency: Currency(code: entry.currencyCode)),
                capturedAt: entry.date,
                source: .shortcutsSMS
            )
        }
    }

    // MARK: - NF-041 — recurring-aware balance projection

    /// One forward step on the projected balance curve: the running balance *after* a dated recurring
    /// occurrence is applied.
    public struct ProjectedPoint: Equatable, Sendable {
        public let date: Date
        public let balance: Money
        /// The recurring item that moved the balance to this point (the occurrence applied on `date`).
        public let itemId: UUID
        public init(date: Date, balance: Money, itemId: UUID) {
            self.date = date; self.balance = balance; self.itemId = itemId
        }
    }

    /// NF-041 — forward-project a single account's balance `days` into the future by walking every active
    /// `RecurringItem`'s occurrences (debits subtract, credits add) and applying each signed amount to the
    /// last-known balance, in date order. Answers "will I dip negative before payday?" deterministically and
    /// for free — no AI, integer minor-unit math only.
    ///
    /// Same-currency only: items whose amount currency differs from the anchor are skipped (we never apply
    /// implicit FX inside the chain). Returns `nil` when the account has no known balance to project from.
    /// Each due date that lands within the window contributes a point; a frequency that recurs more than once
    /// inside the window contributes a point per occurrence (capped to avoid a runaway loop).
    public func projectedBalance(
        accountId: UUID,
        items: [RecurringItem],
        days: Int,
        from now: Date = Date(),
        calendar: Calendar = .current
    ) -> (points: [ProjectedPoint], ending: Money)? {
        guard let anchor = knownBalance(accountId: accountId), days > 0 else { return nil }
        let horizon = calendar.date(byAdding: .day, value: days, to: now) ?? now

        // Collect every (date, signed-amount, itemId) occurrence inside (now, horizon] for this account.
        var occurrences: [(date: Date, deltaMinor: Int64, itemId: UUID)] = []
        for item in items where item.isActive
            && (item.accountId == accountId)
            && item.amount.currency == anchor.currency {
            for due in item.occurrences(through: horizon, calendar: calendar) where due > now {
                occurrences.append((due, item.direction.signedMinor(item.amount.amountMinor), item.id))
            }
        }

        occurrences.sort { $0.date < $1.date }

        var running = anchor.amountMinor
        var points: [ProjectedPoint] = []
        for occ in occurrences {
            running = BalanceService.saturatingAdd(running, occ.deltaMinor)
            points.append(ProjectedPoint(date: occ.date,
                                         balance: Money(amountMinor: running, currency: anchor.currency),
                                         itemId: occ.itemId))
        }
        return (points, Money(amountMinor: running, currency: anchor.currency))
    }

    /// NF-041 — the earliest projected date the balance goes below `Int64`-zero (or below an optional
    /// `floor`), i.e. when an account first dips negative before payday. `nil` when it never does within the
    /// window. Convenience over `projectedBalance` for the "runway" headline.
    public func firstShortfallDate(
        accountId: UUID,
        items: [RecurringItem],
        days: Int,
        floorMinor: Int64 = 0,
        from now: Date = Date(),
        calendar: Calendar = .current
    ) -> Date? {
        guard let projection = projectedBalance(accountId: accountId, items: items, days: days,
                                                from: now, calendar: calendar) else { return nil }
        // Seed with the anchor: an already-overdrawn account has a shortfall *now*, even if no upcoming
        // occurrence pushes it further down (the projection walks only post-anchor points). Report `now`.
        if let anchor = knownBalance(accountId: accountId), anchor.amountMinor < floorMinor { return now }
        return projection.points.first(where: { $0.balance.amountMinor < floorMinor })?.date
    }

    // MARK: - NF-082 — reconciliation-gap drilldown

    /// One day where the ledger's computed running balance disagrees with a bank-stated snapshot, and by
    /// how much — the investigative unit for "which message did I miss or double-count?".
    public struct ReconciliationGap: Equatable, Sendable, Identifiable {
        public var id: Date { date }
        public let date: Date
        public let computed: Money
        public let stated: Money
        /// `computed − stated` (positive ⇒ the ledger is *ahead* of the bank → likely a missed debit /
        /// duplicate credit; negative ⇒ the ledger is *behind* → likely a missed credit / duplicate debit).
        public let differenceMinor: Int64
        public init(date: Date, computed: Money, stated: Money) {
            self.date = date; self.computed = computed; self.stated = stated
            let (difference, overflow) = computed.amountMinor.subtractingReportingOverflow(stated.amountMinor)
            self.differenceMinor = overflow ? (computed.amountMinor < 0 ? .min : .max) : difference
        }
    }

    /// NF-082 — deterministic reconciliation-gap drilldown for one account: replay the running balance
    /// forward from the account's anchored start over `transactions`, and at each bank-stated `snapshot`
    /// compare the computed running balance to what the bank said. Any non-zero divergence becomes a
    /// `ReconciliationGap`, surfacing exactly *which* days (and by how much) the ledger and the bank
    /// disagree — so the user can hunt the missed or duplicated message.
    ///
    /// Pure / free / offline. Same-currency only (`currency`): foreign snapshots and transactions are
    /// ignored rather than mixed. The replay starts from the earliest same-currency snapshot as the trusted
    /// opening anchor (everything before it is assumed correct), then applies each later transaction's signed
    /// amount before re-checking at the next snapshot.
    public static func reconciliationGaps(
        accountId: UUID,
        currency: Currency,
        transactions: [Transaction],
        snapshots: [BalanceSnapshot]
    ) -> [ReconciliationGap] {
        let snaps = snapshots
            .filter { $0.accountId == accountId && $0.balance.currency == currency }
            .sorted { $0.capturedAt < $1.capturedAt }
        guard let opening = snaps.first else { return [] }

        let txns = transactions
            .filter { $0.accountId == accountId && $0.amount.currency == currency
                && $0.date > opening.capturedAt }
            .sorted { $0.date < $1.date }

        var running = opening.balance.amountMinor
        var nextTxn = 0
        var gaps: [ReconciliationGap] = []

        // For each later snapshot, apply all transactions dated on/before it, then compare.
        for snap in snaps.dropFirst() {
            while nextTxn < txns.count && txns[nextTxn].date <= snap.capturedAt {
                let t = txns[nextTxn]
                running = BalanceService.saturatingAdd(running, t.signedAmountMinor)
                nextTxn += 1
            }
            if running != snap.balance.amountMinor {
                gaps.append(ReconciliationGap(
                    date: snap.capturedAt,
                    computed: Money(amountMinor: running, currency: currency),
                    stated: snap.balance))
            }
        }
        return gaps
    }
}

/// On-device persistence for the balance ledger, so the running-balance chain survives relaunches.
///
/// SH-038 — the per-account `balanceMinor` figures are the single most sensitive *number* the app holds.
/// They previously lived in `UserDefaults.standard` (an unencrypted plist swept into device/iCloud backups
/// and readable past stealth, which only masks the UI). They now live in a **file-protected,
/// backup-excluded** JSON file in Application Support — the same posture `DriftCaptureStore` uses
/// (security-audit §E #23): protection class `.completeFileProtectionUnlessOpen` so the locked-device
/// `ForwardMessageIntent` intake path can still append, and excluded from backup so the balances never ride
/// out in an unencrypted backup. A one-time migration moves any legacy plist ledger into the protected file
/// and PURGES the old unprotected copy, so the at-rest fix is real and not merely additive.
///
/// The public `load(defaults:)` / `save(_:defaults:)` signatures are unchanged (HomeView,
/// ForwardMessageIntent, AppEnvironment rely on them); `defaults` is now used only to find + purge the
/// legacy plist during migration.
public enum BalanceLedgerStore {
    /// Legacy location (≤ this release): an unencrypted, backed-up `UserDefaults` plist. Read once during
    /// migration, then deleted. Retained only so the migration can find + purge it.
    nonisolated static let legacyStorageKey = "ghawazi.balanceLedger"

    /// `…/Application Support/Ghawazi/balance-ledger.json` in the app container — app-managed, user-invisible
    /// data, excluded from backup below.
    // Test-only isolation for real Home confirmation flows; never redirects the shipping store.
    #if DEBUG
    nonisolated(unsafe) static var fileURLOverride: URL?
    #endif
    nonisolated public static var defaultFileURL: URL {
        #if DEBUG
        if let override = fileURLOverride { return override }
        #endif
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("balance-ledger.json")
    }

    public static func load(defaults: UserDefaults = .standard) -> BalanceLedger {
        load(fileURL: defaultFileURL, defaults: defaults)
    }

    nonisolated static func load(fileURL: URL, defaults: UserDefaults) -> BalanceLedger {
        migrateLegacyIfNeeded(fileURL: fileURL, defaults: defaults)
        guard let data = try? Data(contentsOf: fileURL) else {
            // No file yet (fresh install / post-migration) — a genuinely empty chain, nothing to preserve.
            return BalanceLedger()
        }
        guard let decoded = try? JSONDecoder().decode(BalanceLedger.self, from: data) else {
            // The file EXISTS but is unreadable (interrupted write, disk issue, schema drift). Returning
            // empty here would let the next `save` overwrite the file — permanently wiping every account's
            // anchored balance (the app's single most sensitive number). Quarantine the corrupt bytes aside
            // (`.corrupt-<ts>`) so the prior chain can be recovered manually, then start fresh.
            quarantineCorruptFile(fileURL)
            return BalanceLedger()
        }
        return decoded
    }

    /// Rename an unreadable ledger file aside to `…balance-ledger.json.corrupt-<epoch>` so a following `save`
    /// cannot silently clobber it. Best-effort: if the move fails we still fall back to an empty ledger, but
    /// we never destroy the original bytes ourselves.
    nonisolated private static func quarantineCorruptFile(_ fileURL: URL) {
        let ts = Int(Date().timeIntervalSince1970)
        let quarantineURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(fileURL.lastPathComponent + ".corrupt-\(ts)")
        try? FileManager.default.moveItem(at: fileURL, to: quarantineURL)
    }

    public static func save(_ ledger: BalanceLedger, defaults: UserDefaults = .standard) {
        save(ledger, fileURL: defaultFileURL, defaults: defaults)
    }

    nonisolated static func save(_ ledger: BalanceLedger, fileURL: URL, defaults: UserDefaults) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
        // A save supersedes any legacy copy; ensure the unprotected plist is gone.
        defaults.removeObject(forKey: legacyStorageKey)
    }

    /// One-time move of any legacy `UserDefaults` ledger into the protected file, then PURGE the
    /// unprotected, backed-up plist copy (SH-038) so the at-rest fix is real and not merely additive. Does
    /// not clobber a protected file that already exists (don't overwrite newer data).
    nonisolated static func migrateLegacyIfNeeded(fileURL: URL, defaults: UserDefaults) {
        guard let legacyData = defaults.data(forKey: legacyStorageKey) else { return }
        if (try? Data(contentsOf: fileURL)) == nil,
           let legacy = try? JSONDecoder().decode(BalanceLedger.self, from: legacyData) {
            let fm = FileManager.default
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(legacy) {
                try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
                excludeFromBackup(fileURL)
            }
        }
        defaults.removeObject(forKey: legacyStorageKey)
    }

    /// Best-effort exclusion of the store file from device/iCloud backups.
    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

// MARK: - PF-H — running-total checkpoint (Home stops paying for a full-history fetch)
//
// A cached per-account posted-ledger balance, tagged with the store's identity + mutation epoch it was
// computed against, so `BalanceService` can serve a balance figure without fetching every transaction on
// every load. This is a pure READ CACHE — never a source of truth — and is designed to be structurally
// incapable of being served stale: `BalanceService` (the one place that reads/validates/writes it — see
// `BalanceService.checkpointedAccountBalances`) trusts it ONLY when every one of (schema version, store
// identity, mutation epoch) matches. Any other state — absent, corrupt, wrong version, a foreign store, a
// stale epoch, or any failure mode not enumerated here — fails safe to a full recompute, which also
// refreshes the checkpoint for the next reader (self-healing).
//
// Enabled by default via `FeatureFlags.balanceCheckpointEnabled` — see HomeView.swift.
struct BalanceCheckpoint: Codable, Equatable, Sendable {
    /// Version 2 invalidates version-1 balances that may have been computed from unscoped inputs.
    /// This derived cache is recomputed from preserved transactions/anchors; no ledger data is deleted.
    static let schemaVersion = 2

    var schemaVersion: Int
    /// The transaction store instance this was computed against (see `TransactionStore.checkpointIdentity()`).
    var storeUUID: UUID
    /// The store's mutation counter at computation time — bumped on EVERY balance-affecting write, with
    /// no date-windowed exceptions (a backfilled/out-of-order write must invalidate too).
    var epoch: Int64
    /// One posted-ledger balance per account that has data, in that account's own currency.
    var accountBalances: [UUID: CheckpointAccountBalance]
    /// Inputs outside the transaction mutation epoch (account metadata and balance anchors).
    var inputDigest: String?

    init(storeUUID: UUID, epoch: Int64, accountBalances: [UUID: CheckpointAccountBalance], inputDigest: String? = nil) {
        self.schemaVersion = Self.schemaVersion
        self.storeUUID = storeUUID
        self.epoch = epoch
        self.accountBalances = accountBalances
        self.inputDigest = inputDigest
    }
}

struct CheckpointAccountBalance: Codable, Equatable, Sendable {
    var amountMinor: Int64
    var currencyCode: String
}

/// PF-H — the minimal identity/epoch surface a `TransactionRepository` can expose so `BalanceService` can
/// validate a `BalanceCheckpoint` WITHOUT fetching any transactions. Mirrors the
/// `AnalyticProjectingTransactionRepository` opt-in-conformance pattern (`TransactionStore.swift`): a
/// repository that doesn't conform (in-memory fakes, `DecoyTransactionRepository`) is simply never
/// offered the fast path — `BalanceService` falls back to a full fetch+compute for it, exactly as before
/// PF-H, so decoy/preview/test repositories need no change of their own.
protocol BalanceCheckpointIdentitySource {
    /// The store's stable identity and current mutation counter. Must never throw — a read/creation
    /// failure should degrade to a fresh, (deliberately) never-matching identity so the caller always
    /// falls back safely to a full recompute rather than risk trusting a wrong cache.
    func checkpointIdentity() async -> (storeUUID: UUID, epoch: Int64)
}

/// On-device cache for `BalanceCheckpoint` (PF-H). Mirrors `BalanceLedgerStore`'s file-protected posture,
/// but — unlike the mutation-state file `TransactionStore` owns — is EXCLUDED from backup: it is pure
/// derived cache (recomputable from the transaction store + ledger anchors) with no data of its own worth
/// preserving. A device restore therefore always finds it simply absent, which is itself a safe "no
/// checkpoint yet" state that falls back to a full recompute — never a route to a wrong number.
///
/// SH-031 — this store is deliberately NEVER routed through `StealthGate`/`StealthMask`: it must hold the
/// exact same figures a (non-stealth-aware) full recompute would, so a stealth session can never poison it
/// with zeroed amounts. `BalanceService`'s checkpoint write path reads transactions directly, bypassing
/// the display-time stealth gate entirely — see `BalanceCheckpointTests`.
enum BalanceCheckpointStore {
    /// Test-only override (`@testable`) so a test's checkpoint reads/writes never touch the real
    /// on-device Application Support file — `BalanceService.checkpointedAccountBalances` calls
    /// `load()`/`save(_:)` with no explicit `fileURL`, so this is the only seam that redirects it. `nil`
    /// (the shipping default) resolves to the real location.
    nonisolated(unsafe) static var fileURLOverride: URL?

    nonisolated static var defaultFileURL: URL {
        if let override = fileURLOverride { return override }
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Ghawazi", isDirectory: true)
            .appendingPathComponent("balance-checkpoint.json")
    }

    /// Any failure (absent, unreadable, undecodable) returns `nil` — a pure cache miss, never an error to
    /// surface. A schema-version mismatch is left to the caller (`BalanceService`) so the "why invalid"
    /// reasoning stays in exactly one place (the validity conjunction).
    nonisolated static func load(fileURL: URL = defaultFileURL) -> BalanceCheckpoint? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(BalanceCheckpoint.self, from: data)
    }

    nonisolated static func save(_ checkpoint: BalanceCheckpoint, fileURL: URL = defaultFileURL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(checkpoint) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
        excludeFromBackup(fileURL)
    }

    /// Test-only convenience for exercising the "checkpoint absent" case explicitly.
    nonisolated static func clear(fileURL: URL = defaultFileURL) {
        try? FileManager.default.removeItem(at: fileURL)
    }

    nonisolated private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
