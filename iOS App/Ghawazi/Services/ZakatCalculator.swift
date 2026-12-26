// Islamic finance — deterministic zakat computation: 2.5% on zakatable wealth above the nisab.
import Foundation

/// The zakat rate as an exact fraction (1/40 = 2.5%), kept as integer numerator/denominator so the
/// calculation never touches `Double`. Zakat on wealth (zakat al-mal) is one-fortieth.
public enum ZakatRate {
    public static let numerator: Int64 = 1
    public static let denominator: Int64 = 40   // 2.5%
}

/// The inputs to a zakat computation, all in **one currency** (mirrors `ReportingService`'s
/// one-currency-per-report discipline — no implicit FX). Every amount is integer minor units.
///
/// Build the cash/asset figures however the app likes (e.g. summing liquid account balances, adding
/// gold-holding valuations, subtracting short-term debts); this struct just carries the already-summed
/// minor-unit totals so the calculation stays pure and testable.
public struct ZakatInput: Sendable {
    public let currency: Currency
    /// Cash, bank balances, receivables, business inventory at value — the liquid zakatable base.
    public let cashAndEquivalentsMinor: Int64
    /// Value of zakatable precious-metal holdings (already valued at the user's metal price).
    public let metalsValueMinor: Int64
    /// Other zakatable assets the user adds manually (investments, crypto, etc.).
    public let otherZakatableMinor: Int64
    /// Short-term liabilities deductible from the base (e.g. this-month's due bills). Clamped ≥ 0.
    public let deductibleLiabilitiesMinor: Int64
    /// The nisab threshold value in this currency (typically `MetalPrice.nisabValue`). Below this, no
    /// zakat is due regardless of how the base nets out.
    public let nisabValueMinor: Int64

    public init(
        currency: Currency,
        cashAndEquivalentsMinor: Int64 = 0,
        metalsValueMinor: Int64 = 0,
        otherZakatableMinor: Int64 = 0,
        deductibleLiabilitiesMinor: Int64 = 0,
        nisabValueMinor: Int64
    ) {
        self.currency = currency
        self.cashAndEquivalentsMinor = max(0, cashAndEquivalentsMinor)
        self.metalsValueMinor = max(0, metalsValueMinor)
        self.otherZakatableMinor = max(0, otherZakatableMinor)
        self.deductibleLiabilitiesMinor = max(0, deductibleLiabilitiesMinor)
        self.nisabValueMinor = max(0, nisabValueMinor)
    }
}

/// The result of a zakat computation.
public struct ZakatResult: Hashable, Sendable {
    public let currency: Currency
    /// Gross zakatable assets before deducting liabilities.
    public let grossAssets: Money
    /// Net zakatable base = gross − deductible liabilities, floored at zero.
    public let netZakatableBase: Money
    /// The nisab threshold value used.
    public let nisab: Money
    /// Whether the net base reached/exceeded the nisab (and zakat is therefore due).
    public let meetsNisab: Bool
    /// The zakat owed (2.5% of the net base) — zero when below nisab.
    public let zakatDue: Money

    public var isEmpty: Bool { grossAssets.isZero }
}

/// Computes zakat deterministically. **Free feature** — no AI, no network. Pure value type so it runs
/// identically on-device, in the background, and in tests; it never reaches for `Calendar.current` or a
/// price API. Money stays integer minor units throughout; presentation converts.
public struct ZakatCalculator: Sendable {

    public init() {}

    /// Compute zakat for `input`. Steps (all integer arithmetic):
    /// 1. gross = cash + metals + other
    /// 2. net   = max(0, gross − deductibleLiabilities)
    /// 3. meetsNisab = net ≥ nisabValue (and nisabValue > 0)
    /// 4. zakatDue = meetsNisab ? net × 1 / 40 : 0   (integer division floors, never over-charges)
    public func compute(_ input: ZakatInput) -> ZakatResult {
        let currency = input.currency
        // Overflow-safe summation (mirrors `Money.adding`/`ACC-20`): all inputs are clamped ≥ 0, so an
        // absurd holding near `Int64.max` could otherwise trap the raw `+`. Saturate at `Int64.max` and
        // fail safe rather than crash the zakat screen.
        let (cashPlusMetals, ov1) = input.cashAndEquivalentsMinor.addingReportingOverflow(input.metalsValueMinor)
        let (grossSum, ov2) = cashPlusMetals.addingReportingOverflow(input.otherZakatableMinor)
        let grossMinor = (ov1 || ov2) ? Int64.max : grossSum
        // Subtraction of a non-negative deductible from a non-negative gross cannot overflow (result stays
        // within `Int64`); the `max(0, …)` floors it. Reported-overflow for symmetry/safety.
        let (diff, ovSub) = grossMinor.subtractingReportingOverflow(input.deductibleLiabilitiesMinor)
        let netMinor = ovSub ? 0 : max(0, diff)

        // A nisab of 0 means "not configured" — without a real threshold we cannot assert zakat is due,
        // so fail safe to "below nisab" rather than charging on an unknown threshold.
        let meetsNisab = input.nisabValueMinor > 0 && netMinor >= input.nisabValueMinor

        let zakatMinor: Int64 = meetsNisab
            ? (netMinor * ZakatRate.numerator) / ZakatRate.denominator
            : 0

        return ZakatResult(
            currency: currency,
            grossAssets: Money(amountMinor: grossMinor, currency: currency),
            netZakatableBase: Money(amountMinor: netMinor, currency: currency),
            nisab: Money(amountMinor: input.nisabValueMinor, currency: currency),
            meetsNisab: meetsNisab,
            zakatDue: Money(amountMinor: zakatMinor, currency: currency)
        )
    }

