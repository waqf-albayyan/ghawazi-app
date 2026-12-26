// Islamic finance — a logged charity payment (sadaqah / zakat / zakat al-fitr) for tracking & totals.
import Foundation

/// The kind of charitable giving, so totals can separate the obligatory zakat from voluntary sadaqah.
public enum CharityKind: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Obligatory annual zakat al-mal (wealth zakat).
    case zakat
    /// Obligatory fast-breaking charity at the end of Ramadan.
    case zakatAlFitr
    /// Voluntary general charity.
    case sadaqah
    /// Recurring endowment-style giving (waqf / ongoing sadaqah jariyah).
    case sadaqahJariyah

    public var id: String { rawValue }

    public var displayNameEn: String {
        switch self {
        case .zakat:         return "Zakat"
        case .zakatAlFitr:   return "Zakat al-Fitr"
        case .sadaqah:       return "Sadaqah"
        case .sadaqahJariyah:return "Sadaqah Jariyah"
        }
    }

    public var displayNameAr: String {
        switch self {
        case .zakat:         return "زكاة"
        case .zakatAlFitr:   return "زكاة الفطر"
        case .sadaqah:       return "صدقة"
        case .sadaqahJariyah:return "صدقة جارية"
        }
    }

    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }

    /// Whether this giving counts toward fulfilling an annual zakat obligation.
    public var isZakat: Bool { self == .zakat || self == .zakatAlFitr }
}

/// A single charity payment the user records. `amount` is integer minor units in its own currency
/// (mirrors `Transaction`/`Money`). Optionally links to the `Transaction` it was paid from, so a bank
/// debit and a logged sadaqah can reconcile. `recipient` is free text (the charity/cause). Free feature.
public struct SadaqahEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var kind: CharityKind
    public var amount: Money
    public var date: Date
    public var recipient: String?
    public var note: String?
    /// Optional link to the `Transaction.id` this was paid from (lets a debit double as a logged sadaqah).
    public var linkedTransactionId: UUID?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: CharityKind,
        amount: Money,
        date: Date,
        recipient: String? = nil,
        note: String? = nil,
        linkedTransactionId: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.amount = amount
        self.date = date
        self.recipient = recipient
        self.note = note
        self.linkedTransactionId = linkedTransactionId
        self.createdAt = createdAt
    }
}

// MARK: - NF-091 — Sadaqah from a transaction ("log as charity")

public extension SadaqahEntry {

    /// NF-091 — Build a charity entry pre-filled from a bank `Transaction`, so a debit can double as a
    /// logged sadaqah/zakat without re-typing. Pure & deterministic (no store, no I/O): the UI hands us
    /// the transaction's `amount`/`date`/`merchantName`, we copy them and set `linkedTransactionId` so the
    /// log reconciles against the original movement. Defaults to voluntary `.sadaqah`; the caller can
    /// switch the kind in the sheet before saving.
    ///
    /// `recipient` falls back to the transaction's merchant name (the cause it was paid to) when the caller
    /// doesn't override it. `amount` is the transaction amount verbatim — the same integer minor units in
    /// the same currency, so OMR's 3-decimal scale is preserved and no `Double` enters the path.
    ///
    /// - Note: only the `amount`/`date`/`linkedTransactionId` are load-bearing for reconciliation; this is
    ///   purely additive and never mutates the source `Transaction`.
    static func fromTransaction(
        transactionId: UUID,
        amount: Money,
        date: Date,
        merchantName: String? = nil,
        kind: CharityKind = .sadaqah,
        recipient: String? = nil,
        note: String? = nil
    ) -> SadaqahEntry {
        SadaqahEntry(
            kind: kind,
            amount: amount,
            date: date,
            recipient: recipient ?? merchantName,
            note: note,
            linkedTransactionId: transactionId
        )
    }

    /// NF-091 — Whether this entry is the charity log for `transactionId` (the bank debit it was paid from).
    func isLinked(to transactionId: UUID) -> Bool {
        linkedTransactionId == transactionId
    }
}

public extension Array where Element == SadaqahEntry {
    /// NF-091 — Has a charity entry already been logged against this transaction? Lets the
    /// transaction-detail "Log as charity" action stay idempotent (show "Logged ✓" instead of offering a
    /// duplicate link) without the UI re-implementing the scan.
    func hasCharityLink(for transactionId: UUID) -> Bool {
        contains { $0.linkedTransactionId == transactionId }
    }

