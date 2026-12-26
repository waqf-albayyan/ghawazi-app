// Computes balances for a selected scope (per account, combined cash, combined all, custom).
import Foundation
import CryptoKit

/// The balance for a scope, expressed as **one total per currency**.
///
/// Combined scopes may span several currencies (e.g. an OMR account plus a USD card). There is no
/// implicit FX in this app — `Money` refuses cross-currency arithmetic — so the result keeps each
/// currency's total separate rather than inventing a converted single figure. Single-account and
/// single-currency scopes simply have one entry.
public struct BalanceResult: Hashable, Sendable {
    /// One `Money` per currency, sorted by currency code for stable display.
    public let totals: [Money]

    public init(totals: [Money]) { self.totals = totals }

    public static let empty = BalanceResult(totals: [])

    public var isEmpty: Bool { totals.isEmpty }
    public var isSingleCurrency: Bool { totals.count == 1 }

    /// The total in `currency`, or zero in that currency when the scope holds nothing in it.
    public func amount(in currency: Currency) -> Money {
        totals.first { $0.currency.code == currency.code } ?? .zero(in: currency)
    }
}

/// Computes a scope's balance from transactions and balance snapshots.
///
/// Stateless and pure: callers pass the data, the service does the arithmetic. This keeps it
/// trivially testable and reusable on Android, and it does not assume any particular persistence.
///
/// **Per-account reconciliation.** A bank message usually carries the resulting balance, captured as
/// a `BalanceSnapshot`. When one exists, the current balance anchors on the **most recent** snapshot
/// plus the signed sum of transactions dated *strictly after* it (the snapshot already reflects
/// anything at or before its own timestamp, so including those would double-count). A configured
/// account opening balance supplies the baseline when no newer snapshot exists, otherwise the running
/// total starts at zero.
///
/// **Currency safety.** Each account's balance is computed in that account's currency; transactions
/// or snapshots in a different currency are ignored rather than summed (no implicit FX). Per-account
/// balances are then grouped by currency into the `BalanceResult`.
public struct BalanceService: Sendable {

    public init() {}

    // MARK: - Pure computation (the testable core)

    public func balance(
        for scope: BalanceScope,
        accounts: [Account],
        transactions: [Transaction],
        snapshots: [BalanceSnapshot] = []
    ) -> BalanceResult {
        let included = scope.resolve(against: accounts)

        // PERF-162: index transactions and snapshots by accountId ONCE, rather than re-scanning the whole
        // arrays with a `.filter` per included account (previously O(accounts × transactions)).
        let txByAccount = Dictionary(grouping: transactions, by: \.accountId)
        let snapsByAccount = Dictionary(grouping: snapshots, by: \.accountId)

        var totalsByCode: [String: Money] = [:]
        for account in included {
            let accountBalance = balance(
                for: account,
                transactions: txByAccount[account.id] ?? [],
                snapshots: snapsByAccount[account.id] ?? []
            )
            let code = accountBalance.currency.code
            if let running = totalsByCode[code] {
                totalsByCode[code] = Money(
                    amountMinor: Self.saturatingAdd(running.amountMinor, accountBalance.amountMinor),
                    currency: accountBalance.currency
                )
            } else {
                totalsByCode[code] = accountBalance
            }
        }

        let totals = totalsByCode.values.sorted { $0.currency.code < $1.currency.code }
        return BalanceResult(totals: totals)
    }

    /// One account's current balance. Pre-filtered inputs (this account only) keep the caller simple.
    private func balance(
        for account: Account,
        transactions: [Transaction],
        snapshots: [BalanceSnapshot]
    ) -> Money {
        let currency = account.currency
        // Only same-currency, non-declined rows participate (J2-11): a stray foreign-currency row never
        // corrupts the total, and a `.declined` attempt never moved real money so counting it would
        // create a phantom debit/credit that disagrees with the actual bank balance.
        let ownTransactions = transactions.filter { $0.amount.currency == currency && $0.status.affectsBalance }

        if let anchor = Self.latestAnchor(for: account, snapshots: snapshots) {
            // ACC-20: fold with saturating addition so a malformed/erroneously huge row clamps instead
            // of trapping the whole app on Int64 overflow (Money's premise is safe finance arithmetic).
            let delta = ownTransactions
                .filter { anchor.includesMovement(on: $0.date) }
                .reduce(Int64(0)) { Self.saturatingAdd($0, $1.signedAmountMinor) }
            return Money(amountMinor: Self.saturatingAdd(anchor.snapshot.balance.amountMinor, delta), currency: currency)
        }

        let runningTotal = ownTransactions.reduce(Int64(0)) { Self.saturatingAdd($0, $1.signedAmountMinor) }
        return Money(amountMinor: runningTotal, currency: currency)
    }

    struct LedgerAnchor {
        let snapshot: BalanceSnapshot
        let includesSameInstant: Bool

        func includesMovement(on date: Date) -> Bool {
            date > snapshot.capturedAt || (includesSameInstant && date == snapshot.capturedAt)
        }
    }