    /// Sum the value of the zakatable metal holdings in one currency, at the given prices. Holdings
    /// flagged non-zakatable are skipped; a holding whose metal has no matching price is skipped (the UI
    /// surfaces "missing price" so the user knows the figure is incomplete). Returns minor units.
    public func metalsValueMinor(
        holdings: [MetalHolding],
        prices: [MetalPrice],
        currency: Currency
    ) -> Int64 {
        let priceByMetal = Dictionary(prices.filter { $0.currency == currency }.map { ($0.metal, $0) },
                                      uniquingKeysWith: { a, _ in a })
        var total: Int64 = 0
        for holding in holdings where holding.isZakatable {
            guard let price = priceByMetal[holding.metal],
                  let value = holding.value(at: price) else { continue }
            // M-06: a raw `+=` over many large holdings can overflow Int64 and trap. Saturate at
            // `Int64.max` (mirrors `compute`'s own overflow-safe summation just above) rather than crash.
            let (sum, overflow) = total.addingReportingOverflow(value.amountMinor)
            total = overflow ? Int64.max : sum
        }
        return total
    }

    /// The metals among `holdings` that are zakatable but have no price in `currency`, so the caller can
    /// warn the user the total excludes them.
    public func metalsMissingPrice(
        holdings: [MetalHolding],
        prices: [MetalPrice],
        currency: Currency
    ) -> [PreciousMetal] {
        let priced = Set(prices.filter { $0.currency == currency }.map { $0.metal })
        var missing: [PreciousMetal] = []
        for metal in PreciousMetal.allCases {
            if holdings.contains(where: { $0.isZakatable && $0.metal == metal }) && !priced.contains(metal) {
                missing.append(metal)
            }
        }
        return missing
    }
}

// MARK: - NF-077 — Zakat wealth-trend report

/// A point-in-time snapshot of zakatable wealth against the nisab line, taken at a hawl anniversary or
/// month-end. `compute` is point-in-time; trending a *series* of these shows wealth approaching/crossing
/// the nisab over the lunar year. Pure value type, integer minor units, one currency. Free feature.
public struct ZakatWealthSnapshot: Hashable, Sendable, Identifiable {
    /// The instant the snapshot reflects (e.g. a month-end or hawl anniversary). Identifies the point.
    public let date: Date
    /// The point-in-time zakat computation result for this date.
    public let result: ZakatResult

    public var id: Date { date }
    public var currency: Currency { result.currency }
    /// The net zakatable base at this snapshot — the value plotted against the nisab line.
    public var netZakatableBase: Money { result.netZakatableBase }
    /// The nisab threshold in force at this snapshot (it can drift as the metal price changes).
    public var nisab: Money { result.nisab }
    /// Whether the base met the nisab at this point.
    public var meetsNisab: Bool { result.meetsNisab }

    public init(date: Date, result: ZakatResult) {
        self.date = date
        self.result = result
    }

    /// How far the base sits above (positive) or below (negative) the nisab, in minor units. Lets the UI
    /// shade the gap and label "X above nisab" / "X to reach nisab" without re-deriving the figure.
    public var distanceToNisabMinor: Int64 {
        netZakatableBase.amountMinor - nisab.amountMinor
    }
}

/// A nisab-line crossing detected between two consecutive snapshots — the moment wealth moved from below
/// the threshold to at/above it, or the reverse. Drives the trend report's "crossed nisab on …" marker.
public struct ZakatNisabCrossing: Hashable, Sendable {
    public enum Direction: String, Hashable, Sendable {
        /// Wealth rose to meet/exceed the nisab (a hawl clock would start here).
        case rose
        /// Wealth fell below the nisab (a hawl clock would reset).
        case fell
    }
    /// The earlier snapshot date (before the crossing).
    public let fromDate: Date
    /// The later snapshot date (at/after the crossing was observed).
    public let toDate: Date
    public let direction: Direction

