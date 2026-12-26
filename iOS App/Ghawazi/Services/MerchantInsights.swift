// Pure, offline merchant analytics: per-merchant spend history, first-visit detection, largest spends.
//
// Tasks 45/47/48/53 logic lives here as a stateless, `Sendable` value type — exactly like
// `ReportingService`: the caller passes the transactions, this does the integer-minor-unit arithmetic,
// one currency at a time, never any implicit FX. It is trivially unit-testable and reusable on Android.
//
// "Merchant" is keyed off `Transaction.merchantName`, normalized through the SAME deterministic
// `MerchantNormalizer` the parser uses, so display variants ("LULU", "Lulu Hypermarket") collapse to one
// canonical merchant. Spend = debits only (credits are refunds/income); a refund is surfaced separately as
// a credit count so the history reads honestly.
import Foundation

/// A single merchant's spend rolled up for the detail page (Task 45). One currency only.
public struct MerchantSpendSummary: Hashable, Sendable, Identifiable {
    /// Canonical (normalized) merchant name — the identity used to group, also the display name.
    public let merchant: String
    public let currency: Currency
    /// Total debited at this merchant in `currency`.
    public let totalSpent: Money
    /// Number of debit transactions.
    public let debitCount: Int
    /// Number of credit (refund/reversal) transactions — shown so the history isn't misread.
    public let creditCount: Int
    /// Mean debit (total / debitCount), 0 when there were no debits.
    public let average: Money
    /// The largest single debit at this merchant (nil when no debits).
    public let largest: Money?
    /// First and last debit dates at this merchant (nil when no debits).
    public let firstDate: Date?
    public let lastDate: Date?

    public var id: String { merchant + "|" + currency.code }
    public var isEmpty: Bool { debitCount == 0 && creditCount == 0 }

    public init(merchant: String, currency: Currency, totalSpent: Money, debitCount: Int,
                creditCount: Int, average: Money, largest: Money?, firstDate: Date?, lastDate: Date?) {
        self.merchant = merchant
        self.currency = currency
        self.totalSpent = totalSpent
        self.debitCount = debitCount
        self.creditCount = creditCount
        self.average = average
        self.largest = largest
        self.firstDate = firstDate
        self.lastDate = lastDate
    }
}

/// One row in the "largest transactions" list (Task 48): the transaction plus its normalized merchant
/// label, so the UI can show a clean name without re-normalizing.
public struct LargestTransactionRow: Hashable, Sendable, Identifiable {
    public let transaction: Transaction
    /// Normalized merchant display label, or a localized "unknown merchant" sentinel the UI supplies.
    public let merchantLabel: String
    public var id: UUID { transaction.id }

    public init(transaction: Transaction, merchantLabel: String) {
        self.transaction = transaction
        self.merchantLabel = merchantLabel
    }
}

/// Pure merchant analytics. Construct cheaply; inject a `MerchantNormalizer` so the grouping key matches
/// the parser's canonicalization (and so tests can pin a rule table).
public struct MerchantInsights: Sendable {

    private let normalizer: MerchantNormalizer
    /// Task 49 — user merchant-alias merges, applied on top of the built-in normalizer so two spellings
    /// the user has explicitly merged collapse to the SAME grouping key here too (spend summaries,
    /// first-visit, largest-transactions, counterparty report). Defaults to a fresh load from the
    /// on-device store; callers that already hold a cached resolver (a view/service loading it once per
    /// lifecycle) should pass it in explicitly instead of relying on this default re-reading disk.
    private let resolver: MerchantAliasResolver

    public init(normalizer: MerchantNormalizer = MerchantNormalizer(),
                resolver: MerchantAliasResolver = MerchantAliasStore.loadResolver()) {
        self.normalizer = normalizer
        self.resolver = resolver
    }

    /// The canonical merchant key for a transaction, or `nil` when it has no merchant name.
    public func merchantKey(for transaction: Transaction) -> String? {
        guard let raw = transaction.merchantName, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let canonical = normalizer.normalize(raw, applying: resolver)
        return canonical.isEmpty ? nil : canonical
    }