    static func latestAnchor(for account: Account, snapshots: [BalanceSnapshot],
                             considerOpening: Bool = true) -> LedgerAnchor? {
        let latest = snapshots.filter { $0.accountId == account.id && $0.balance.currency == account.currency }
            .max { $0.capturedAt < $1.capturedAt }
        if considerOpening, let opening = account.openingAnchor(), opening.balance.currency == account.currency,
           latest.map({ $0.capturedAt < opening.capturedAt }) ?? true {
            return LedgerAnchor(snapshot: opening, includesSameInstant: true)
        }
        return latest.map { LedgerAnchor(snapshot: $0, includesSameInstant: false) }
    }

    /// Add two minor-unit sums without trapping on overflow (ACC-20): on overflow, clamp to the Int64
    /// bound in the direction of the overflow rather than crashing. A running-balance reduce over a very
    /// long ledger, or a single erroneously huge row, must degrade gracefully — a hard trap is the wrong
    /// failure mode for finance arithmetic.
    static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return sum }
        return rhs >= 0 ? .max : .min
    }

    // MARK: - PF-I — analytic-row overload (PERF-31 projection, no `rawMessage` faulted)

    /// Identical arithmetic to `balance(for:accounts:transactions:snapshots:)`, but reading the
    /// lightweight `TransactionAnalyticRow` projection instead of full domain models — for callers that
    /// already have the projection in hand (e.g. `RootTabView`'s coalesced foreground refresh) and would
    /// otherwise pay for a second full-table fetch just to get a `[Transaction]`. Must stay in exact
    /// lock-step with the `transactions:` overload above; `ForegroundFetchProjectionTests` pins the two
    /// as producing identical `BalanceResult`s from equivalent data.
    public func balance(
        for scope: BalanceScope,
        accounts: [Account],
        rows: [TransactionAnalyticRow],
        snapshots: [BalanceSnapshot] = []
    ) -> BalanceResult {
        let included = scope.resolve(against: accounts)

        let rowsByAccount = Dictionary(grouping: rows, by: \.accountId)
        let snapsByAccount = Dictionary(grouping: snapshots, by: \.accountId)

        var totalsByCode: [String: Money] = [:]
        for account in included {
            let accountBalance = balance(
                for: account,
                rows: rowsByAccount[account.id] ?? [],
                snapshots: snapsByAccount[account.id] ?? []
            )
            let code = accountBalance.currency.code
            if let running = totalsByCode[code] {
                totalsByCode[code] = Money(
                    amountMinor: Self.saturatingAdd(running.amountMinor, accountBalance.amountMinor),
                    currency: accountBalance.currency
                )
            } else {
                totalsByCode[code] = accountBalance
            }
        }

        let totals = totalsByCode.values.sorted { $0.currency.code < $1.currency.code }
        return BalanceResult(totals: totals)
    }

    /// Row-based counterpart of the private per-account `balance(for:transactions:snapshots:)` helper
    /// above — same anchoring/running-total math, reading `TransactionAnalyticRow.status`/`.date`/
    /// `.signedAmountMinor` in place of the `Transaction` equivalents.
    private func balance(
        for account: Account,
        rows: [TransactionAnalyticRow],
        snapshots: [BalanceSnapshot]
    ) -> Money {
        let currency = account.currency
        // J2-11: only same-currency, non-declined rows participate — mirrors the `transactions:` overload.
        let ownRows = rows.filter { $0.amount.currency == currency && $0.status.affectsBalance }

        if let anchor = Self.latestAnchor(for: account, snapshots: snapshots) {
            let delta = ownRows
                .filter { anchor.includesMovement(on: $0.date) }
                .reduce(Int64(0)) { Self.saturatingAdd($0, $1.signedAmountMinor) }
            return Money(amountMinor: Self.saturatingAdd(anchor.snapshot.balance.amountMinor, delta), currency: currency)
        }

        let runningTotal = ownRows.reduce(Int64(0)) { Self.saturatingAdd($0, $1.signedAmountMinor) }
        return Money(amountMinor: runningTotal, currency: currency)
    }

    // MARK: - J2-02 — hero display ordering (presentation-only)

    /// Reorder a `BalanceResult`'s `totals` for the Home hero card: the user's home currency first (if
    /// present), then by largest absolute balance. `BalanceResult.totals` itself stays sorted by currency
    /// CODE (Reports, Accounts, the widget snapshot, and other consumers rely on that stable alphabetical
    /// order); this is a presentation-only reorder so a tiny foreign-currency balance (e.g. AED 5.00)
    /// never outranks a much larger home-currency one (e.g. OMR 2,400.000) just because "AED" sorts
    /// before "OMR". Pure and stable (Swift's `sorted` is a stable sort, so equal-rank ties keep their
    /// original — code-sorted — relative order).
    public static func heroOrdered(_ totals: [Money], homeCurrency: Currency = HomeCurrency.current()) -> [Money] {
        totals.sorted { lhs, rhs in
            let lhsHome = lhs.currency.code == homeCurrency.code
            let rhsHome = rhs.currency.code == homeCurrency.code
            if lhsHome != rhsHome { return lhsHome }
            return abs(lhs.amountMinor) > abs(rhs.amountMinor)
        }
    }
}