    public init(fromDate: Date, toDate: Date, direction: Direction) {
        self.fromDate = fromDate
        self.toDate = toDate
        self.direction = direction
    }
}

/// A trend of zakatable wealth over the lunar year: an ordered snapshot series plus the nisab crossings
/// detected within it. Pure summary; the UI (`ZakatTrendReportView`) renders the chart. One currency.
public struct ZakatWealthTrend: Sendable {
    public let currency: Currency
    /// Snapshots in chronological order (oldest first), de-duplicated by date.
    public let snapshots: [ZakatWealthSnapshot]
    /// Nisab-line crossings detected between consecutive snapshots, chronological.
    public let crossings: [ZakatNisabCrossing]

    public init(currency: Currency, snapshots: [ZakatWealthSnapshot], crossings: [ZakatNisabCrossing]) {
        self.currency = currency
        self.snapshots = snapshots
        self.crossings = crossings
    }

    public var isEmpty: Bool { snapshots.isEmpty }

    /// The most recent snapshot, if any.
    public var latest: ZakatWealthSnapshot? { snapshots.last }

    /// The peak net zakatable base across the series (the highest the user's wealth reached).
    public var peakBaseMinor: Int64 { snapshots.map { $0.netZakatableBase.amountMinor }.max() ?? 0 }

    /// The lowest net zakatable base across the series.
    public var troughBaseMinor: Int64 { snapshots.map { $0.netZakatableBase.amountMinor }.min() ?? 0 }
}

extension ZakatCalculator {

    /// NF-077 — Build a wealth trend from a set of dated inputs. Each input is computed point-in-time via
    /// `compute`, snapshots are ordered chronologically and de-duplicated by date (last write wins for an
    /// exact-duplicate date), and nisab crossings are detected between consecutive snapshots.
    ///
    /// Inputs whose currency differs from `currency` are skipped — trends are single-currency (mirrors the
    /// rest of the file's no-implicit-FX discipline). Returns an empty trend when nothing matches.
    public func wealthTrend(
        datedInputs: [(date: Date, input: ZakatInput)],
        currency: Currency
    ) -> ZakatWealthTrend {
        // Compute and de-duplicate by date (later array entry wins for an identical date).
        var byDate: [Date: ZakatWealthSnapshot] = [:]
        for (date, input) in datedInputs where input.currency == currency {
            byDate[date] = ZakatWealthSnapshot(date: date, result: compute(input))
        }
        let snapshots = byDate.values.sorted { $0.date < $1.date }
        let crossings = nisabCrossings(in: snapshots)
        return ZakatWealthTrend(currency: currency, snapshots: snapshots, crossings: crossings)
    }

    /// NF-077 — Build a trend directly from pre-computed snapshots (e.g. persisted history). Filters to
    /// `currency`, sorts, de-duplicates by date, and detects crossings. Deterministic and pure.
    public func wealthTrend(
        snapshots: [ZakatWealthSnapshot],
        currency: Currency
    ) -> ZakatWealthTrend {
        var byDate: [Date: ZakatWealthSnapshot] = [:]
        for s in snapshots where s.currency == currency { byDate[s.date] = s }
        let ordered = byDate.values.sorted { $0.date < $1.date }
        return ZakatWealthTrend(currency: currency, snapshots: ordered, crossings: nisabCrossings(in: ordered))
    }

    /// Detect nisab-line crossings between consecutive (already-ordered) snapshots.
    private func nisabCrossings(in ordered: [ZakatWealthSnapshot]) -> [ZakatNisabCrossing] {
        guard ordered.count >= 2 else { return [] }
        var crossings: [ZakatNisabCrossing] = []
        for i in 1..<ordered.count {
            let prev = ordered[i - 1]
            let cur = ordered[i]
            if !prev.meetsNisab && cur.meetsNisab {
                crossings.append(ZakatNisabCrossing(fromDate: prev.date, toDate: cur.date, direction: .rose))
            } else if prev.meetsNisab && !cur.meetsNisab {
                crossings.append(ZakatNisabCrossing(fromDate: prev.date, toDate: cur.date, direction: .fell))
            }
        }
        return crossings
    }
}

// MARK: - NF-078 — Annual zakat-due statement

