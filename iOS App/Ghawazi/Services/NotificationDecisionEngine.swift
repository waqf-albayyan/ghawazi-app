// Pure, deterministic decision logic for proactive alerts (items 54–60). No Apple-UI, no
// UNUserNotificationCenter, no storage — just thresholds over integer minor units, so every
// alert rule is trivially unit-testable and reusable on Android. `NotificationService` owns the
// Apple plumbing and merely asks this type "should I notify, and with what?".
//
// Design rules honored here:
//  • DETERMINISTIC-FIRST. Every decision is a plain comparison the user can reason about — no AI,
//    no opaque scoring. Free tier ships all of these (no AI is involved).
//  • MONEY STAYS INTEGER MINOR UNITS. Thresholds are `Money`; comparisons are on `amountMinor`
//    within ONE currency (never any implicit FX), mirroring `ReportingService`/`BalanceService`.
//  • PER-CURRENCY. An "unusual spend" baseline is computed within a single currency; a debit in
//    another currency is never compared against it.
//  • CALM. The engine is conservative: it suppresses when data is too thin to be meaningful
//    (e.g. unusual-spend needs a minimum history), so the user isn't nagged on day one.
import Foundation

/// The kinds of proactive alert the engine can produce. Stable raw values double as the
/// notification *category* identifier and the opt-in preference key suffix, so a user who turns
/// one kind off silently drops exactly those decisions.
public enum AlertKind: String, CaseIterable, Sendable, Hashable {
    case largeTransaction       // 54
    case unusualSpend           // 55
    case spendDigest            // 56
    case salaryReceived         // 57
    case plannedPaymentReminder // 58
    case reviewQueueNudge       // 59
    case duplicateDetected      // 60
    /// A successful, HIGH-confidence background parse — the automation payoff: "a transaction landed
    /// with no taps". Distinct kind/copy from `.parseNeedsReview` so the two read differently at a
    /// glance on the lock screen (see `NotificationService.makeContent`).
    case transactionParsed      // 61
    /// A LOW-confidence background parse — needs the user's eyes before it's trusted. Deliberately
    /// amount/merchant-free (see `NotificationDecisionEngine.parseNeedsReview`), and worded/routed
    /// distinctly from `.transactionParsed`.
    case parseNeedsReview       // 62
    /// Bank-balance-supersedes-ledger (2026-07-31): the OPTIONAL push counterpart to the persistent
    /// in-app `BalanceAdjustmentAlert` banner — "an untracked transaction has affected your balance".
    case untrackedBalanceChange // 63
    // NF-049 (low-balance/overdraft, high-utilization) and NF-055 (free spending limit) are new
    // proactive guards. They are deliberately NOT given their own `AlertKind` cases yet: two hub files
    // (`NotificationPreferences.isEnabled` / `NotificationService.isEnabled`) switch over `AlertKind`
    // exhaustively with no `default`, so adding cases there would break compilation of files this
    // module isn't allowed to touch. Until those hubs gain the new cases + opt-in toggles (reported in
    // hubNeeds), these decisions route through the closest existing opt-in bucket — `.plannedPaymentReminder`
    // for the account guards (NF-049) and `.unusualSpend` for the spending limit (NF-055) — while staying
    // user-distinguishable via their own `id` prefixes and title/body keys.
}

/// A decided alert: what to say (bilingual, resolved at present-time by the caller) plus the
/// minimal payload the scheduler needs. Pure value type — no `Date` formatting, no localization
/// lookup happens here; the `…Key`/argument split lets `NotificationService` localize at fire time
/// in the user's current locale (Arabic-first).
public struct AlertDecision: Equatable, Sendable, Identifiable {
    public let kind: AlertKind
    /// A stable identifier for de-duplicating an already-scheduled/already-delivered alert (e.g. the
    /// transaction id for a large-transaction alert, or a yyyy-MM-dd token for a daily digest), so the
    /// same fact never fires twice. `NotificationService` uses it as the request identifier.
    public let id: String
    /// `String(localized:)` key for the title; resolved by the presenter in the live locale.
    public let titleKey: String
    /// `String(localized:)` key for the body; may contain `%@` placeholders filled by `bodyArguments`.
    public let bodyKey: String
    /// Pre-rendered, locale-aware substitutions for `bodyKey` (e.g. a `Money.displayString`, a
    /// merchant name, a count). Already presentation-ready so the engine stays free of formatting.
    public let bodyArguments: [String]
    /// PRIVACY — when `true`, `NotificationService.makeContent` renders the neutral, content-free
    /// "masked" copy for this decision regardless of the global stealth preference: the transaction this
    /// decision is ABOUT belongs to a hidden account or a locked category (see `HiddenAccountStore` /
    /// `CategoryPrivacyLockStore`), so its amount/merchant/account must never reach a lock-screen banner
    /// even when stealth mode itself is off. Additive — defaults `false`, so every existing call site is
    /// unaffected.
    public let isSensitive: Bool