// MARK: - NF-050 — Available vs posted-ledger balance split

/// A single account's balance split into the **posted ledger** figure and the **available** figure
/// (ledger minus still-pending authorization holds), mirroring how real bank apps show two numbers.
///
/// The posted figure matches `BalanceService.balance(for:…)` exactly (every money-moving row). The
/// available figure additionally removes the signed value of rows the bank has only *authorized* but
/// not yet settled — a card hold that will post later — so the user sees what they can actually spend
/// now. With no pending rows the two figures are identical. Both stay in the account's own currency.
public struct AvailableBalance: Hashable, Sendable {
    /// Posted/settled ledger balance (what `balance(for:…)` returns).
    public let ledger: Money
    /// Spendable now: ledger minus the signed sum of still-pending holds.
    public let available: Money
    /// The signed minor-unit total of pending holds folded out of `available` (≤ 0 for debit holds).
    public let pendingHoldMinor: Int64

    public init(ledger: Money, available: Money, pendingHoldMinor: Int64) {
        self.ledger = ledger
        self.available = available
        self.pendingHoldMinor = pendingHoldMinor
    }

    /// Whether a hold currently makes available differ from ledger (UI shows the second line only then).
    public var hasPendingHolds: Bool { pendingHoldMinor != 0 }
}

public extension BalanceService {

    /// Treat a transaction as a still-pending authorization hold (counts against *available* but not yet
    /// posted to the ledger). Deterministic, status-driven: a transaction is "pending" when its
    /// `status.rawValue` is one of the recognized pending/authorized markers. This reads the raw string
    /// so it keeps compiling whether or not a `.pending`/`.authorized` case has been added to
    /// `TransactionStatus` yet (see hubNeeds for NF-050); today's known statuses are never pending.
    static let pendingStatusRawValues: Set<String> = ["pending", "authorized", "hold"]

    static func isPendingHold(_ transaction: Transaction) -> Bool {
        pendingStatusRawValues.contains(transaction.status.rawValue.lowercased())
    }

    /// One account's posted-ledger balance **and** its available balance (after pending holds), in the
    /// account's currency. Pure; pass pre-filtered or full inputs (it filters by account + currency).
    ///
    /// The ledger figure reuses the same anchoring/running-total math as `balance(for:…)` by summing
    /// **non-pending** money-moving rows; the available figure then subtracts the signed sum of pending
    /// holds. Keeping holds out of the anchored ledger sum matches the bank statement, while folding
    /// them into `available` matches "what can I spend right now".
    func availableBalance(
        for account: Account,
        transactions: [Transaction],
        snapshots: [BalanceSnapshot] = []
    ) -> AvailableBalance {
        let currency = account.currency
        // PERF-163: partition posted vs pending in ONE pass instead of two `.filter` scans of `own`.
        var posted: [Transaction] = []
        var pending: [Transaction] = []
        for tx in transactions where tx.accountId == account.id && tx.amount.currency == currency {
            if Self.isPendingHold(tx) { pending.append(tx) } else { posted.append(tx) }
        }

        let ledger = balance(
            for: account,
            transactions: posted,
            snapshots: snapshots.filter { $0.accountId == account.id }
        )
        let holdMinor = pending.reduce(Int64(0)) { Self.saturatingAdd($0, $1.signedAmountMinor) }
        let availableMinor = Self.saturatingAdd(ledger.amountMinor, holdMinor)
        return AvailableBalance(
            ledger: ledger,
            available: Money(amountMinor: availableMinor, currency: currency),
            pendingHoldMinor: holdMinor
        )
    }

    /// Per-account `balance(for:)` is `private`; expose a public single-account ledger figure for callers
    /// (e.g. an account-detail row) that want one account's posted balance without building a scope.
    func ledgerBalance(
        for account: Account,
        transactions: [Transaction],
        snapshots: [BalanceSnapshot] = []
    ) -> Money {
        availableBalance(for: account, transactions: transactions, snapshots: snapshots).ledger
    }
}

// MARK: - NF-045 / NF-076 — Home-currency collapse (presentation-only FX)

/// The outcome of collapsing a multi-currency `BalanceResult` into a single home-currency figure.
///
/// Net worth (and any combined balance the spec requires to read as *one* number) must collapse to the
/// home currency. There is no implicit FX in storage; this is a **presentation** convert via the same
/// exact-integer `FXConverter` the rest of the app uses. When a pair has no rate the original currency's
/// total is reported as `unconverted` rather than silently dropped or guessed — the UI labels it.
public struct HomeCurrencyTotal: Hashable, Sendable {
    /// The summed home-currency value of every total that had a usable rate (incl. amounts already in
    /// the home currency, which convert 1:1 with no rate needed).
    public let converted: Money
    /// Per-currency totals that could not be converted (no rate for the pair). Kept so the UI can show
    /// "+ USD 12.00 (no rate)" honestly instead of pretending the figure is complete.
    public let unconverted: [Money]