    /// NF-091 — The existing charity entry linked to this transaction, if any (so detail can deep-link to it).
    func charityEntry(for transactionId: UUID) -> SadaqahEntry? {
        first { $0.linkedTransactionId == transactionId }
    }
}

/// A per-currency, per-kind charity total over a span. Pure summary, integer minor units.
public struct CharitySummary: Hashable, Sendable, Identifiable {
    public let currency: Currency
    public let kind: CharityKind
    public let total: Money
    public let count: Int

    public var id: String { "\(currency.code)-\(kind.rawValue)" }

    public init(currency: Currency, kind: CharityKind, total: Money, count: Int) {
        self.currency = currency
        self.kind = kind
        self.total = total
        self.count = count
    }
}

/// Aggregates `SadaqahEntry` records into per-currency / per-kind totals. Pure & `Sendable`, mirroring
/// `ReportingService`: one currency per total, never any implicit FX.
public struct SadaqahService: Sendable {

    public init() {}

    /// Totals grouped by (currency, kind), optionally scoped to a date range. Sorted by currency code
    /// then kind for stable output.
    public func summaries(
        entries: [SadaqahEntry],
        in dateRange: ClosedRange<Date>? = nil
    ) -> [CharitySummary] {
        let scoped = entries.filter { e in dateRange.map { $0.contains(e.date) } ?? true }
        var minorByKey: [String: Int64] = [:]
        var countByKey: [String: Int] = [:]
        var currencyByKey: [String: Currency] = [:]
        var kindByKey: [String: CharityKind] = [:]
        for e in scoped {
            let key = "\(e.amount.currency.code)-\(e.kind.rawValue)"
            minorByKey[key, default: 0] += e.amount.amountMinor
            countByKey[key, default: 0] += 1
            currencyByKey[key] = e.amount.currency
            kindByKey[key] = e.kind
        }
        return minorByKey.compactMap { key, minor -> CharitySummary? in
            guard let cur = currencyByKey[key], let kind = kindByKey[key] else { return nil }
            return CharitySummary(currency: cur, kind: kind,
                                  total: Money(amountMinor: minor, currency: cur), count: countByKey[key] ?? 0)
        }
        .sorted { $0.currency.code != $1.currency.code ? $0.currency.code < $1.currency.code
                                                       : $0.kind.rawValue < $1.kind.rawValue }
    }

    /// Total zakat (zakat + zakat al-Fitr) already paid in `currency` within `dateRange` — used to show
    /// "you have paid X of your Y zakat due this year" against `ZakatResult.zakatDue`.
    public func zakatPaid(
        entries: [SadaqahEntry],
        currency: Currency,
        in dateRange: ClosedRange<Date>? = nil
    ) -> Money {
        // CALC2-23 — match on ISO code, not full `Currency` equality: a same-code entry decoded with a
        // different `minorUnitScale` (e.g. OMR round-tripped through a 2-decimal fallback) must still count.
        let minor = entries
            .filter { $0.kind.isZakat && $0.amount.currency.code == currency.code }
            .filter { entry in dateRange.map { $0.contains(entry.date) } ?? true }
            .reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        return Money(amountMinor: minor, currency: currency)
    }
}

// MARK: - NF-079 — Charity / sadaqah giving report

/// NF-079 — One calendar year's giving total in a single currency, split by the four `CharityKind`s.
/// Pure summary, integer minor units, no implicit FX. `total` is the sum of all four buckets.
public struct GivingYear: Hashable, Sendable, Identifiable {
    public let year: Int
    public let currency: Currency
    public let zakat: Money
    public let zakatAlFitr: Money
    public let sadaqah: Money
    public let sadaqahJariyah: Money
    public let total: Money
    public let count: Int

    public var id: String { "\(currency.code)-\(year)" }

    public init(year: Int, currency: Currency,
                zakat: Money, zakatAlFitr: Money, sadaqah: Money, sadaqahJariyah: Money,
                total: Money, count: Int) {
        self.year = year
        self.currency = currency
        self.zakat = zakat
        self.zakatAlFitr = zakatAlFitr
        self.sadaqah = sadaqah
        self.sadaqahJariyah = sadaqahJariyah
        self.total = total
        self.count = count
    }

    /// Obligatory zakat (zakat + zakat al-Fitr) for the year — the row most users want to audit.
    public var obligatoryZakat: Money {
        Money(amountMinor: zakat.amountMinor + zakatAlFitr.amountMinor, currency: currency)
    }