    public init(
        kind: AlertKind, id: String, titleKey: String, bodyKey: String, bodyArguments: [String] = [],
        isSensitive: Bool = false
    ) {
        self.kind = kind
        self.id = id
        self.titleKey = titleKey
        self.bodyKey = bodyKey
        self.bodyArguments = bodyArguments
        self.isSensitive = isSensitive
    }
}

/// Stateless, pure threshold logic for the proactive alerts. Construct cheaply per evaluation.
public struct NotificationDecisionEngine: Sendable {

    public init() {}

    // MARK: - 54 Large-transaction alert

    /// A debit is "large" when its amount meets-or-exceeds `threshold` (same currency). Returns a
    /// decision for the FIRST qualifying debit, or `nil`. `threshold` is a `Money` so the unit/scale
    /// is explicit (OMR is 3-decimal — never assume 2); a mismatched-currency `tx` is ignored rather
    /// than compared, because there is no implicit FX.
    ///
    /// Credits are never "large transactions" — money arriving is reassuring, not alarming; income is
    /// covered by the salary alert (57).
    public func largeTransaction(for tx: Transaction, threshold: Money) -> AlertDecision? {
        guard tx.status.affectsBalance && tx.direction == .debit,
              tx.amount.currency == threshold.currency,
              tx.amount.amountMinor >= threshold.amountMinor,
              threshold.amountMinor > 0 else { return nil }
        return AlertDecision(
            kind: .largeTransaction,
            id: "large.\(tx.id.uuidString)",
            titleKey: "notif.large.title",
            bodyKey: "notif.large.body",
            bodyArguments: [
                tx.amount.displayString(showCode: true),
                tx.merchantName ?? String(localized: "notif.merchant.unknown")
            ]
        )
    }

    // MARK: - 55 Unusual-spend alert

    /// Whether a new debit is "unusual" vs the user's own recent debit history, in ONE currency.
    ///
    /// Baseline = the MEAN of prior same-currency debits; `tx` is unusual when it exceeds
    /// `mean * multiplier` (default 3×). Deliberately conservative:
    ///  • requires at least `minimumHistory` prior same-currency debits (default 5) so a brand-new
    ///    user with one coffee purchase isn't told their second coffee is "unusual";
    ///  • compares only against the SAME currency (no implicit FX);
    ///  • uses the mean of minor units (integer math; the ratio test multiplies the mean, never the tx,
    ///    so there is no rounding drift on the threshold side);
    ///  • excludes transfers (ATM/CDM/account-to-account) and user-`excludedFromReports` rows from the
    ///    baseline — and rejects `tx` itself when it is one — so a user who regularly moves large sums
    ///    between accounts doesn't inflate the mean (or trip the alert on a routine transfer), matching
    ///    every other spend computation (`ReportingService.isTransfer`). `transferCategoryIds` defaults
    ///    to empty, preserving prior behavior when the caller has no transfer categories.
    ///
    /// `history` should be the user's recent debits EXCLUDING `tx` (the caller supplies the window).
    public func unusualSpend(
        for tx: Transaction,
        history: [Transaction],
        multiplier: Double = 3.0,
        minimumHistory: Int = 5,
        transferCategoryIds: Set<UUID> = []
    ) -> AlertDecision? {
        guard tx.status.affectsBalance && tx.direction == .debit, multiplier > 0,
              !tx.excludedFromReports,
              !ReportingService.isTransfer(tx, transferCategoryIds) else { return nil }
        let currency = tx.amount.currency
        let priors = history.filter {
            $0.status.affectsBalance && $0.direction == .debit && $0.amount.currency == currency && $0.id != tx.id
                && !$0.excludedFromReports && !ReportingService.isTransfer($0, transferCategoryIds)
        }
        guard priors.count >= minimumHistory else { return nil }

        let total = priors.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let mean = Double(total) / Double(priors.count)
        guard mean > 0, Double(tx.amount.amountMinor) > mean * multiplier else { return nil }

        return AlertDecision(
            kind: .unusualSpend,
            id: "unusual.\(tx.id.uuidString)",
            titleKey: "notif.unusual.title",
            bodyKey: "notif.unusual.body",
            bodyArguments: [
                tx.amount.displayString(showCode: true),
                tx.merchantName ?? String(localized: "notif.merchant.unknown")
            ]
        )
    }