    public init(converted: Money, unconverted: [Money]) {
        self.converted = converted
        self.unconverted = unconverted
    }

    /// True when every currency in the source result had a rate (or already matched the home currency),
    /// so `converted` is the complete single figure the home-currency rule wants.
    public var isComplete: Bool { unconverted.isEmpty }
}

public extension BalanceService {

    /// Collapse a `BalanceResult` (one total per currency) into ONE home-currency figure (NF-045).
    ///
    /// Amounts already in `homeCurrency` pass through 1:1. Other currencies convert via the freshest
    /// resolved rate in `book` (with the inverse-pair fallback `FXRateBook` provides). A currency with no
    /// rate is returned in `unconverted` so the caller can label it — never folded in with a fabricated
    /// rate. Pure & deterministic; the same math regardless of tier (FX display is free).
    func homeCurrencyTotal(
        of result: BalanceResult,
        book: FXRateBook,
        homeCurrency: Currency = HomeCurrency.current(),
        asOf: Date = Date()
    ) -> HomeCurrencyTotal {
        var sumMinor: Int64 = 0
        var unconverted: [Money] = []
        for total in result.totals {
            if total.currency.code == homeCurrency.code {
                sumMinor = Self.saturatingAdd(sumMinor, total.amountMinor)
            } else if let rate = book.resolvedRate(base: total.currency.code, quote: homeCurrency.code, asOf: asOf),
                      let converted = FXConverter.convert(total, using: rate, quoteScale: homeCurrency.minorUnitScale) {
                sumMinor = Self.saturatingAdd(sumMinor, converted.amountMinor)
            } else {
                unconverted.append(total)
            }
        }
        return HomeCurrencyTotal(
            converted: Money(amountMinor: sumMinor, currency: homeCurrency),
            unconverted: unconverted.sorted { $0.currency.code < $1.currency.code }
        )
    }

    /// Net-worth collapse substrate (NF-076 / NF-042): assets minus liabilities, each a `BalanceResult`,
    /// rendered as one home-currency figure. The full composition *report/view* lives in a separate
    /// NetWorthService/view (see hubNeeds); this is the shared deterministic FX-collapse arithmetic so
    /// both the trend store and the composition view agree on the single number.
    func netWorthHomeTotal(
        assets: BalanceResult,
        liabilities: BalanceResult,
        book: FXRateBook,
        homeCurrency: Currency = HomeCurrency.current(),
        asOf: Date = Date()
    ) -> HomeCurrencyTotal {
        let assetTotal = homeCurrencyTotal(of: assets, book: book, homeCurrency: homeCurrency, asOf: asOf)
        let liabTotal = homeCurrencyTotal(of: liabilities, book: book, homeCurrency: homeCurrency, asOf: asOf)
        let net = Self.saturatingAdd(assetTotal.converted.amountMinor, -liabTotal.converted.amountMinor)
        // Surface any unconvertible leg from either side so the caller can flag an incomplete number.
        let unconverted = (assetTotal.unconverted + liabTotal.unconverted)
            .sorted { $0.currency.code < $1.currency.code }
        return HomeCurrencyTotal(
            converted: Money(amountMinor: net, currency: homeCurrency),
            unconverted: unconverted
        )
    }
}

// MARK: - PE-015 — rawMessage-free balance read (avoid faulting the source-text column)

/// A minimal signed-amount row for balance sums: only `accountId`, `currency`, and `signedAmountMinor`.
///
/// The balance convenience used to call `repository.fetchAll()`, decoding every column (including the
/// heavy `rawMessage` source text) only to sum signed minor units per scope. This row carries just what
/// the sum needs, so a repository can project it from the `rawMessage`-free analytic fetch (PERF-31).
/// Defined here so `BalanceService` can sum it without depending on the persistence layer; the repository
/// method that produces it is a cross-file add (see hubNeeds for PE-015).
public struct BalanceSummand: Sendable, Hashable {
    public let accountId: UUID
    public let currencyCode: String
    public let currencyScale: Int?
    public let signedAmountMinor: Int64
    public let date: Date?
    /// Pending-hold flag so the available/ledger split (NF-050) survives the lightweight projection.
    public let isPendingHold: Bool
    /// J2-11 — a `.declined` attempt never moved money; excluded from the summand balance path too, so
    /// it agrees with the full-`Transaction` `balance(for:…)` path.
    public let isDeclined: Bool

    public init(
        accountId: UUID,
        currencyCode: String,
        currencyScale: Int?,
        signedAmountMinor: Int64,
        isPendingHold: Bool = false,
        isDeclined: Bool = false,
        date: Date? = nil
    ) {
        self.accountId = accountId
        self.currencyCode = currencyCode
        self.currencyScale = currencyScale
        self.signedAmountMinor = signedAmountMinor
        self.isPendingHold = isPendingHold
        self.isDeclined = isDeclined
        self.date = date
    }