    // MARK: - PE-047 · merchant-key index (normalize once, not O(M×T))
    //
    // The unindexed methods above each re-run `merchantKey` (a full `MerchantNormalizer.normalize`)
    // over every transaction, so a merchant-list screen or a scrolling detail view pays
    // O(merchants × transactions) normalizations. `MerchantKeyIndex` runs the normalizer exactly
    // ONCE per transaction and exposes the two lookups every caller needs:
    //   • `transactions(forKey:)` — the members of a merchant, already grouped, and
    //   • `key(for:)` — the cached canonical key of a single transaction id.
    // Build it once per data version (e.g. in a view's `init`/`@State` or a `recompute()` pass),
    // then call the `index:` overloads below instead of re-deriving keys per body. The math is
    // identical to the unindexed path; this only removes redundant normalization work.

    /// A precomputed, immutable map from canonical merchant key → its transactions, plus a reverse
    /// id → key cache. Pure value type; `Sendable`; cheap to pass around and reuse across views.
    public struct MerchantKeyIndex: Sendable {
        /// canonical key → all transactions that resolved to it, pre-sorted newest-first
        /// (`date` descending, then `createdAt` descending) so detail lists need no per-call sort.
        public let byKey: [String: [Transaction]]
        /// transaction id → its canonical key (absent when the row had no resolvable merchant).
        public let keyByTransaction: [UUID: String]

        /// The distinct canonical merchant keys present, sorted for deterministic iteration.
        public var keys: [String] { byKey.keys.sorted() }

        public init(byKey: [String: [Transaction]], keyByTransaction: [UUID: String]) {
            self.byKey = byKey
            self.keyByTransaction = keyByTransaction
        }

        /// The transactions grouped under `key` (empty when the key is unknown).
        public func transactions(forKey key: String) -> [Transaction] { byKey[key] ?? [] }

        /// The cached canonical key for a transaction (nil when it had no resolvable merchant).
        public func key(for transaction: Transaction) -> String? { keyByTransaction[transaction.id] }
    }

    /// Build the merchant-key index over `transactions`, normalizing each merchant name exactly once.
    /// Optionally restrict to one `currency` and/or one `direction` so callers that only care about
    /// debit-spend (the common case) don't index rows they'll never read.
    public func buildIndex(_ transactions: [Transaction],
                           currency: Currency? = nil,
                           direction: TransactionDirection? = nil) -> MerchantKeyIndex {
        var byKey: [String: [Transaction]] = [:]
        var keyByTx: [UUID: String] = [:]
        byKey.reserveCapacity(transactions.count)
        keyByTx.reserveCapacity(transactions.count)
        for tx in transactions {
            if let currency, tx.amount.currency != currency { continue }
            if let direction, tx.direction != direction { continue }
            guard let key = merchantKey(for: tx) else { continue }
            keyByTx[tx.id] = key
            byKey[key, default: []].append(tx)
        }
        // Pre-sort each key's members newest-first ONCE at build time so the detail-list lookup
        // (`transactions(forMerchant:currency:using:)`) can return a filtered slice without re-sorting
        // on every call. Order-agnostic consumers (summaries, first-visit) are unaffected.
        for key in byKey.keys {
            byKey[key]?.sort { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.createdAt > rhs.createdAt
            }
        }
        return MerchantKeyIndex(byKey: byKey, keyByTransaction: keyByTx)
    }

    /// Index-backed members of `merchant` in `currency`, newest first. Same result as
    /// `transactions(forMerchant:currency:in:)` but reuses the prebuilt keys (no re-normalization).
    /// The index members are already sorted newest-first (see `buildIndex`), and `filter` preserves
    /// that relative order, so no per-call sort is needed.
    public func transactions(forMerchant merchant: String, currency: Currency,
                             using index: MerchantKeyIndex) -> [Transaction] {
        index.transactions(forKey: merchant)
            .filter { $0.amount.currency == currency }
    }

    /// Index-backed spend summary — identical arithmetic to `summary(forMerchant:currency:in:)`,
    /// but pulls members from the prebuilt index instead of re-scanning + re-normalizing.
    public func summary(forMerchant merchant: String, currency: Currency,
                        using index: MerchantKeyIndex) -> MerchantSpendSummary {
        let mine = index.transactions(forKey: merchant).filter { $0.amount.currency == currency }
        return Self.summarize(merchant: merchant, currency: currency, members: mine)
    }