    // MARK: - 56 Daily / weekly spend digest

    /// The digest cadence the user opted into. The string raw values are persisted by the preference.
    public enum DigestCadence: String, CaseIterable, Sendable, Hashable {
        case off
        case daily
        case weekly
    }

    /// A spend digest for the period CONTAINING `now` (the just-closed day or week is summarized at the
    /// period boundary by the scheduler; here we summarize the window the caller passes via `since`).
    /// One decision per currency that had spend, largest-total currency first, so a multi-currency user
    /// gets a coherent line per currency rather than a meaningless mixed sum.
    ///
    /// Returns `[]` when the cadence is `.off` or there was no spend in the window — a calm digest never
    /// fires "you spent nothing".
    public func spendDigest(
        debits: [Transaction],
        cadence: DigestCadence,
        periodToken: String
    ) -> [AlertDecision] {
        guard cadence != .off else { return [] }
        let spend = debits.filter { $0.status.affectsBalance && $0.direction == .debit }
        guard !spend.isEmpty else { return [] }

        var totalByCurrency: [Currency: Int64] = [:]
        var countByCurrency: [Currency: Int] = [:]
        for tx in spend {
            totalByCurrency[tx.amount.currency, default: 0] += tx.amount.amountMinor
            countByCurrency[tx.amount.currency, default: 0] += 1
        }

        let titleKey = cadence == .daily ? "notif.digest.daily.title" : "notif.digest.weekly.title"

        // Build intermediate rows with explicit types so the type-checker doesn't time out on a long chain.
        var rows: [(currency: Currency, money: Money, count: Int)] = []
        for (currency, minor) in totalByCurrency {
            rows.append((currency, Money(amountMinor: minor, currency: currency), countByCurrency[currency] ?? 0))
        }
        rows.sort { lhs, rhs in
            lhs.money.amountMinor != rhs.money.amountMinor
                ? lhs.money.amountMinor > rhs.money.amountMinor
                : lhs.currency.code < rhs.currency.code
        }
        return rows.map { row in
            AlertDecision(
                kind: .spendDigest,
                id: "digest.\(cadence.rawValue).\(periodToken).\(row.currency.code)",
                titleKey: titleKey,
                bodyKey: "notif.digest.body",
                bodyArguments: [row.money.displayString(showCode: true), String(row.count)]
            )
        }
    }

    // MARK: - 57 Salary-received confirmation