    /// Build from a full `Transaction` (used by callers/tests that still have domain models in hand).
    public init(_ transaction: Transaction) {
        self.init(
            accountId: transaction.accountId,
            currencyCode: transaction.amount.currency.code,
            currencyScale: transaction.amount.currency.minorUnitScale,
            signedAmountMinor: transaction.signedAmountMinor,
            isPendingHold: BalanceService.isPendingHold(transaction),
            isDeclined: !transaction.status.affectsBalance,
            date: transaction.date
        )
    }
}

public extension BalanceService {

    /// Posted-ledger balance for a scope from pre-projected `BalanceSummand` rows — no `rawMessage`
    /// faulted (PE-015). Snapshots still anchor when provided. Pending holds are excluded from the
    /// ledger figure (matching `availableBalance`'s ledger). Each account's sum stays in its own
    /// currency; the result groups by currency exactly like `balance(for:…)`.
    func balance(
        for scope: BalanceScope,
        accounts: [Account],
        summands: [BalanceSummand],
        snapshots: [BalanceSnapshot] = []
    ) -> BalanceResult {
        let included = scope.resolve(against: accounts)
        var totalsByCode: [String: Money] = [:]
        for account in included {
            let currency = account.currency
            // J2-11: exclude declined rows here too (see `BalanceSummand.isDeclined`).
            let rows = summands.filter {
                $0.accountId == account.id && $0.currencyCode == currency.code && !$0.isPendingHold && !$0.isDeclined
            }
            // Legacy undated summands can be prefiltered for an explicitly supplied snapshot.
            // An account opening date is implicit, so we need dates before applying that boundary.
            let openingUsable = account.openingBalanceAsOf == nil || rows.allSatisfy { $0.date != nil }
            let anchor = Self.latestAnchor(for: account, snapshots: snapshots, considerOpening: openingUsable)
            let postedDelta = rows.reduce(Int64(0)) { sum, row in
                if let anchor, let date = row.date, !anchor.includesMovement(on: date) { return sum }
                return Self.saturatingAdd(sum, row.signedAmountMinor)
            }
            let accountBalance = Money(
                amountMinor: Self.saturatingAdd(anchor?.snapshot.balance.amountMinor ?? 0, postedDelta),
                currency: currency
            )
            let code = currency.code
            if let running = totalsByCode[code] {
                totalsByCode[code] = Money(
                    amountMinor: Self.saturatingAdd(running.amountMinor, accountBalance.amountMinor),
                    currency: currency
                )
            } else {
                totalsByCode[code] = accountBalance
            }
        }
        let totals = totalsByCode.values.sorted { $0.currency.code < $1.currency.code }
        return BalanceResult(totals: totals)
    }
}

// MARK: - Stealth (hidden-balance) mode (v0.10.2)

/// Renders money as a masked placeholder on demand, so a user can keep the app open in public without
/// exposing amounts ("stealth balance mode"). Pure string substitution at **display time** — the
/// underlying `Money`/`BalanceResult` is never altered, only how it is shown. Lives next to balance
/// computation because balances are the primary thing it hides; today's spend reuses the same mask.
public enum StealthMask {
    /// Placeholder shown in place of hidden digits.
    public static let placeholder = "••••"

    /// Mask one amount: keep the currency code (when shown) so a multi-currency view stays legible
    /// ("OMR ••••"), hide the digits.
    public static func mask(_ money: Money, showCode: Bool = true) -> String {
        showCode ? "\(money.currency.code) \(placeholder)" : placeholder
    }

    /// Display string for an amount: masked when `hidden`, otherwise the formatted value.
    ///
    /// The non-hidden branch honours ACC-08 localization when a `locale` is supplied
    /// (`displayString(locale:showCode:)` — grouping, locale decimal separator, Arabic-Indic
    /// digits). Pass `nil` to keep the canonical non-localized form (used by machine/back-compat
    /// paths); user-facing surfaces should pass the active locale.
    public static func display(_ money: Money, hidden: Bool, showCode: Bool = true, locale: Locale? = nil) -> String {
        if hidden { return mask(money, showCode: showCode) }
        if let locale { return money.displayString(locale: locale, showCode: showCode) }
        return money.formatted(showCode: showCode)
    }

    /// SH-027 — auto-stealth under screen capture. The effective hidden state is the user's stealth
    /// preference OR an active screen capture (recording / AirPlay / QuickTime mirror): while the screen
    /// is being captured we force the mask on balances so a live mirror to a TV or Zoom call never shows
    /// real figures. Pure boolean policy so a view can compute it at the presentation boundary; the host
    /// supplies `isScreenCaptured` from `UIScreen.main.isCaptured` + `capturedDidChangeNotification`
    /// (the observer lives in the view layer — see hubNeeds for SH-027).
    public static func effectiveHidden(userHidden: Bool, isScreenCaptured: Bool) -> Bool {
        userHidden || isScreenCaptured
    }
}

// MARK: - SH-031 — Single mask-at-source gate (stealth as a data posture)