    /// Index-backed list of every merchant with debit-spend in `currency`, ordered total-descending
    /// (deterministic name tie-break) — the O(T) replacement for `allMerchantSummaries`.
    public func allMerchantSummaries(currency: Currency, using index: MerchantKeyIndex) -> [MerchantSpendSummary] {
        index.byKey.keys
            .map { summary(forMerchant: $0, currency: currency, using: index) }
            .filter { $0.debitCount > 0 }
            .sorted {
                $0.totalSpent.amountMinor != $1.totalSpent.amountMinor
                    ? $0.totalSpent.amountMinor > $1.totalSpent.amountMinor
                    : $0.merchant < $1.merchant
            }
    }

    /// Round-to-nearest integer division for non-negative minor-unit means (ING-21). Plain `/` truncates
    /// toward zero (10000/3 = 3333), so the stored average loses minor units and doesn't reconcile with
    /// total/count. Both operands are non-negative here (summed debit/credit amounts, positive count).
    static func roundedMean(_ total: Int64, _ count: Int) -> Int64 {
        guard count > 0 else { return 0 }
        let c = Int64(count)
        return (total + c / 2) / c
    }

    /// Shared summary arithmetic, factored so the indexed and unindexed paths stay byte-identical.
    static func summarize(merchant: String, currency: Currency, members: [Transaction]) -> MerchantSpendSummary {
        let debits = members.filter { $0.status.affectsBalance && $0.direction == .debit && !$0.excludedFromReports }
        let credits = members.filter { $0.status.affectsBalance && $0.direction == .credit && !$0.excludedFromReports }
        let totalMinor = debits.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let largestMinor = debits.map(\.amount.amountMinor).max()
        let avgMinor = roundedMean(totalMinor, debits.count)
        let debitDates = debits.map(\.date)
        return MerchantSpendSummary(
            merchant: merchant,
            currency: currency,
            totalSpent: Money(amountMinor: totalMinor, currency: currency),
            debitCount: debits.count,
            creditCount: credits.count,
            average: Money(amountMinor: avgMinor, currency: currency),
            largest: largestMinor.map { Money(amountMinor: $0, currency: currency) },
            firstDate: debitDates.min(),
            lastDate: debitDates.max()
        )
    }

    // MARK: - Task 45 · per-merchant spend summary