    /// A credit that looks like salary, given an optional expected amount and a payday window.
    ///
    /// Deterministic signal: a `.credit` whose amount is "salary-sized". When `expected` is provided we
    /// require the credit to be within `tolerance` (fraction, default 10%) of it — so a small refund
    /// isn't mistaken for salary; when `expected` is nil we fall back to a floor (`minimumSalary`) so a
    /// large incoming transfer still confirms. Same-currency only.
    ///
    /// This is a CONFIRMATION ("your salary arrived"), the reassuring counterpart to the large-debit
    /// alert — never a guess dressed up as certainty, hence the explicit expected/tolerance inputs.
    public func salaryReceived(
        for tx: Transaction,
        expected: Money?,
        tolerance: Double = 0.10,
        minimumSalary: Money? = nil
    ) -> AlertDecision? {
        guard tx.status.affectsBalance && tx.direction == .credit else { return nil }

        if let expected {
            guard tx.amount.currency == expected.currency, expected.amountMinor > 0 else { return nil }
            let lower = Double(expected.amountMinor) * (1 - max(0, tolerance))
            let upper = Double(expected.amountMinor) * (1 + max(0, tolerance))
            let amt = Double(tx.amount.amountMinor)
            guard amt >= lower, amt <= upper else { return nil }
        } else if let floor = minimumSalary {
            guard tx.amount.currency == floor.currency, tx.amount.amountMinor >= floor.amountMinor else { return nil }
        } else {
            // No expectation and no floor → not enough signal to confirm "salary" deterministically.
            return nil
        }

        return AlertDecision(
            kind: .salaryReceived,
            id: "salary.\(tx.id.uuidString)",
            titleKey: "notif.salary.title",
            bodyKey: "notif.salary.body",
            bodyArguments: [tx.amount.displayString(showCode: true)]
        )
    }

    // MARK: - 58 Planned-payment reminder

    /// A planned/recurring payment the user wants reminding about. Minimal value type so the engine
    /// stays decoupled from any concrete recurring/bill model (the caller maps its own model into this).
    public struct PlannedPayment: Equatable, Sendable, Identifiable {
        public let id: String
        public let dueDate: Date
        public let amount: Money
        public let name: String
        public init(id: String, dueDate: Date, amount: Money, name: String) {
            self.id = id; self.dueDate = dueDate; self.amount = amount; self.name = name
        }
    }

    /// Reminders for payments due within `leadDays` of `now` (and not already past — a missed payment is
    /// a different surface). One per payment, soonest-due first. `leadDays` default 2 keeps it calm: a
    /// nudge a couple of days out, not a month of daily pestering.
    public func plannedPaymentReminders(
        payments: [PlannedPayment],
        now: Date,
        leadDays: Int = 2,
        calendar: Calendar = ReportingService.reportCalendar
    ) -> [AlertDecision] {
        guard leadDays >= 0 else { return [] }
        let startOfToday = calendar.startOfDay(for: now)
        guard let window = calendar.date(byAdding: .day, value: leadDays + 1, to: startOfToday) else { return [] }
        return payments
            .filter { $0.dueDate >= startOfToday && $0.dueDate < window }
            .sorted { $0.dueDate < $1.dueDate }
            .map { payment in
                AlertDecision(
                    kind: .plannedPaymentReminder,
                    id: "planned.\(payment.id)",
                    titleKey: "notif.planned.title",
                    bodyKey: "notif.planned.body",
                    bodyArguments: [payment.name, payment.amount.displayString(showCode: true)]
                )
            }
    }

    // MARK: - 59 Review-queue nudge

    /// A single gentle nudge when low-confidence parses have piled up. Fires only at/above
    /// `threshold` pending items (default 3), so one stray low-confidence parse doesn't nag. The id is
    /// bucketed by count band so re-running with the same backlog doesn't re-fire, but a growing backlog
    /// (crossing into a higher band) can.
    public func reviewQueueNudge(pendingCount: Int, threshold: Int = 3) -> AlertDecision? {
        guard pendingCount >= max(1, threshold) else { return nil }
        return AlertDecision(
            kind: .reviewQueueNudge,
            id: "review.\(pendingCount)",
            titleKey: "notif.review.title",
            bodyKey: "notif.review.body",
            bodyArguments: [String(pendingCount)]
        )
    }

    // MARK: - 60 Duplicate-detected alert

    /// An alert that a just-ingested transaction was detected as a duplicate of an existing one (the
    /// caller runs `DuplicateDetector`; this only crafts the user-facing message). Surfaced so the user
    /// knows a re-forwarded message was safely skipped rather than silently lost.
    public func duplicateDetected(skipped tx: Transaction) -> AlertDecision {
        AlertDecision(
            kind: .duplicateDetected,
            id: "dupe.\(tx.id.uuidString)",
            titleKey: "notif.duplicate.title",
            bodyKey: "notif.duplicate.body",
            bodyArguments: [
                tx.amount.displayString(showCode: true),
                tx.merchantName ?? String(localized: "notif.merchant.unknown")
            ]
        )
    }