/// A year-end zakat statement: the zakatable asset breakdown, the nisab anchor used, the hawl date, the
/// 2.5% computation, and how much zakat has already been paid this year. This is the deterministic data
/// model the year-end PDF renders (`MonthlyStatementPDF`-style, but zakat-specific). Pure, free, one
/// currency, integer minor units. The caller supplies `zakatPaidMinor` (e.g. from
/// `SadaqahService.zakatPaid` over the hawl year) so this type never reaches into another store.
public struct ZakatDueStatement: Sendable {
    public let currency: Currency
    /// The hawl date this statement is computed for (when the lunar year completes / zakat falls due).
    public let hawlDate: Date
    /// The point-in-time computation at the hawl date.
    public let result: ZakatResult

    // Asset breakdown (echoes the input so the PDF can itemize without recomputation).
    public let cashAndEquivalents: Money
    public let metalsValue: Money
    public let otherZakatable: Money
    public let deductibleLiabilities: Money

    /// Zakat already paid toward this year's obligation (zakat + zakat al-Fitr), supplied by the caller.
    public let zakatPaid: Money

    public init(
        currency: Currency,
        hawlDate: Date,
        result: ZakatResult,
        cashAndEquivalents: Money,
        metalsValue: Money,
        otherZakatable: Money,
        deductibleLiabilities: Money,
        zakatPaid: Money
    ) {
        self.currency = currency
        self.hawlDate = hawlDate
        self.result = result
        self.cashAndEquivalents = cashAndEquivalents
        self.metalsValue = metalsValue
        self.otherZakatable = otherZakatable
        self.deductibleLiabilities = deductibleLiabilities
        self.zakatPaid = zakatPaid
    }

    /// Gross zakatable assets before deducting liabilities.
    public var grossAssets: Money { result.grossAssets }
    /// Net zakatable base = gross − deductible liabilities, floored at zero.
    public var netZakatableBase: Money { result.netZakatableBase }
    /// The nisab anchor used.
    public var nisab: Money { result.nisab }
    /// Whether the net base reached the nisab (zakat due).
    public var meetsNisab: Bool { result.meetsNisab }
    /// The zakat owed for the year (2.5% of the net base).
    public var zakatDue: Money { result.zakatDue }

    /// The 2.5% rate label, e.g. "2.5%" — kept here so the PDF doesn't hardcode it independently.
    public var rateLabel: String { "2.5%" }

    /// Remaining zakat still owed after subtracting what was already paid, floored at zero. A user who has
    /// overpaid reports `0` rather than a negative figure.
    public var zakatRemaining: Money {
        let remaining = max(0, zakatDue.amountMinor - zakatPaid.amountMinor)
        return Money(amountMinor: remaining, currency: currency)
    }

    /// `true` once the year's zakat obligation is fully met (paid ≥ due, and there was a due > 0).
    public var isFullyPaid: Bool {
        zakatDue.amountMinor > 0 && zakatPaid.amountMinor >= zakatDue.amountMinor
    }
}

extension ZakatCalculator {

    /// NF-078 — Assemble the year-end zakat-due statement. Computes `input` point-in-time, echoes the
    /// asset breakdown, and pairs it with the `hawlDate` and the already-paid figure the caller supplies.
    ///
    /// `zakatPaidMinor` should be the total zakat (`SadaqahService.zakatPaid`) over the hawl year in the
    /// same `currency`; it's clamped ≥ 0. Pure and deterministic — no store access, no network, no AI.
    public func dueStatement(
        input: ZakatInput,
        hawlDate: Date,
        zakatPaidMinor: Int64
    ) -> ZakatDueStatement {
        let currency = input.currency
        let result = compute(input)
        return ZakatDueStatement(
            currency: currency,
            hawlDate: hawlDate,
            result: result,
            cashAndEquivalents: Money(amountMinor: input.cashAndEquivalentsMinor, currency: currency),
            metalsValue: Money(amountMinor: input.metalsValueMinor, currency: currency),
            otherZakatable: Money(amountMinor: input.otherZakatableMinor, currency: currency),
            deductibleLiabilities: Money(amountMinor: input.deductibleLiabilitiesMinor, currency: currency),
            zakatPaid: Money(amountMinor: max(0, zakatPaidMinor), currency: currency)
        )
    }

    /// NF-078 convenience — overload taking a `Money` for the already-paid figure. Guards the currency:
    /// a mismatched `zakatPaid` is treated as zero rather than silently mixing currencies (no implicit FX).
    public func dueStatement(
        input: ZakatInput,
        hawlDate: Date,
        zakatPaid: Money
    ) -> ZakatDueStatement {
        let paidMinor = zakatPaid.currency == input.currency ? zakatPaid.amountMinor : 0
        return dueStatement(input: input, hawlDate: hawlDate, zakatPaidMinor: paidMinor)
    }
}