/// One place that decides whether a money amount leaves a surface masked, so every NEW amount path
/// (widget snapshot, ledger plist, spoken intent dialog, detail copy) routes through the same gate
/// instead of re-implementing — or forgetting — the mask. Stealth was display-only at `BalanceService`,
/// which meant the real `amountMinor` still reached the widget snapshot and any path that didn't call
/// `StealthMask`; this gate closes that systemically.
///
/// `redactedMinor` returns a zeroed amount when hidden so a value written to an off-app store (widget,
/// plist, audit copy) carries no real figure; `redactedString` returns the masked display string. Hosts
/// that persist amounts should pass them through `redactedMinor` before writing while stealth is on (see
/// hubNeeds: WidgetSnapshotWriter / BalanceLedger routing for SH-031).
public enum StealthGate {

    /// Whether amounts are currently a stealth-protected (hidden) posture, read from the single shared
    /// preference key Home + Settings both use. Nonisolated UserDefaults read so background paths (the
    /// widget writer, the spoken intent) can consult the same source of truth.
    public static func isHidden(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: stealthDefaultsKey)
    }

    /// The single stealth preference key (mirrors `HomeViewModel.balanceHiddenDefaultsKey`); duplicated as
    /// a constant here so off-main / non-UI paths don't need the view model.
    public static let stealthDefaultsKey = "ghawazi.stealthBalance"

    /// Mask-at-SOURCE: when `hidden`, return a zeroed `Money` (same currency/scale) so a real figure never
    /// reaches an off-app store. When not hidden, the original passes through untouched.
    public static func redactedMinor(_ money: Money, hidden: Bool) -> Money {
        hidden ? .zero(in: money.currency) : money
    }

    /// Convenience reading the live preference (and an optional capture override) before redacting.
    public static func redactedMinor(
        _ money: Money,
        defaults: UserDefaults = .standard,
        isScreenCaptured: Bool = false
    ) -> Money {
        redactedMinor(money, hidden: StealthMask.effectiveHidden(
            userHidden: isHidden(defaults: defaults), isScreenCaptured: isScreenCaptured))
    }

    /// Mask-at-source for an array of totals (e.g. a `BalanceResult`'s per-currency totals headed to the
    /// widget snapshot). Each is zeroed when hidden.
    public static func redactedMinor(_ totals: [Money], hidden: Bool) -> [Money] {
        totals.map { redactedMinor($0, hidden: hidden) }
    }

    /// Display string honoring the gate (delegates to `StealthMask` so the placeholder stays one definition).
    ///
    /// Pass the active `locale` on user-facing surfaces so the visible (stealth-off) case is
    /// localized (ACC-08); `nil` keeps the canonical non-localized form for machine paths.
    public static func redactedString(_ money: Money, hidden: Bool, showCode: Bool = true, locale: Locale? = nil) -> String {
        StealthMask.display(money, hidden: hidden, showCode: showCode, locale: locale)
    }
}

// MARK: - SH-024 — Demo / stealth mutual-exclusion arbiter

/// Single arbiter that keeps **demo mode** and **stealth mode** mutually exclusive (product rule: the
/// hand-the-phone demo and balance-stealth are never on together). Stealth was a bare `AppStorage` bool
/// shared by Home + Settings with no coordinator; this is the one place that flips either flag so the
/// other is cleared, instead of each toggle racing the other.
///
/// Pure UserDefaults coordination — the actual UI swap (demo read-scope) and the masking live elsewhere;
/// this only enforces the invariant. Hosts call `enterDemo()` / `enterStealth()` (or the setters) from
/// the Settings/Privacy hub and Home toggle (see hubNeeds for SH-024 wiring).
public enum PrivacyModeArbiter {

    public static let stealthKey = StealthGate.stealthDefaultsKey
    public static let demoKey = "ghawazi.demoMode"

    public static func isStealthOn(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: stealthKey)
    }

    public static func isDemoOn(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: demoKey)
    }

    /// Set stealth, clearing demo when turning stealth on (mutual exclusion). No-op churn when unchanged.
    public static func setStealth(_ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: stealthKey)
        if on { defaults.set(false, forKey: demoKey) }
    }

    /// Set demo, clearing stealth when turning demo on (mutual exclusion).
    public static func setDemo(_ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: demoKey)
        if on { defaults.set(false, forKey: stealthKey) }
    }

    public static func enterStealth(defaults: UserDefaults = .standard) { setStealth(true, defaults: defaults) }
    public static func enterDemo(defaults: UserDefaults = .standard) { setDemo(true, defaults: defaults) }

    /// Toggle stealth through the arbiter so the exclusion invariant always holds (replacement for the
    /// raw `AppStorage` toggle in Home/Settings). Returns the new stealth state.
    @discardableResult
    public static func toggleStealth(defaults: UserDefaults = .standard) -> Bool {
        let next = !isStealthOn(defaults: defaults)
        setStealth(next, defaults: defaults)
        return next
    }
}

// MARK: - Repository convenience

public extension BalanceService {
    /// App wiring: fetch transactions from the repository, then compute. Snapshots are injected (a
    /// snapshot store does not exist yet); pass `[]` to fall back to running totals.
    func balance(
        for scope: BalanceScope,
        accounts: [Account],
        snapshots: [BalanceSnapshot] = [],
        using repository: any TransactionRepository
    ) async throws -> BalanceResult {
        let transactions = try await repository.fetchAll()
        return balance(for: scope, accounts: accounts, transactions: transactions, snapshots: snapshots)
    }
}