    // MARK: - NF-049 Per-account low-balance & overdraft-buffer + high-utilization

    /// Per-account, opt-in alert thresholds the engine compares against. The `Account` model carries
    /// the structural fields (`creditLimit`, currency); this value type carries the *user's chosen*
    /// alert thresholds, which are a notification preference rather than account data — keeping the
    /// engine decoupled from where those preferences are stored.
    ///
    /// All thresholds default to `nil`/off so a user who hasn't configured anything is never nagged
    /// (CALM + opt-in). Money thresholds are single-currency `Money`; a mismatch against the balance's
    /// currency is ignored rather than compared (no implicit FX).
    public struct AccountAlertConfig: Equatable, Sendable {
        /// Stable id (the account's UUID string) used to build a de-dupe token per account.
        public let accountId: String
        /// A human-readable account label for the alert body (e.g. "Bank Muscat ****1017").
        public let accountName: String
        /// The floor below which the user wants a low-balance warning. `nil` = no low-balance alert.
        public let lowBalanceFloor: Money?
        /// An extra "overdraft buffer" added on top of the floor: warn while the balance is at or below
        /// `floor + buffer` so the user gets a heads-up *before* skimming the floor itself. `nil`/zero
        /// means warn only at/below the bare floor.
        public let overdraftBuffer: Money?
        /// Credit-card utilization percent (0...100) at/above which to warn (e.g. 80 for 80%). `nil` =
        /// no utilization alert. Only meaningful for credit accounts with a known limit.
        public let highUtilizationPercent: Int?

        public init(
            accountId: String,
            accountName: String,
            lowBalanceFloor: Money? = nil,
            overdraftBuffer: Money? = nil,
            highUtilizationPercent: Int? = nil
        ) {
            self.accountId = accountId
            self.accountName = accountName
            self.lowBalanceFloor = lowBalanceFloor
            self.overdraftBuffer = overdraftBuffer
            self.highUtilizationPercent = highUtilizationPercent
        }
    }

    /// A low-balance / overdraft-buffer warning when an account's current `balance` sits at or below
    /// the configured floor (plus optional buffer). Returns `nil` when no floor is configured, the
    /// balance currency doesn't match the floor's (no implicit FX), or the balance is comfortably
    /// above the trigger.
    ///
    /// The trigger line is `floor + max(0, buffer)` so a user can be nudged *approaching* the floor.
    /// Integer minor-unit comparison only; deterministic and currency-safe. The de-dupe id is bucketed
    /// by account so a steady low balance doesn't re-fire every evaluation, but a fresh drop (handled by
    /// the scheduler clearing the token when the balance recovers) can.
    public func lowBalanceAlert(balance: Money, config: AccountAlertConfig) -> AlertDecision? {
        guard let floor = config.lowBalanceFloor,
              balance.currency == floor.currency else { return nil }
        let bufferMinor: Int64 = {
            guard let buffer = config.overdraftBuffer, buffer.currency == floor.currency else { return 0 }
            return Swift.max(0, buffer.amountMinor)
        }()
        let trigger = floor.amountMinor + bufferMinor
        guard balance.amountMinor <= trigger else { return nil }
        return AlertDecision(
            // Routed through `.plannedPaymentReminder` until NF-049 gets its own opt-in kind (see hubNeeds).
            kind: .plannedPaymentReminder,
            id: "lowbalance.\(config.accountId)",
            titleKey: "notif.lowbalance.title",
            bodyKey: "notif.lowbalance.body",
            bodyArguments: [
                config.accountName,
                balance.displayString(showCode: true),
                floor.displayString(showCode: true)
            ]
        )
    }