    /// All transactions at `merchant` (canonical key) in `currency`, newest first — the detail page's list.
    public func transactions(forMerchant merchant: String, currency: Currency,
                             in transactions: [Transaction]) -> [Transaction] {
        transactions
            .filter { $0.amount.currency == currency && merchantKey(for: $0) == merchant }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.createdAt > rhs.createdAt
            }
    }

    /// The spend summary for one merchant in one currency (Task 45).
    public func summary(forMerchant merchant: String, currency: Currency,
                        in transactions: [Transaction]) -> MerchantSpendSummary {
        let mine = transactions.filter { $0.amount.currency == currency && merchantKey(for: $0) == merchant }
        return Self.summarize(merchant: merchant, currency: currency, members: mine)
    }

    /// Index-backed first-visit id set — same result as `firstVisitIds(in:)`, reusing cached keys
    /// (PE-047: no per-row re-normalization).
    public func firstVisitIds(using index: MerchantKeyIndex) -> Set<UUID> {
        var firstByMerchant: [String: Transaction] = [:]
        for (key, members) in index.byKey {
            for tx in members {
                if let existing = firstByMerchant[key] {
                    let isEarlier = tx.date < existing.date
                        || (tx.date == existing.date && tx.createdAt < existing.createdAt)
                    if isEarlier { firstByMerchant[key] = tx }
                } else {
                    firstByMerchant[key] = tx
                }
            }
        }
        return Set(firstByMerchant.values.map(\.id))
    }

    /// Every merchant that has spend in `currency`, summarized and ordered by total descending
    /// (deterministic name tie-break). Powers a merchant-list screen and the nudge baselines.
    public func allMerchantSummaries(currency: Currency, in transactions: [Transaction]) -> [MerchantSpendSummary] {
        var keys = Set<String>()
        for tx in transactions where tx.status.affectsBalance && tx.direction == .debit && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance {
            if let key = merchantKey(for: tx) { keys.insert(key) }
        }
        return keys
            .map { summary(forMerchant: $0, currency: currency, in: transactions) }
            .sorted {
                $0.totalSpent.amountMinor != $1.totalSpent.amountMinor
                    ? $0.totalSpent.amountMinor > $1.totalSpent.amountMinor
                    : $0.merchant < $1.merchant
            }
    }

    // MARK: - Task 47 · first-time-at-merchant

    /// Whether `candidate` is the FIRST transaction at its merchant within `history` (Task 47).
    ///
    /// `history` should be the full set the candidate belongs to (the candidate may or may not be present).
    /// True when no OTHER transaction (by id) shares the candidate's canonical merchant AND occurred on or
    /// before it. Ties on the exact same `date` are broken by `createdAt` so exactly one row is "first".
    /// Returns false when the candidate has no resolvable merchant (we can't claim a first visit we can't key).
    public func isFirstVisit(_ candidate: Transaction, in history: [Transaction]) -> Bool {
        guard let key = merchantKey(for: candidate) else { return false }
        for other in history where other.id != candidate.id {
            guard merchantKey(for: other) == key else { continue }
            if other.date < candidate.date { return false }
            if other.date == candidate.date && other.createdAt < candidate.createdAt { return false }
        }
        return true
    }

    /// The set of transaction ids that are each the first-ever visit to their merchant, across `transactions`
    /// (Task 47, batch form for list decoration). One id per distinct merchant.
    public func firstVisitIds(in transactions: [Transaction]) -> Set<UUID> {
        var firstByMerchant: [String: Transaction] = [:]
        for tx in transactions {
            guard let key = merchantKey(for: tx) else { continue }
            if let existing = firstByMerchant[key] {
                let isEarlier = tx.date < existing.date
                    || (tx.date == existing.date && tx.createdAt < existing.createdAt)
                if isEarlier { firstByMerchant[key] = tx }
            } else {
                firstByMerchant[key] = tx
            }
        }
        return Set(firstByMerchant.values.map(\.id))
    }

    // MARK: - Task 48 · largest transactions list

    /// The largest debits in `currency`, descending, with a deterministic tie-break (mirrors
    /// `ReportingService.largestDebit`: amount, then newest date, then createdAt, then id). `limit` caps
    /// the list (default 20). `unknownMerchantLabel` is the localized label used when a row has no merchant.
    public func largestTransactions(currency: Currency, in transactions: [Transaction],
                                    limit: Int = 20, unknownMerchantLabel: String) -> [LargestTransactionRow] {
        transactions
            .filter { $0.status.affectsBalance && $0.direction == .debit && $0.amount.currency == currency && !$0.excludedFromReports && $0.status.affectsBalance }
            .sorted { lhs, rhs in
                if lhs.amount.amountMinor != rhs.amount.amountMinor { return lhs.amount.amountMinor > rhs.amount.amountMinor }
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .prefix(max(0, limit))
            .map { LargestTransactionRow(transaction: $0, merchantLabel: merchantKey(for: $0) ?? unknownMerchantLabel) }
    }

    // MARK: - Unknown-counterparty product signal · unattributed spend

    /// PART B — the total spend that has NO resolvable merchant/payee (`merchantKey(for:)` returns nil):
    /// the parser found nothing to extract, or the field was cleared. This is a deliberate, honest
    /// aggregate the user can SEE ("how much of my spend is unattributed") — a real product signal that a
    /// bank template needs work — and it is kept STRICTLY SEPARATE from `allMerchantSummaries`: it must
    /// never appear there as if it were a real business (no fake "Unknown" merchant entry, no polluting
    /// "top merchant"/first-visit/largest-transaction picks — see `MerchantInsightsTests`).
    public struct UnattributedSpendSummary: Hashable, Sendable {
        public let currency: Currency
        /// Total debited across every transaction with no resolvable merchant, in `currency`.
        public let totalSpent: Money
        /// Number of such debit transactions.
        public let debitCount: Int
        public var isEmpty: Bool { debitCount == 0 }

        public init(currency: Currency, totalSpent: Money, debitCount: Int) {
            self.currency = currency
            self.totalSpent = totalSpent
            self.debitCount = debitCount
        }
    }

    /// The unattributed-spend rollup for `currency` (Part B). Same debit-only, non-excluded,
    /// non-declined filter as `allMerchantSummaries`/`largestTransactions`, restricted to rows where
    /// `merchantKey(for:)` is nil instead of non-nil — the two are complementary partitions of the same
    /// debit set, so summing this total with every `allMerchantSummaries` total reconciles to the whole.
    public func unattributedSpendSummary(currency: Currency, in transactions: [Transaction]) -> UnattributedSpendSummary {
        let debits = transactions.filter {
            $0.status.affectsBalance && $0.direction == .debit && $0.amount.currency == currency
                && !$0.excludedFromReports && $0.status.affectsBalance
                && merchantKey(for: $0) == nil
        }
        let totalMinor = debits.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        return UnattributedSpendSummary(
            currency: currency,
            totalSpent: Money(amountMinor: totalMinor, currency: currency),
            debitCount: debits.count
        )
    }

    /// The individual unattributed-spend transactions behind `unattributedSpendSummary`, newest first —
    /// the drill-down list for the "Unattributed spend" report card. Same filter, so the count always
    /// matches `unattributedSpendSummary(...).debitCount`.
    public func unattributedTransactions(currency: Currency, in transactions: [Transaction]) -> [Transaction] {
        transactions
            .filter {
                $0.status.affectsBalance && $0.direction == .debit && $0.amount.currency == currency
                    && !$0.excludedFromReports && $0.status.affectsBalance
                    && merchantKey(for: $0) == nil
            }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.createdAt > rhs.createdAt
            }
    }

    // MARK: - Task 53 · merchant spend nudge (Advanced)

    /// A nudge fired when recent spend at a merchant is notably above its own historical baseline.
    public struct SpendNudge: Hashable, Sendable, Identifiable {
        public let merchant: String
        public let currency: Currency
        /// Spend in the recent window.
        public let recentTotal: Money
        /// The per-window baseline this is compared against (mean of prior windows).
        public let baseline: Money
        /// recentTotal / baseline as a ratio (e.g. 1.8 == 80% above baseline). Always > threshold.
        public let ratio: Double
        public var id: String { merchant + "|" + currency.code }

        public init(merchant: String, currency: Currency, recentTotal: Money, baseline: Money, ratio: Double) {
            self.merchant = merchant
            self.currency = currency
            self.recentTotal = recentTotal
            self.baseline = baseline
            self.ratio = ratio
        }
    }

    /// Compute spend nudges (Task 53). For each merchant, compare spend in the trailing `windowDays` against
    /// the mean spend across the SAME-length prior windows that had any spend; emit a nudge when the recent
    /// window exceeds the baseline by `threshold` (default 1.5x) and the baseline is non-trivial.
    ///
    /// Pure and deterministic: pass `now` so it's testable. `minBaselineMinor` avoids noisy nudges off tiny
    /// historical amounts. Sorted by ratio descending. This is the ADVANCED-only insight — the caller gates
    /// it behind `featureFlags.advancedMode` AND the premium/advanced-reports entitlement; the math is free.
    public func spendNudges(currency: Currency, in transactions: [Transaction], now: Date,
                            windowDays: Int = 30, threshold: Double = 1.5,
                            minBaselineMinor: Int64 = 0,
                            calendar: Calendar = ReportingService.reportCalendar) -> [SpendNudge] {
        let days = max(1, windowDays)
        // Bucket by calendar days (DST-safe, aligns to local midnight boundaries) rather than raw
        // 86400-second slabs, so a "30-day" window is a real 30 calendar days across DST changes.
        let recentCutoff = calendar.date(byAdding: .day, value: -days, to: now) ?? now
        var byMerchant: [String: [Transaction]] = [:]
        for tx in transactions where tx.amount.currency == currency && ReportingService.movement(tx) == .spend {
            if Task.isCancelled { return [] }
            guard let key = merchantKey(for: tx) else { continue }
            byMerchant[key, default: []].append(tx)
        }

        var nudges: [SpendNudge] = []
        for (merchant, txns) in byMerchant {
            guard !Task.isCancelled else { return [] }
            guard txns.contains(where: { $0.date > recentCutoff && $0.date <= now }),
                  let earliest = txns.lazy.map(\.date).min(), earliest < recentCutoff else { continue }
            var recentMinor: Int64 = 0
            // Each prior window is (start, end]. Index only occupied windows
            // by elapsed calendar days. Never rescan a merchant for every empty
            // month between a sparse import and today.
            var prior: [Int: Int64] = [:]
            for tx in txns where tx.date <= now {
                if tx.date > recentCutoff {
                    recentMinor = ReportingService.saturatingAdd(recentMinor, tx.amount.amountMinor)
                    continue
                }
                guard let elapsed = calendar.dateComponents([.day], from: tx.date, to: recentCutoff).day,
                      elapsed >= 0 else { continue }
                let index = elapsed / days
                let (offset, overflow) = days.multipliedReportingOverflow(by: index + 1)
                guard !overflow, let start = calendar.date(byAdding: .day, value: -offset, to: recentCutoff),
                      start >= earliest, tx.date > start else { continue }
                prior[index] = ReportingService.saturatingAdd(prior[index] ?? 0, tx.amount.amountMinor)
            }
            let occupied = prior.values.filter { $0 > 0 }
            guard recentMinor > 0, !occupied.isEmpty else { continue }
            let baselineMinor = ReportingService.saturatingSum(occupied) / Int64(occupied.count)
            guard baselineMinor > 0, baselineMinor >= minBaselineMinor else { continue }

            let ratio = Double(recentMinor) / Double(baselineMinor)
            guard ratio >= threshold else { continue }
            nudges.append(SpendNudge(
                merchant: merchant, currency: currency,
                recentTotal: Money(amountMinor: recentMinor, currency: currency),
                baseline: Money(amountMinor: baselineMinor, currency: currency),
                ratio: ratio))
        }
        return nudges.sorted { $0.ratio != $1.ratio ? $0.ratio > $1.ratio : $0.merchant < $1.merchant }
    }

    // MARK: - NF-083 · counterparty / payee report (the non-spend side)
    //
    // The merchant report above answers "where does my money GO" off debit rows. This mirror answers
    // "who do I send/receive money with" off CREDIT rows — salary payer, family transfers, settlements,
    // refunds. The counterparty is keyed off the same `merchantName` field (on a transfer/credit row it
    // holds the sender/payer name) run through the SAME deterministic `MerchantNormalizer`, so variants
    // collapse to one canonical party. Pure, offline, one currency at a time — no AI, no FX. The UI
    // (a `CounterpartyReportView`) and any richer `Sharing`-model counterparty type are cross-file and
    // reported as hub needs; this is the reusable analytics core.

    /// One counterparty rolled up over credit/transfer activity (NF-083). One currency only.
    public struct CounterpartySummary: Hashable, Sendable, Identifiable {
        /// Canonical (normalized) counterparty name — identity used to group, also the display name.
        public let counterparty: String
        public let currency: Currency
        /// Total received FROM this counterparty (sum of credit amounts).
        public let totalReceived: Money
        /// Number of credit transactions (money in).
        public let creditCount: Int
        /// Number of debit transactions toward this same party (money out / outgoing transfers),
        /// surfaced so a two-way relationship (e.g. family settlements) reads honestly.
        public let debitCount: Int
        /// Total sent TO this counterparty (sum of debit amounts).
        public let totalSent: Money
        /// Net flow (received − sent); positive = net inflow from this party.
        public let netMinor: Int64
        /// Mean credit (totalReceived / creditCount), 0 when there were no credits.
        public let averageReceived: Money
        /// Largest single credit from this party (nil when no credits).
        public let largestReceived: Money?
        /// First and last credit dates with this party (nil when no credits).
        public let firstDate: Date?
        public let lastDate: Date?

        public var id: String { counterparty + "|" + currency.code }
        public var isEmpty: Bool { creditCount == 0 && debitCount == 0 }
        public var net: Money { Money(amountMinor: netMinor, currency: currency) }

        public init(counterparty: String, currency: Currency, totalReceived: Money, creditCount: Int,
                    debitCount: Int, totalSent: Money, netMinor: Int64, averageReceived: Money,
                    largestReceived: Money?, firstDate: Date?, lastDate: Date?) {
            self.counterparty = counterparty
            self.currency = currency
            self.totalReceived = totalReceived
            self.creditCount = creditCount
            self.debitCount = debitCount
            self.totalSent = totalSent
            self.netMinor = netMinor
            self.averageReceived = averageReceived
            self.largestReceived = largestReceived
            self.firstDate = firstDate
            self.lastDate = lastDate
        }
    }

    /// The summary for one counterparty in one currency (NF-083), scanning `transactions` directly.
    public func counterpartySummary(for counterparty: String, currency: Currency,
                                    in transactions: [Transaction]) -> CounterpartySummary {
        let mine = transactions.filter { $0.amount.currency == currency && merchantKey(for: $0) == counterparty }
        return Self.summarizeCounterparty(counterparty: counterparty, currency: currency, members: mine)
    }

    /// Every counterparty with CREDIT activity in `currency`, summarized and ordered by total received
    /// descending (deterministic name tie-break) — the mirror of `allMerchantSummaries`. Powers the
    /// recipient/payee report screen. Pure and offline.
    public func allCounterpartySummaries(currency: Currency,
                                         in transactions: [Transaction]) -> [CounterpartySummary] {
        var keys = Set<String>()
        for tx in transactions where tx.status.affectsBalance && tx.direction == .credit && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance {
            if let key = merchantKey(for: tx) { keys.insert(key) }
        }
        return keys
            .map { counterpartySummary(for: $0, currency: currency, in: transactions) }
            .sorted {
                $0.totalReceived.amountMinor != $1.totalReceived.amountMinor
                    ? $0.totalReceived.amountMinor > $1.totalReceived.amountMinor
                    : $0.counterparty < $1.counterparty
            }
    }

    /// Index-backed variant of `allCounterpartySummaries` (PE-047 — no re-normalization). Pass an index
    /// built without a direction filter so both credit and debit legs of each party are present.
    public func allCounterpartySummaries(currency: Currency,
                                         using index: MerchantKeyIndex) -> [CounterpartySummary] {
        index.byKey.keys
            .map { key -> CounterpartySummary in
                let members = index.transactions(forKey: key).filter { $0.amount.currency == currency }
                return Self.summarizeCounterparty(counterparty: key, currency: currency, members: members)
            }
            .filter { $0.creditCount > 0 }
            .sorted {
                $0.totalReceived.amountMinor != $1.totalReceived.amountMinor
                    ? $0.totalReceived.amountMinor > $1.totalReceived.amountMinor
                    : $0.counterparty < $1.counterparty
            }
    }

    /// Shared counterparty arithmetic (factored so direct and indexed paths stay identical).
    static func summarizeCounterparty(counterparty: String, currency: Currency,
                                      members: [Transaction]) -> CounterpartySummary {
        let credits = members.filter { $0.status.affectsBalance && $0.direction == .credit && !$0.excludedFromReports }
        let debits = members.filter { $0.status.affectsBalance && $0.direction == .debit && !$0.excludedFromReports }
        let receivedMinor = credits.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let sentMinor = debits.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let largestMinor = credits.map(\.amount.amountMinor).max()
        let avgMinor = roundedMean(receivedMinor, credits.count)
        let creditDates = credits.map(\.date)
        return CounterpartySummary(
            counterparty: counterparty,
            currency: currency,
            totalReceived: Money(amountMinor: receivedMinor, currency: currency),
            creditCount: credits.count,
            debitCount: debits.count,
            totalSent: Money(amountMinor: sentMinor, currency: currency),
            netMinor: receivedMinor - sentMinor,
            averageReceived: Money(amountMinor: avgMinor, currency: currency),
            largestReceived: largestMinor.map { Money(amountMinor: $0, currency: currency) },
            firstDate: creditDates.min(),
            lastDate: creditDates.max()
        )
    }
}