// MARK: - PF-H — checkpoint-aware balance read (Home stops paying for a full-history fetch)

/// Per-account posted-ledger balances resolved via the PF-H running-total checkpoint (or a full recompute
/// that also refreshes the checkpoint), plus whether a restore/replace was detected along the way.
public struct CheckpointedBalances: Sendable {
    /// One posted-ledger `Money` per account that has data, keyed by account id. Resolve this against any
    /// `BalanceScope` with `BalanceService.balance(for:accounts:accountBalances:)` — the SAME cheap,
    /// synchronous, in-memory aggregation the `transactions:`-based overload uses, so scope switching
    /// stays instant (PF-H must not regress that documented behavior).
    public let accountBalances: [UUID: Money]
    /// True when a decodable, correctly-versioned checkpoint named a DIFFERENT store than the repository's
    /// CURRENT identity while the store already holds transactions — i.e. a detected restore/replace, as
    /// opposed to "no checkpoint yet". See PF-H design point 6 / `BalanceReconciliation`.
    public let restoreDetected: Bool
    /// No monetary value is available. Do not derive a zero balance or persist history.
    public let loadFailed: Bool

    init(accountBalances: [UUID: Money], restoreDetected: Bool, loadFailed: Bool = false) {
        self.accountBalances = accountBalances
        self.restoreDetected = restoreDetected
        self.loadFailed = loadFailed
    }

    static let unavailable = CheckpointedBalances(accountBalances: [:], restoreDetected: false, loadFailed: true)
}

public extension BalanceService {

    /// PF-H — the checkpoint-aware balance read: the only place that reads, validates, or writes a
    /// `BalanceCheckpoint`. Validity is a CONJUNCTION — ALL of (a) the checkpoint decodes, (b) its schema
    /// version matches, (c) its `storeUUID` matches `repository`'s CURRENT identity, (d) its `epoch`
    /// matches the repository's current mutation counter — or this fails safe to a full recompute (which
    /// also self-heals the checkpoint for the next call, so the fast path is available again immediately).
    /// A repository that doesn't conform to `BalanceCheckpointIdentitySource` (in-memory fakes,
    /// `DecoyTransactionRepository`) never gets the fast path — always a full recompute, exactly as before
    /// PF-H, so decoy/preview/test repositories need no change of their own.
    ///
    /// - Parameter preloadedTransactions: reuse an already-fetched full list instead of a second fetch
    ///   (e.g. `HomeViewModel` already loaded this for other dashboard figures) when a recompute is
    ///   needed. `nil` fetches from `repository` only if a recompute actually happens.
    func checkpointedAccountBalances(
        accounts: [Account],
        snapshots: [BalanceSnapshot] = [],
        preloadedTransactions: [Transaction]? = nil,
        repository: any TransactionRepository
    ) async -> CheckpointedBalances {
        guard let identitySource = repository as? any BalanceCheckpointIdentitySource else {
            guard let transactions = try? await fetchOrUse(preloadedTransactions, repository: repository) else { return .unavailable }
            return CheckpointedBalances(
                accountBalances: perAccountBalances(accounts: accounts, transactions: transactions, snapshots: snapshots),
                restoreDetected: false
            )
        }

        let (storeUUID, epoch) = await identitySource.checkpointIdentity()
        let existing = BalanceCheckpointStore.load()
        let inputDigest = checkpointInputDigest(accounts: accounts, snapshots: snapshots)

        if let existing, existing.schemaVersion == BalanceCheckpoint.schemaVersion,
           existing.storeUUID == storeUUID, existing.epoch == epoch,
           let inputDigest, existing.inputDigest == inputDigest,
           existing.accountBalances.count == accounts.count,
           accounts.allSatisfy({ existing.accountBalances[$0.id]?.currencyCode == $0.currency.code }) {
            // Fast path — zero transaction fetches, zero disk decode beyond the tiny checkpoint file
            // already read above.
            var balances: [UUID: Money] = [:]
            for account in accounts {
                guard let entry = existing.accountBalances[account.id] else { return .unavailable }
                balances[account.id] = Money(amountMinor: entry.amountMinor, currency: account.currency)
            }
            return CheckpointedBalances(accountBalances: balances, restoreDetected: false)
        }

        // Any other state — absent, corrupt, wrong schema, wrong storeUUID, wrong epoch — fails safe to a
        // full recompute. Never serve a partial/zero-based number.
        guard let transactions = try? await fetchOrUse(preloadedTransactions, repository: repository) else { return .unavailable }
        let balances = perAccountBalances(accounts: accounts, transactions: transactions, snapshots: snapshots)

        // A checkpoint that decodes + matches schema but names a DIFFERENT store, while the store already
        // holds data, means the underlying store was replaced/restored — never silently degrade to a
        // zero-start total with no signal; the caller (Home) surfaces the existing re-anchor prompt.
        let restoreDetected = existing != nil
            && existing?.schemaVersion == BalanceCheckpoint.schemaVersion
            && existing?.storeUUID != storeUUID
            && !transactions.isEmpty

        let finalIdentity = await identitySource.checkpointIdentity()
        guard (storeUUID, epoch) == finalIdentity, !Task.isCancelled else { return .unavailable }
        writeCheckpoint(accounts: accounts, balances: balances, storeUUID: storeUUID, epoch: epoch, inputDigest: inputDigest)
        return CheckpointedBalances(accountBalances: balances, restoreDetected: restoreDetected)
    }