    /// A high-utilization warning for a credit card. Reuses `Account.utilizationFraction(outstanding:)`
    /// so the structural credit-limit logic lives in exactly one place (NF-037). Fires when the computed
    /// utilization percent is at/above the configured `highUtilizationPercent` threshold.
    ///
    /// Returns `nil` when no threshold is configured, the account has no usable limit / isn't a credit
    /// card (utilization is `nil`), or utilization is below the threshold. Deterministic, no AI, free.
    public func highUtilizationAlert(
        account: Account,
        outstanding: Money,
        config: AccountAlertConfig
    ) -> AlertDecision? {
        guard let threshold = config.highUtilizationPercent, threshold > 0,
              let percent = account.utilizationPercent(outstanding: outstanding),
              percent >= threshold else { return nil }
        return AlertDecision(
            // Routed through `.plannedPaymentReminder` until NF-049 gets its own opt-in kind (see hubNeeds).
            kind: .plannedPaymentReminder,
            id: "utilization.\(config.accountId).\(percent)",
            titleKey: "notif.utilization.title",
            bodyKey: "notif.utilization.body",
            bodyArguments: [config.accountName, String(percent)]
        )
    }

    // MARK: - NF-055 Free per-merchant / per-account spending limit

    /// A *free*, deterministic single-threshold spending limit on ONE merchant or ONE account —
    /// e.g. "warn me once I pass 50 OMR/month at this café". Deliberately a single cap, not the
    /// premium multi-category budget subsystem: this carves a free beginner slice WITHOUT unlocking
    /// premium budgets (no per-category envelopes, no rollover, no pacing math — just one line, one cap).
    public enum SpendingLimitScope: Equatable, Sendable {
        /// Limit spend at a specific merchant (matched case-insensitively by the caller-supplied name).
        case merchant(String)
        /// Limit spend on a specific account (matched by account id string).
        case account(id: String, name: String)

        /// A label for the alert body and de-dupe token ("Café X" / "Bank Muscat").
        var label: String {
            switch self {
            case .merchant(let name): return name
            case .account(_, let name): return name
            }
        }

        /// A stable token for the de-dupe id.
        var token: String {
            switch self {
            case .merchant(let name): return "merchant.\(name.lowercased())"
            case .account(let id, _): return "account.\(id)"
            }
        }
    }

    /// A single user-defined spending limit. Free tier; one cap per scope.
    public struct SpendingLimit: Equatable, Sendable {
        public let scope: SpendingLimitScope
        /// The monthly cap. Comparisons are single-currency against same-currency debits only.
        public let limit: Money
        /// A period token (e.g. `"2026-06"`) so the de-dupe id changes each period and the limit can
        /// fire once per new month rather than never re-firing.
        public let periodToken: String
        public init(scope: SpendingLimitScope, limit: Money, periodToken: String) {
            self.scope = scope
            self.limit = limit
            self.periodToken = periodToken
        }
    }

    /// Whether period-to-date spend within a limit's scope has reached/exceeded the cap.
    ///
    /// `debits` is the caller-supplied window already scoped to the relevant period (this month). The
    /// engine filters to debits matching the limit's scope AND sharing the limit's currency (no implicit
    /// FX), sums their minor units, and fires once total ≥ cap. The de-dupe id includes the period token
    /// so the alert fires at most once per scope per period. Returns `nil` below the cap or when the cap
    /// is non-positive.
    ///
    /// Matching is deterministic: a merchant scope matches on a case-insensitive, whitespace-trimmed
    /// equality of `merchantName`; an account scope matches on `accountId`. No fuzzy/AI matching — this
    /// is the free, transparent path.
    public func spendingLimitAlert(debits: [Transaction], limit: SpendingLimit) -> AlertDecision? {
        guard limit.limit.amountMinor > 0 else { return nil }
        let currency = limit.limit.currency
        let matches = debits.filter { tx in
            guard tx.status.affectsBalance && tx.direction == .debit, tx.amount.currency == currency else { return false }
            switch limit.scope {
            case .merchant(let name):
                let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !target.isEmpty,
                      let merchant = tx.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                else { return false }
                return merchant == target
            case .account(let id, _):
                // Case-insensitive: `uuidString` is uppercase but a stored/migrated scope id may be
                // lowercased (many stores lowercase UUIDs), mirroring the merchant path's normalization.
                return tx.accountId.uuidString.caseInsensitiveCompare(id) == .orderedSame
            }
        }
        guard !matches.isEmpty else { return nil }
        let total = matches.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        guard total >= limit.limit.amountMinor else { return nil }
        let spent = Money(amountMinor: total, currency: currency)
        return AlertDecision(
            // Routed through `.unusualSpend` until NF-055 gets its own opt-in kind (see hubNeeds).
            kind: .unusualSpend,
            id: "limit.\(limit.scope.token).\(limit.periodToken)",
            titleKey: "notif.limit.title",
            bodyKey: "notif.limit.body",
            bodyArguments: [
                limit.scope.label,
                spent.displayString(showCode: true),
                limit.limit.displayString(showCode: true)
            ]
        )
    }