    /// Voluntary giving (sadaqah + sadaqah jariyah) for the year.
    public var voluntary: Money {
        Money(amountMinor: sadaqah.amountMinor + sadaqahJariyah.amountMinor, currency: currency)
    }
}

/// NF-079 — A single recipient's lifetime (or scoped) giving total in one currency. Top recipients let the
/// user see where their charity actually goes. `recipient` is the free-text cause; entries with no recipient
/// are grouped under a nil-titled bucket the UI labels "Unspecified".
public struct GivingRecipient: Hashable, Sendable, Identifiable {
    public let recipient: String?
    public let currency: Currency
    public let total: Money
    public let count: Int

    public var id: String { "\(currency.code)-\(recipient ?? "")" }

    public init(recipient: String?, currency: Currency, total: Money, count: Int) {
        self.recipient = recipient
        self.currency = currency
        self.total = total
        self.count = count
    }
}

/// NF-079 — The full giving report for one currency: per-year trend, lifetime kind split, top recipients,
/// and giving-as-%-of-income (basis points, deterministic integer math — no `Double` rounding). Pure value,
/// `Sendable`; the view renders it without recomputing.
public struct GivingReport: Hashable, Sendable {
    public let currency: Currency
    /// Per-year totals, most recent year first.
    public let years: [GivingYear]
    /// Lifetime (scoped) total per kind, ordered by `CharityKind.allCases`.
    public let kindSplit: [CharitySummary]
    /// Top recipients by total, descending. Capped by the caller's `topRecipientLimit`.
    public let topRecipients: [GivingRecipient]
    /// Grand total across all kinds for the scoped span.
    public let total: Money
    /// Total number of entries in scope.
    public let count: Int
    /// Optional income base used for the %-of-income figure (same currency). nil when unknown.
    public let incomeBase: Money?

    public init(currency: Currency, years: [GivingYear], kindSplit: [CharitySummary],
                topRecipients: [GivingRecipient], total: Money, count: Int, incomeBase: Money?) {
        self.currency = currency
        self.years = years
        self.kindSplit = kindSplit
        self.topRecipients = topRecipients
        self.total = total
        self.count = count
        self.incomeBase = incomeBase
    }

    /// Giving as a fraction of income in **basis points** (1% == 100 bps), or nil when no positive income
    /// base was supplied. Integer math throughout: `total / income` scaled by 10_000 — never a `Double`, so
    /// the figure is exact and currency-safe. A common sadaqah benchmark is "give 2.5%+ of income"; this lets
    /// the user see where they stand without the app inventing an FX rate.
    public var givingShareBasisPoints: Int? {
        // CALC2-23 — match income by ISO code, not full `Currency` equality (differing stored scale must still count).
        guard let income = incomeBase, income.amountMinor > 0,
              income.currency.code == currency.code else { return nil }
        // (total * 10_000) / income, in minor units (the scale cancels).
        let (scaled, overflow) = total.amountMinor.multipliedReportingOverflow(by: 10_000)
        if !overflow {
            return Int(truncatingIfNeeded: scaled / income.amountMinor)
        }
        // CALC2-26 — a genuinely huge lifetime total overflows the Int64 multiply. Don't collapse a
        // valid-but-large giving share to "unknown"; recompute in wider-precision `Decimal` (exact for
        // these integers, no `Double`) and clamp into `Int` so the figure still renders.
        let bps = (Decimal(total.amountMinor) * Decimal(10_000)) / Decimal(income.amountMinor)
        var rounded = Decimal()
        var source = bps
        NSDecimalRound(&rounded, &source, 0, .down)
        let ns = rounded as NSDecimalNumber
        if ns.compare(NSDecimalNumber(value: Int.max)) != .orderedAscending { return Int.max }
        if ns.compare(NSDecimalNumber(value: Int.min)) != .orderedDescending { return Int.min }
        return ns.intValue
    }

    /// The %-of-income share as a display string ("2.5%"), or nil when unknown. One decimal place,
    /// derived from the integer basis points so it stays consistent with `givingShareBasisPoints`.
    public func givingSharePercentString() -> String? {
        guard let bps = givingShareBasisPoints else { return nil }
        // CALC2-25 — round to one decimal (HALF_UP) instead of truncating the second decimal, so 2.59%
        // shows as "2.6%" (not a low-biased "2.5%") right beside the 2.5% sadaqah benchmark. `bps` is a
        // share of a non-negative giving total, so `+ 5` is a correct half-up round here.
        let tenths = (bps + 5) / 10        // bps → tenths of a percent, rounded
        let whole = tenths / 10
        let frac = tenths % 10             // one decimal place
        return "\(whole).\(frac)%"
    }
}