    /// Cheap, synchronous, in-memory aggregation of precomputed per-account balances against a scope — the
    /// SAME grouping/summing rule `balance(for:accounts:transactions:snapshots:)` uses, so a caller (Home)
    /// can switch scope instantly without re-fetching or re-decoding anything.
    func balance(for scope: BalanceScope, accounts: [Account], accountBalances: [UUID: Money]) -> BalanceResult {
        let included = scope.resolve(against: accounts)
        var totalsByCode: [String: Money] = [:]
        for account in included {
            guard let money = accountBalances[account.id] else { continue }
            if let running = totalsByCode[money.currency.code] {
                totalsByCode[money.currency.code] = Money(
                    amountMinor: Self.saturatingAdd(running.amountMinor, money.amountMinor), currency: money.currency
                )
            } else {
                totalsByCode[money.currency.code] = money
            }
        }
        return BalanceResult(totals: totalsByCode.values.sorted { $0.currency.code < $1.currency.code })
    }

    private func fetchOrUse(_ preloaded: [Transaction]?, repository: any TransactionRepository) async throws -> [Transaction] {
        if let preloaded {
            // A partial page or a failed count is never a complete checkpoint input.
            guard try await repository.count(query: TransactionQuery()) == preloaded.count else {
                throw AccountStoreError.staleReview
            }
            return preloaded
        }
        return try await repository.fetchAll()
    }

    /// Build the per-account balance map with the EXACT SAME arithmetic
    /// `balance(for:accounts:transactions:snapshots:)` uses per account (the private per-account helper
    /// above), so a checkpoint self-heal can never disagree with a full recompute.
    func perAccountBalances(
        accounts: [Account], transactions: [Transaction], snapshots: [BalanceSnapshot]
    ) -> [UUID: Money] {
        // The private balance helper expects one account's inputs, just like the uncached scope path.
        let txByAccount = Dictionary(grouping: transactions, by: \.accountId)
        let snapshotsByAccount = Dictionary(grouping: snapshots, by: \.accountId)
        var out: [UUID: Money] = [:]
        for account in accounts {
            out[account.id] = balance(for: account, transactions: txByAccount[account.id] ?? [],
                                     snapshots: snapshotsByAccount[account.id] ?? [])
        }
        return out
    }

    /// Persist a fresh checkpoint over EVERY account (not just the caller's current scope) so a later,
    /// different-scope read also hits the fast path. SH-031: deliberately bypasses `StealthGate` — see
    /// `BalanceCheckpointStore`'s doc comment and `BalanceCheckpointTests`.
    private func writeCheckpoint(
        accounts: [Account], balances: [UUID: Money], storeUUID: UUID, epoch: Int64, inputDigest: String?
    ) {
        var entries: [UUID: CheckpointAccountBalance] = [:]
        for (accountId, money) in balances {
            entries[accountId] = CheckpointAccountBalance(amountMinor: money.amountMinor, currencyCode: money.currency.code)
        }
        BalanceCheckpointStore.save(BalanceCheckpoint(storeUUID: storeUUID, epoch: epoch, accountBalances: entries, inputDigest: inputDigest))
    }

    /// Anchor/account-only changes do not mutate the transaction epoch. Bind those small inputs too.
    private func checkpointInputDigest(accounts: [Account], snapshots: [BalanceSnapshot]) -> String? {
        // BalanceLedger generates fresh snapshot UUIDs on each read; only semantic fields are inputs.
        struct Anchor: Encodable {
            let accountId: UUID; let balance: Money; let capturedAt: Date; let source: ImportSource
        }
        struct Inputs: Encodable {
            // Checkpoints produced before opening balances participated must be recalculated.
            let calculationVersion = 2
            let accounts: [Account]
            let snapshots: [Anchor]
        }
        let anchors = snapshots.map { Anchor(accountId: $0.accountId, balance: $0.balance, capturedAt: $0.capturedAt, source: $0.source) }
            .sorted {
                if $0.accountId != $1.accountId { return $0.accountId.uuidString < $1.accountId.uuidString }
                if $0.capturedAt != $1.capturedAt { return $0.capturedAt < $1.capturedAt }
                if $0.balance.amountMinor != $1.balance.amountMinor { return $0.balance.amountMinor < $1.balance.amountMinor }
                if $0.balance.currency != $1.balance.currency { return $0.balance.currency.code < $1.balance.currency.code }
                return $0.source.rawValue < $1.source.rawValue
            }
        let inputs = Inputs(accounts: accounts.sorted { $0.id.uuidString < $1.id.uuidString },
                            snapshots: anchors)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(inputs) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