    // MARK: - 61 Background parse succeeded (high confidence)

    /// A background (Shortcuts SMS) parse landed with no user interaction and was confident enough to
    /// accept quietly — the automation payoff. Carries the details the founder asked for: amount (in the
    /// transaction's own currency/scale), merchant, account, and category.
    ///
    /// `accountName`/`categoryName` are caller-resolved display strings (mirrors
    /// `AccountAlertConfig.accountName`), keeping the engine decoupled from the Account/Category models.
    /// `isSensitive` should be `true` when the transaction's account is hidden or its category is
    /// privacy-locked — the caller derives this from `HiddenAccountStore`/`CategoryPrivacyLockStore`; the
    /// engine only threads the flag through so `NotificationService` renders the neutral masked copy.
    public func transactionParsed(
        for tx: Transaction,
        accountName: String?,
        categoryName: String?,
        isSensitive: Bool = false
    ) -> AlertDecision {
        let merchant = tx.merchantName ?? String(localized: "notif.merchant.unknown")
        let account = accountName?.trimmingCharacters(in: .whitespaces).isEmpty == false
            ? accountName! : String(localized: "notif.account.unknown")
        var args = [tx.amount.displayString(showCode: true), merchant, account]
        let bodyKey: String
        if let categoryName, !categoryName.trimmingCharacters(in: .whitespaces).isEmpty {
            bodyKey = "notif.parsed.body.category"
            args.append(categoryName)
        } else {
            bodyKey = "notif.parsed.body"
        }
        return AlertDecision(
            kind: .transactionParsed,
            id: "parsed.\(tx.id.uuidString)",
            titleKey: "notif.parsed.title",
            bodyKey: bodyKey,
            bodyArguments: args,
            isSensitive: isSensitive
        )
    }

    // MARK: - 62 Background parse needs review (low confidence)

    /// A background (Shortcuts SMS) parse was too uncertain to accept quietly and was routed to the
    /// review queue. Deliberately amount/merchant-FREE even outside stealth — an unconfirmed figure
    /// shouldn't read as settled fact on a lock screen — and worded distinctly from `.transactionParsed`
    /// so the two are unmistakable at a glance. Tapping should deep-link into the review queue (see
    /// `NotificationService`/the composition's notification-response routing).
    public func parseNeedsReview(for tx: Transaction, isSensitive: Bool = false) -> AlertDecision {
        AlertDecision(
            kind: .parseNeedsReview,
            id: "needsreview.\(tx.id.uuidString)",
            titleKey: "notif.needsReview.title",
            bodyKey: "notif.needsReview.body",
            isSensitive: isSensitive
        )
    }

    // MARK: - Untracked-transaction balance warning (bank-balance-supersedes-ledger, 2026-07-31)

    /// The OPTIONAL push counterpart to the persistent in-app `BalanceAdjustmentAlert` banner: "an
    /// untracked transaction of <delta> has affected the balance of <account>", with direction (money
    /// left / arrived) and the message date that revealed it. `accountName` is caller-resolved, mirroring
    /// `AccountAlertConfig.accountName`.
    public func untrackedBalanceChange(
        accountName: String,
        delta: Money,
        moneyArrived: Bool,
        messageDate: Date,
        isSensitive: Bool = false
    ) -> AlertDecision {
        let dayToken = ReportingService.reportCalendar.startOfDay(for: messageDate).timeIntervalSince1970
        return AlertDecision(
            kind: .untrackedBalanceChange,
            id: "untracked.\(accountName).\(Int64(dayToken)).\(delta.amountMinor)",
            titleKey: "notif.untrackedBalance.title",
            bodyKey: moneyArrived ? "notif.untrackedBalance.body.arrived" : "notif.untrackedBalance.body.left",
            bodyArguments: [delta.displayString(showCode: true), accountName],
            isSensitive: isSensitive
        )
    }
}