public extension SadaqahService {

    /// NF-079 — Build the full giving report for `currency` over an optional date range. Deterministic,
    /// offline, integer-minor-units throughout. `income` (same currency) drives the optional
    /// %-of-income figure; pass nil to omit it. `topRecipientLimit` caps the recipient leaderboard.
    ///
    /// Only entries in `currency` are included — like every total here, one currency per report and never
    /// any implicit FX. Years use the Gregorian calendar component of `date` (UI labels them with the
    /// locale calendar); switching to a Hijri year bucket would be a separate, explicit feature.
    func givingReport(
        entries: [SadaqahEntry],
        currency: Currency,
        in dateRange: ClosedRange<Date>? = nil,
        income: Money? = nil,
        topRecipientLimit: Int = 5,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> GivingReport {
        // CALC2-23 — scope by ISO code, not full `Currency` equality, so a same-code entry with a
        // differing stored `minorUnitScale` isn't silently dropped from the report.
        let scoped = entries
            .filter { $0.amount.currency.code == currency.code }
            .filter { e in dateRange.map { $0.contains(e.date) } ?? true }

        // --- Per-year trend, split by kind ---
        struct YearAccum { var byKind: [CharityKind: Int64] = [:]; var count = 0 }
        var perYear: [Int: YearAccum] = [:]
        for e in scoped {
            let y = calendar.component(.year, from: e.date)
            var acc = perYear[y] ?? YearAccum()
            acc.byKind[e.kind, default: 0] += e.amount.amountMinor
            acc.count += 1
            perYear[y] = acc
        }
        let years: [GivingYear] = perYear.map { year, acc in
            func m(_ k: CharityKind) -> Money { Money(amountMinor: acc.byKind[k] ?? 0, currency: currency) }
            let totalMinor = acc.byKind.values.reduce(Int64(0), +)
            return GivingYear(
                year: year, currency: currency,
                zakat: m(.zakat), zakatAlFitr: m(.zakatAlFitr),
                sadaqah: m(.sadaqah), sadaqahJariyah: m(.sadaqahJariyah),
                total: Money(amountMinor: totalMinor, currency: currency), count: acc.count
            )
        }
        .sorted { $0.year > $1.year }   // most recent first

        // --- Lifetime kind split (reuses the public summaries grouping, scoped to this currency) ---
        let kindSplit = summaries(entries: scoped, in: nil)
            .filter { $0.currency.code == currency.code }   // CALC2-23 — match on code, not full equality
            .sorted { lhs, rhs in
                let li = CharityKind.allCases.firstIndex(of: lhs.kind) ?? 0
                let ri = CharityKind.allCases.firstIndex(of: rhs.kind) ?? 0
                return li < ri
            }

        // --- Top recipients ---
        var byRecipient: [String: (recipient: String?, minor: Int64, count: Int)] = [:]
        for e in scoped {
            let name = e.recipient?.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (name?.isEmpty ?? true) ? "" : name!.lowercased()
            var cur = byRecipient[key] ?? (recipient: (name?.isEmpty ?? true) ? nil : name, minor: 0, count: 0)
            cur.minor += e.amount.amountMinor
            cur.count += 1
            byRecipient[key] = cur
        }
        let topRecipients = byRecipient.values
            .map { GivingRecipient(recipient: $0.recipient, currency: currency,
                                   total: Money(amountMinor: $0.minor, currency: currency), count: $0.count) }
            .sorted { lhs, rhs in
                lhs.total.amountMinor != rhs.total.amountMinor
                    ? lhs.total.amountMinor > rhs.total.amountMinor
                    : (lhs.recipient ?? "") < (rhs.recipient ?? "")
            }
            .prefix(max(0, topRecipientLimit))
            .map { $0 }

        let totalMinor = scoped.reduce(Int64(0)) { $0 + $1.amount.amountMinor }
        let incomeBase = (income?.currency.code == currency.code) ? income : nil  // CALC2-23 — code match

        return GivingReport(
            currency: currency,
            years: years,
            kindSplit: kindSplit,
            topRecipients: topRecipients,
            total: Money(amountMinor: totalMinor, currency: currency),
            count: scoped.count,
            incomeBase: incomeBase
        )
    }
}
